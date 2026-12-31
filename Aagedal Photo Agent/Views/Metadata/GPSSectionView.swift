import SwiftUI
@preconcurrency import CoreLocation
@preconcurrency import MapKit

nonisolated struct CurrentLocationCoordinate: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
}

@MainActor
@Observable
final class CurrentLocationProvider: NSObject, CLLocationManagerDelegate {
    @ObservationIgnored private var manager: CLLocationManager?

    private(set) var coordinate: CurrentLocationCoordinate?
    private(set) var isLocating = false
    private(set) var errorMessage: String?

    @ObservationIgnored private var locationTask: Task<Void, Never>?

    isolated deinit {
        locationTask?.cancel()
        manager?.stopUpdatingLocation()
        manager?.delegate = nil
    }

    private func ensureManager() -> CLLocationManager {
        if let manager { return manager }
        let created = CLLocationManager()
        created.delegate = self
        created.desiredAccuracy = kCLLocationAccuracyBest
        manager = created
        return created
    }

    func requestLocation() {
        guard !isLocating else { return }
        errorMessage = nil
        coordinate = nil
        isLocating = true
        // locationServicesEnabled() can block; Apple warns against calling it on the main thread.
        locationTask?.cancel()
        locationTask = Task { [weak self] in
            let enabled = await Self.locationServicesEnabled()
            guard let self, !Task.isCancelled, self.isLocating else { return }
            guard enabled else {
                self.finish(with: String(localized: "Location Services are turned off. Turn them on in System Settings → Privacy & Security → Location Services."))
                return
            }
            self.requestAuthorizedLocation()
        }
    }

    func cancel() {
        locationTask?.cancel()
        locationTask = nil
        isLocating = false
        coordinate = nil
        errorMessage = nil
        manager?.stopUpdatingLocation()
    }

    @concurrent
    nonisolated private static func locationServicesEnabled() async -> Bool {
        CLLocationManager.locationServicesEnabled()
    }

