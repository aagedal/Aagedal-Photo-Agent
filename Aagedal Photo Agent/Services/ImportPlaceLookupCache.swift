import Foundation

/// Reverse-geocode results for `{gps:city}` / `{gps:country}` within one import.
///
/// A card is mostly shot in a few places, so lookups are cached per coordinate rounded to three
/// decimals (about 100 m). Each network lookup is bounded by `timeout`; a failed or timed-out
/// lookup is cached too, so a rate-limited geocoder costs one wait per place rather than one per
/// photo. Unresolved lookups leave the tokens in place (the interpolator's existing behavior),
/// so the user can process variables again later.
actor ImportPlaceLookupCache {
    typealias Geocode = @Sendable (Double, Double) async throws -> GeocodingResult
    struct Place: Sendable, Equatable {
        let city: String
        let country: String
    }

    private let geocode: Geocode
    private let timeout: Duration
    private var cache: [String: Place?] = [:]

    init(
        timeout: Duration = .seconds(10),
        geocode: @escaping Geocode = { latitude, longitude in
            try await GeocodingService().reverseGeocode(latitude: latitude, longitude: longitude)
        }
    ) {
        self.timeout = timeout
        self.geocode = geocode
    }

    func place(latitude: Double, longitude: Double) async -> Place? {
        let key = Self.key(latitude: latitude, longitude: longitude)
        if let cached = cache[key] { return cached }
        guard !Task.isCancelled else { return nil }
        let geocode = self.geocode
        let result = await Self.withTimeout(timeout) { () -> Place? in
            guard let location = try? await geocode(latitude, longitude) else { return nil }
            return Place(city: location.city ?? "", country: location.country ?? "")
        }
        guard !Task.isCancelled else { return nil }
        cache[key] = .some(result)
        return result
    }

    /// The interpolator hook for this cache.
    nonisolated var lookup: PresetVariableInterpolator.PlaceLookup {
        { latitude, longitude in
            await self.place(latitude: latitude, longitude: longitude).map { ($0.city, $0.country) }
        }
    }

    static func key(latitude: Double, longitude: Double) -> String {
        String(format: "%.3f,%.3f", latitude, longitude)
    }

    /// Returns `operation`'s value, or nil once `timeout` passes or the caller is cancelled.
    /// A lookup that ignores cancellation keeps running in the background but no longer holds the caller.
    static func withTimeout<T: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        guard !Task.isCancelled else { return nil }
        let gate = ResumeOnce<T?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                let timerTask = Task {
                    try? await Task.sleep(for: timeout)
                    gate.cancelAndResume(with: nil)
                }
                let workTask = Task {
                    let value = await operation()
                    timerTask.cancel()
                    gate.resume(with: value)
                }
                gate.attachTasks(work: workTask, timer: timerTask)
            }
        } onCancel: {
            gate.cancelAndResume(with: nil)
        }
    }
}

/// Resumes a continuation exactly once, whichever side finishes first.
private nonisolated final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var pending: T?
    private var hasPending = false
    private var resumed = false
    private var workTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var cancelled = false

    func attachTasks(work: Task<Void, Never>, timer: Task<Void, Never>) {
        let shouldCancel: Bool = lock.withLock {
            workTask = work
            timerTask = timer
            return cancelled || resumed
        }
        if shouldCancel {
            work.cancel()
            timer.cancel()
        }
    }

    func install(_ continuation: CheckedContinuation<T, Never>) {
        let early: (hasValue: Bool, value: T?) = lock.withLock {
            if resumed && hasPending {
                let value = pending
                pending = nil
                hasPending = false
                return (true, value)
            }
            self.continuation = continuation
            return (false, nil)
        }
        if early.hasValue, let value = early.value {
            continuation.resume(returning: value)
        }
    }

    func cancelAndResume(with value: T) {
        let (target, tasks): (CheckedContinuation<T, Never>?, (Task<Void, Never>?, Task<Void, Never>?)) = lock.withLock {
            cancelled = true
            let tasks = (workTask, timerTask)
            workTask = nil
            timerTask = nil
            guard !resumed else { return (nil, tasks) }
            resumed = true
            if let continuation {
                self.continuation = nil
                return (continuation, tasks)
            }
            pending = value
            hasPending = true
            return (nil, tasks)
        }
        tasks.0?.cancel()
        tasks.1?.cancel()
        target?.resume(returning: value)
    }

    func resume(with value: T) {
        let (target, timer): (CheckedContinuation<T, Never>?, Task<Void, Never>?) = lock.withLock {
            let timer = timerTask
            workTask = nil
            timerTask = nil
            guard !resumed else { return (nil, timer) }
            resumed = true
            if let continuation {
                self.continuation = nil
                return (continuation, timer)
            }
            pending = value
            hasPending = true
            return (nil, timer)
        }
        timer?.cancel()
        target?.resume(returning: value)
    }
}