    private func requestAuthorizedLocation() {
        let manager = ensureManager()
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            manager.requestLocation()
        case .denied:
            finish(with: String(localized: "Location access is denied. Allow it in System Settings → Privacy & Security → Location Services."))
        case .restricted:
            finish(with: String(localized: "Location access is restricted on this Mac."))
        @unknown default:
            finish(with: String(localized: "The current location is unavailable."))
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self, self.isLocating else { return }
            switch status {
            case .authorizedAlways, .authorizedWhenInUse:
                self.ensureManager().requestLocation()
            case .denied:
                self.finish(with: String(localized: "Location access is denied. Allow it in System Settings → Privacy & Security → Location Services."))
            case .restricted:
                self.finish(with: String(localized: "Location access is restricted on this Mac."))
            case .notDetermined:
                break
            @unknown default:
                self.finish(with: String(localized: "The current location is unavailable."))
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last,
              location.horizontalAccuracy >= 0 else {
            Task { @MainActor [weak self] in
                guard let self, self.isLocating else { return }
                self.finish(with: String(localized: "The current location could not be determined."))
            }
            return
        }

        let coordinate = CurrentLocationCoordinate(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude
        )
        Task { @MainActor [weak self] in
            guard let self, self.isLocating else { return }
            self.coordinate = coordinate
            self.isLocating = false
            self.errorMessage = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let message: String
        if let locationError = error as? CLError, locationError.code == .denied {
            message = String(localized: "Location access is denied. Allow it in System Settings → Privacy & Security → Location Services.")
        } else {
            message = String(localized: "Could not get the current location: \(error.localizedDescription)")
        }
        Task { @MainActor [weak self] in
            guard let self, self.isLocating else { return }
            self.finish(with: message)
        }
    }

    private func finish(with message: String) {
        isLocating = false
        errorMessage = message
    }
}

struct GPSSectionView: View {
    @Binding var latitude: Double?
    @Binding var longitude: Double?
    var onChanged: () -> Void
    var focusKey: String? = nil
    var focusedField: FocusState<String?>.Binding? = nil

    // Header configuration
    var title: String = String(localized: "Location")

    // Reverse geocoding parameters
    var isBatchMode: Bool = false
    var isReverseGeocoding: Bool = false
    var geocodingError: String? = nil
    var geocodingProgress: String = ""
    var onReverseGeocode: (() -> Void)? = nil
    var selectionIdentity: AnyHashable = AnyHashable(0)

    @State private var parseError: String?
    @AppStorage("gpsCoordinateDisplayFormat") private var displayFormatRawValue: String = CoordinateFormat.decimalDegrees.rawValue
    @State private var mapPosition: MapCameraPosition = .automatic
    @State private var currentLocationProvider = CurrentLocationProvider()
    @AppStorage private var isCollapsed: Bool

    init(
        latitude: Binding<Double?>,
        longitude: Binding<Double?>,
        onChanged: @escaping () -> Void,
        focusKey: String? = nil,
        focusedField: FocusState<String?>.Binding? = nil,
        title: String = String(localized: "Location"),
        isBatchMode: Bool = false,
        isReverseGeocoding: Bool = false,
        geocodingError: String? = nil,
        geocodingProgress: String = "",
        onReverseGeocode: (() -> Void)? = nil,
        collapseStorageKey: String = "gpsLocationCollapsed",
        selectionIdentity: AnyHashable = AnyHashable(0)
    ) {
        self._latitude = latitude
        self._longitude = longitude
        self.onChanged = onChanged
        self.focusKey = focusKey
        self.focusedField = focusedField
        self.title = title
        self.isBatchMode = isBatchMode
        self.isReverseGeocoding = isReverseGeocoding
        self.geocodingError = geocodingError
        self.geocodingProgress = geocodingProgress
        self.onReverseGeocode = onReverseGeocode
        self._isCollapsed = AppStorage(wrappedValue: false, collapseStorageKey)
        self.selectionIdentity = selectionIdentity
    }

    // Unified search & coordinate input state
    @State private var searchText = ""
    @State private var searchCompleter = LocationSearchCompleter()
    @State private var activeLocalSearch: MKLocalSearch?
    @State private var searchErrorMessage: String?

    private var displayFormat: CoordinateFormat {
        get { CoordinateFormat(rawValue: displayFormatRawValue) ?? .decimalDegrees }
        nonmutating set { displayFormatRawValue = newValue.rawValue }
    }

    private var parsedCoordinateInput: (latitude: Double, longitude: Double)? {
        CoordinateParser.parse(searchText)
    }

    private var hasGPS: Bool {
        latitude != nil && longitude != nil
    }

    private var coordinate: CLLocationCoordinate2D? {
        guard let lat = latitude, let lon = longitude else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private static let defaultRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 50, longitude: 10),
        span: MKCoordinateSpan(latitudeDelta: 30, longitudeDelta: 40)
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Header row: chevron + title + unified search / coordinate input
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isCollapsed.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        Text(title)
                            .font(.headline)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .fixedSize()

                Spacer(minLength: 8)

                unifiedSearchField
                    .frame(maxWidth: 320)
            }
            .padding(.bottom, 4)

            // Search / coordinate suggestions (visible regardless of collapse)
            searchResultsView

            if let error = parseError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let error = searchErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if !isCollapsed {
                mapView

                if hasGPS || (onReverseGeocode != nil && (isBatchMode || isReverseGeocoding)) {
                    coordinateDisplay
                }

                if let error = currentLocationProvider.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if let error = geocodingError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .onChange(of: searchText) { _, newValue in
            parseError = nil
            searchErrorMessage = nil
            if CoordinateParser.parse(newValue) != nil {
                searchCompleter.cancel()
            } else {
                searchCompleter.search(query: newValue)
            }
        }
        .onChange(of: selectionIdentity) { _, _ in
            clearSearch()
            currentLocationProvider.cancel()
        }
        .onChange(of: latitude) { updateMapPosition() }
        .onChange(of: longitude) { updateMapPosition() }
        .onChange(of: currentLocationProvider.coordinate) { _, newCoordinate in
            guard let newCoordinate else { return }
            latitude = newCoordinate.latitude
            longitude = newCoordinate.longitude
            onChanged()
        }
        .onAppear { updateMapPosition() }
        .onDisappear {
            activeLocalSearch?.cancel()
            activeLocalSearch = nil
            searchCompleter.cancel()
            currentLocationProvider.cancel()
        }
    }

    // MARK: - Unified Search & Coordinate Input

    private var unifiedSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)

            searchTextField

            if activeLocalSearch != nil {
                ProgressView()
                    .controlSize(.mini)
            } else if let parsed = parsedCoordinateInput {
                Button {
                    applyCoordinate(latitude: parsed.latitude, longitude: parsed.longitude)
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Set coordinates")
                .accessibilityLabel("Set coordinates")
            }

            if !searchText.isEmpty {
                Button {
                    clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 1))
        .help("Search for a location or enter GPS coordinates (DD, DMS, or DDM)")
    }

    @ViewBuilder
    private var searchTextField: some View {
        if let focusedField, let focusKey {
            TextField("Search or coordinates...", text: $searchText)
                .textFieldStyle(.plain)
                .font(.caption)
                .focused(focusedField, equals: focusKey)
                .onSubmit { submitSearchOrCoordinates() }
                .onExitCommand { clearSearch() }
        } else {
            TextField("Search or coordinates...", text: $searchText)
                .textFieldStyle(.plain)
                .font(.caption)
                .onSubmit { submitSearchOrCoordinates() }
                .onExitCommand { clearSearch() }
        }
    }

    @ViewBuilder
    private var searchResultsView: some View {
        if let parsed = parsedCoordinateInput {
            Button {
                applyCoordinate(latitude: parsed.latitude, longitude: parsed.longitude)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "mappin.and.ellipse")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Set coordinates")
                            .font(.caption.weight(.medium))
                        Text(CoordinateParser.format(latitude: parsed.latitude, longitude: parsed.longitude, format: displayFormat))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 6).fill(.background))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
        } else if !searchCompleter.results.isEmpty || searchCompleter.errorMessage != nil {
            VStack(alignment: .leading, spacing: 2) {
                if !searchCompleter.results.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(searchCompleter.results, id: \.self) { result in
                                Button {
                                    selectSearchResult(result)
                                } label: {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(result.title)
                                            .font(.caption)
                                            .lineLimit(1)
                                        if !result.subtitle.isEmpty {
                                            Text(result.subtitle)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 3)
                                    .padding(.horizontal, 6)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 120)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.background))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
                }

                if let error = searchCompleter.errorMessage {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func clearSearch() {
        activeLocalSearch?.cancel()
        activeLocalSearch = nil
        searchText = ""
        searchCompleter.cancel()
        parseError = nil
        searchErrorMessage = nil
    }

    // MARK: - Map

    @ViewBuilder
    private var mapView: some View {
        GeometryReader { geometry in
            MapReader { proxy in
                Map(position: $mapPosition) {
                    if let coord = coordinate {
                        Marker("", coordinate: coord)
                    }
                }
                .mapStyle(.standard)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    // Crosshair in center (always visible)
                    Image(systemName: "plus")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)

                    // Set location button in bottom left
                    VStack {
                        Spacer()
                        HStack {
                            Button {
                                let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
                                if let coord = proxy.convert(center, from: .local) {
                                    latitude = coord.latitude
                                    longitude = coord.longitude
                                    onChanged()
                                }
                            } label: {
                                Label("Set location", systemImage: "mappin.and.ellipse")
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                            .disabled(currentLocationProvider.isLocating)

                            Button {
                                currentLocationProvider.requestLocation()
                            } label: {
                                if currentLocationProvider.isLocating {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .frame(width: 58)
                                } else {
                                    Label("Current", systemImage: "location.fill")
                                        .font(.caption)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(currentLocationProvider.isLocating)
                            .help("Use this Mac's current location")

                            Spacer()
                        }
                        .padding(8)
                    }
                }
            }
        }
        .frame(height: 200)
    }

    // MARK: - Coordinate Display & Actions

    @ViewBuilder
    private var coordinateDisplay: some View {
        HStack(spacing: 8) {
            if let lat = latitude, let lon = longitude {
                Text(CoordinateParser.format(latitude: lat, longitude: lon, format: displayFormat))
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 4)

            if let lat = latitude, let lon = longitude {
                Button {
                    let text = CoordinateParser.format(latitude: lat, longitude: lon, format: displayFormat)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Copy coordinates")
                .accessibilityLabel("Copy coordinates")

                Menu {
                    Section("Coordinate Format") {
                        ForEach(CoordinateFormat.allCases, id: \.self) { format in
                            Button {
                                displayFormat = format
                            } label: {
                                if displayFormat == format {
                                    Label(formatMenuTitle(for: format), systemImage: "checkmark")
                                } else {
                                    Text(formatMenuTitle(for: format))
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Coordinate format (\(displayFormat.rawValue))")
                .accessibilityLabel("Coordinate format")
            }

            if let onReverseGeocode, hasGPS || isBatchMode || isReverseGeocoding {
                // Keep `.help` on a non-disabled wrapper: AppKit does not reliably show
                // tooltips attached directly to a disabled SwiftUI Button.
                HStack(spacing: 0) {
                    Button { onReverseGeocode() } label: {
                        if isReverseGeocoding {
                            if !geocodingProgress.isEmpty {
                                Text(geocodingProgress)
                                    .font(.caption2)
                            } else {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                        } else {
                            Image(systemName: "location.fill")
                                .font(.caption)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(isBatchMode
                        ? String(localized: "Auto-fill City and Country for selected images")
                        : String(localized: "Auto-fill City and Country from GPS"))
                    .disabled((!hasGPS && !isBatchMode) || isReverseGeocoding)
                }
                .help(isBatchMode ? String(localized: "Auto-fill City/Country for all selected images") : String(localized: "Auto-fill City and Country from GPS"))
            }

            if hasGPS {
                Button(role: .destructive) {
                    latitude = nil
                    longitude = nil
                    clearSearch()
                    mapPosition = .region(Self.defaultRegion)
                    onChanged()
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove GPS")
                .accessibilityLabel("Remove GPS")
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Helpers

    private func formatMenuTitle(for format: CoordinateFormat) -> String {
        switch format {
        case .decimalDegrees:
            String(localized: "DD (Decimal Degrees)")
        case .degreesMinutesSeconds:
            String(localized: "DMS (Degrees, Minutes, Seconds)")
        case .degreesDecimalMinutes:
            String(localized: "DDM (Degrees, Decimal Minutes)")
        }
    }

    private func applyCoordinate(latitude newLatitude: Double, longitude newLongitude: Double) {
        latitude = newLatitude
        longitude = newLongitude
        clearSearch()
        onChanged()
    }

    private func submitSearchOrCoordinates() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        parseError = nil
        searchErrorMessage = nil

        if let parsed = CoordinateParser.parse(trimmed) {
            applyCoordinate(latitude: parsed.latitude, longitude: parsed.longitude)
            return
        }

        if Self.looksLikeCoordinateAttempt(trimmed) {
            parseError = String(localized: "Invalid coordinates. Use DD (59.9139, 10.7522), DMS (59°54'50.0\"N 10°45'7.9\"E), or DDM (59°54.833'N 10°45.132'E).")
            return
        }

        if searchCompleter.resultsQuery == trimmed, let first = searchCompleter.results.first {
            selectSearchResult(first)
            return
        }

        searchNaturalLanguage(trimmed)
    }

    private static func looksLikeCoordinateAttempt(_ input: String) -> Bool {
        // Require a coordinate separator or degree/decimal marker alongside coordinate-only
        // characters so plain postal codes (e.g. "0150") still fall through to place search.
        let allowed = CharacterSet(charactersIn: "0123456789.,;+-°'′\"″NSEWnsew \t")
        let separators = CharacterSet(charactersIn: ".,;°'′\"″ ")
        let hasDigit = input.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
        let hasSeparator = input.unicodeScalars.contains { separators.contains($0) }
        let allAllowed = input.unicodeScalars.allSatisfy { allowed.contains($0) }
        return hasDigit && hasSeparator && allAllowed
    }

    private func updateMapPosition() {
        if let coord = coordinate {
            mapPosition = .region(MKCoordinateRegion(
                center: coord,
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
            ))
        } else {
            mapPosition = .region(Self.defaultRegion)
        }
    }

    private func selectSearchResult(_ result: MKLocalSearchCompletion) {
        performLocalSearch(MKLocalSearch.Request(completion: result))
    }

    private func searchNaturalLanguage(_ query: String) {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        performLocalSearch(request)
    }

    private func performLocalSearch(_ request: MKLocalSearch.Request) {
        activeLocalSearch?.cancel()
        searchErrorMessage = nil
        let search = MKLocalSearch(request: request)
        activeLocalSearch = search
        search.start { response, error in
            Task { @MainActor in
                guard activeLocalSearch === search else { return }
                activeLocalSearch = nil
                if let error {
                    let nsError = error as NSError
                    if nsError.domain == MKErrorDomain && nsError.code == MKError.placemarkNotFound.rawValue {
                        searchErrorMessage = String(localized: "Location not found.")
                    } else if nsError.code != NSUserCancelledError {
                        searchErrorMessage = String(localized: "Location search failed: \(error.localizedDescription)")
                    }
                    return
                }
                guard let item = response?.mapItems.first else {
                    searchErrorMessage = String(localized: "Location not found.")
                    return
                }
                if #available(macOS 26, *) {
                    let coord = item.location.coordinate
                    applyCoordinate(latitude: coord.latitude, longitude: coord.longitude)
                } else {
                    let coord = item.placemark.coordinate
                    applyCoordinate(latitude: coord.latitude, longitude: coord.longitude)
                }
            }
        }
    }
}

// MARK: - Location Search Completer

@Observable
class LocationSearchCompleter: NSObject, MKLocalSearchCompleterDelegate {
    var results: [MKLocalSearchCompletion] = []
    private(set) var resultsQuery: String = ""
    private(set) var errorMessage: String?
    @ObservationIgnored private var completer: MKLocalSearchCompleter?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var activeQuery: String = ""
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var dispatchedGeneration: UInt64 = 0

    override init() {
        super.init()
    }

    private func ensureCompleter() -> MKLocalSearchCompleter {
        if let completer { return completer }
        let created = MKLocalSearchCompleter()
        created.delegate = self
        created.resultTypes = [.address, .pointOfInterest]
        completer = created
        return created
    }

    func search(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        debounceTask?.cancel()
        debounceTask = nil
        errorMessage = nil
        guard !trimmed.isEmpty else {
            cancel()
            return
        }
        generation &+= 1
        let requestGeneration = generation
        activeQuery = trimmed
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled, self.generation == requestGeneration else { return }
            self.dispatchedGeneration = requestGeneration
            self.ensureCompleter().queryFragment = trimmed
        }
    }

    func cancel() {
        debounceTask?.cancel()
        debounceTask = nil
        generation &+= 1
        activeQuery = ""
        resultsQuery = ""
        results = []
        errorMessage = nil
        completer?.cancel()
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let completionResults = completer.results
        let fragment = completer.queryFragment
        Task { @MainActor in
            guard self.dispatchedGeneration == self.generation,
                  !self.activeQuery.isEmpty,
                  fragment == self.activeQuery else { return }
            self.errorMessage = nil
            self.results = completionResults
            self.resultsQuery = self.activeQuery
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        let nsError = error as NSError
        let isCancelled = error is CancellationError
            || nsError.code == NSUserCancelledError
            || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
        let fragment = completer.queryFragment
        let detail = error.localizedDescription
        Task { @MainActor in
            guard self.dispatchedGeneration == self.generation,
                  !self.activeQuery.isEmpty,
                  fragment == self.activeQuery else { return }
            if isCancelled { return }
            self.results = []
            self.resultsQuery = ""
            self.errorMessage = detail.isEmpty
                ? String(localized: "Place search is temporarily unavailable.")
                : String(localized: "Place search failed: \(detail)")
        }
    }
}
