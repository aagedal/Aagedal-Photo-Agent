import SwiftUI
@preconcurrency import CoreLocation
@preconcurrency import MapKit

nonisolated struct CurrentLocationCoordinate: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
}

@Observable
final class CurrentLocationProvider: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    private(set) var coordinate: CurrentLocationCoordinate?
    private(set) var isLocating = false
    private(set) var errorMessage: String?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    private var locationTask: Task<Void, Never>?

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
                self.finish(with: "Location Services are turned off. Turn them on in System Settings → Privacy & Security → Location Services.")
                return
            }
            self.requestAuthorizedLocation()
        }
    }

    func cancel() {
        locationTask?.cancel()
        locationTask = nil
        isLocating = false
        manager.stopUpdatingLocation()
    }

    @concurrent
    nonisolated private static func locationServicesEnabled() async -> Bool {
        CLLocationManager.locationServicesEnabled()
    }

    private func requestAuthorizedLocation() {
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            manager.requestLocation()
        case .denied:
            finish(with: "Location access is denied. Allow it in System Settings → Privacy & Security → Location Services.")
        case .restricted:
            finish(with: "Location access is restricted on this Mac.")
        @unknown default:
            finish(with: "The current location is unavailable.")
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            guard self.isLocating else { return }
            switch status {
            case .authorizedAlways, .authorizedWhenInUse:
                self.manager.requestLocation()
            case .denied:
                self.finish(with: "Location access is denied. Allow it in System Settings → Privacy & Security → Location Services.")
            case .restricted:
                self.finish(with: "Location access is restricted on this Mac.")
            case .notDetermined:
                break
            @unknown default:
                self.finish(with: "The current location is unavailable.")
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last,
              location.horizontalAccuracy >= 0 else {
            Task { @MainActor in
                self.finish(with: "The current location could not be determined.")
            }
            return
        }

        let coordinate = CurrentLocationCoordinate(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude
        )
        Task { @MainActor in
            self.coordinate = coordinate
            self.isLocating = false
            self.errorMessage = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let message: String
        if let locationError = error as? CLError, locationError.code == .denied {
            message = "Location access is denied. Allow it in System Settings → Privacy & Security → Location Services."
        } else {
            message = "Could not get the current location: \(error.localizedDescription)"
        }
        Task { @MainActor in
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

    // Reverse geocoding parameters
    var isBatchMode: Bool = false
    var isReverseGeocoding: Bool = false
    var geocodingError: String? = nil
    var geocodingProgress: String = ""
    var onReverseGeocode: (() -> Void)? = nil

    @State private var coordinateInput = ""
    @State private var parseError: String?
    @State private var displayFormat: CoordinateFormat = .decimalDegrees
    @State private var mapPosition: MapCameraPosition = .automatic
    @State private var currentLocationProvider = CurrentLocationProvider()
    @AppStorage private var isCollapsed: Bool

    init(
        latitude: Binding<Double?>,
        longitude: Binding<Double?>,
        onChanged: @escaping () -> Void,
        focusKey: String? = nil,
        focusedField: FocusState<String?>.Binding? = nil,
        isBatchMode: Bool = false,
        isReverseGeocoding: Bool = false,
        geocodingError: String? = nil,
        geocodingProgress: String = "",
        onReverseGeocode: (() -> Void)? = nil,
        collapseStorageKey: String = "gpsLocationCollapsed"
    ) {
        self._latitude = latitude
        self._longitude = longitude
        self.onChanged = onChanged
        self.focusKey = focusKey
        self.focusedField = focusedField
        self.isBatchMode = isBatchMode
        self.isReverseGeocoding = isReverseGeocoding
        self.geocodingError = geocodingError
        self.geocodingProgress = geocodingProgress
        self.onReverseGeocode = onReverseGeocode
        self._isCollapsed = AppStorage(wrappedValue: false, collapseStorageKey)
    }

    // Search state
    @State private var isSearching = false
    @State private var searchText = ""
    @State private var searchCompleter = LocationSearchCompleter()
    @State private var activeLocalSearch: MKLocalSearch?
    @State private var searchErrorMessage: String?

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
            // Header row: chevron + title + search button
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isCollapsed.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        Text("GPS Location")
                            .font(.headline)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    isSearching.toggle()
                    if !isSearching {
                        searchText = ""
                        searchCompleter.results = []
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Search for a location")
                .accessibilityLabel("Search for a location")
            }

            // Search field (always visible when searching, regardless of collapse)
            if isSearching {
                searchView
            }

            if !isCollapsed {
                mapView

                if coordinate != nil {
                    coordinateDisplay
                }

                coordinateInputField

                if let error = parseError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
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

                if let error = searchErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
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
            currentLocationProvider.cancel()
        }
    }

    // MARK: - Search

    @ViewBuilder
    private var searchView: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("Search location...", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .onChange(of: searchText) { _, newValue in
                    searchCompleter.search(query: newValue)
                }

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

    // MARK: - Coordinate Display

    @ViewBuilder
    private var coordinateDisplay: some View {
        if let lat = latitude, let lon = longitude {
            HStack(spacing: 4) {
                Picker("Format", selection: $displayFormat) {
                    ForEach(CoordinateFormat.allCases, id: \.self) { format in
                        Text(format.rawValue).tag(format)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 160)
                .controlSize(.small)

                Text(CoordinateParser.format(latitude: lat, longitude: lon, format: displayFormat))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)

                Spacer()

                Button {
                    let text = CoordinateParser.format(latitude: lat, longitude: lon, format: displayFormat)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Copy coordinates")
                .accessibilityLabel("Copy coordinates")
            }
        }
    }

    // MARK: - Input

    private var coordinateInputField: some View {
        HStack(spacing: 4) {
            if let focusedField, let focusKey {
                TextField("e.g. 59.9139, 10.7522", text: $coordinateInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .focused(focusedField, equals: focusKey)
                    .onSubmit { setCoordinates() }
            } else {
                TextField("e.g. 59.9139, 10.7522", text: $coordinateInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .onSubmit { setCoordinates() }
            }

            Button { setCoordinates() } label: {
                Image(systemName: "checkmark")
            }
            .disabled(coordinateInput.trimmingCharacters(in: .whitespaces).isEmpty)
            .help("Set coordinates")
            .accessibilityLabel("Set coordinates")

            if let onReverseGeocode {
                // Keep `.help` on a non-disabled wrapper: AppKit does not reliably show
                // tooltips attached directly to a disabled SwiftUI Button (the common state
                // before coordinates have been entered).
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
                        }
                    }
                    .accessibilityLabel(isBatchMode
                        ? "Auto-fill City and Country for selected images"
                        : "Auto-fill City and Country from GPS")
                    .disabled((!hasGPS && !isBatchMode) || isReverseGeocoding)
                }
                .help(isBatchMode ? "Auto-fill City/Country for all selected images" : "Auto-fill City and Country from GPS")
            }

            if hasGPS {
                Button(role: .destructive) {
                    latitude = nil
                    longitude = nil
                    coordinateInput = ""
                    parseError = nil
                    mapPosition = .region(Self.defaultRegion)
                    onChanged()
                } label: {
                    Image(systemName: "trash")
                }
                .help("Remove GPS")
                .accessibilityLabel("Remove GPS")
            }
        }
    }

    // MARK: - Helpers

    private func setCoordinates() {
        parseError = nil
        guard let result = CoordinateParser.parse(coordinateInput) else {
            parseError = "Invalid coordinates. Use DD (59.9139, 10.7522), DMS (59°54'50.0\"N 10°45'7.9\"E), or DDM (59°54.833'N 10°45.132'E)."
            return
        }
        latitude = result.latitude
        longitude = result.longitude
        parseError = nil
        onChanged()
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
        activeLocalSearch?.cancel()
        searchErrorMessage = nil
        let request = MKLocalSearch.Request(completion: result)
        let search = MKLocalSearch(request: request)
        activeLocalSearch = search
        search.start { response, error in
            Task { @MainActor in
                guard activeLocalSearch === search else { return }
                activeLocalSearch = nil
                if let error {
                    let nsError = error as NSError
                    if nsError.domain == MKErrorDomain && nsError.code == MKError.placemarkNotFound.rawValue {
                        searchErrorMessage = "Location not found."
                    } else if nsError.code != NSUserCancelledError {
                        searchErrorMessage = "Location search failed: \(error.localizedDescription)"
                    }
                    return
                }
                guard let item = response?.mapItems.first else { return }
                if #available(macOS 26, *) {
                    let coord = item.location.coordinate
                    latitude = coord.latitude
                    longitude = coord.longitude
                } else {
                    let coord = item.placemark.coordinate
                    latitude = coord.latitude
                    longitude = coord.longitude
                }
                onChanged()
                isSearching = false
                searchText = ""
                searchCompleter.results = []
            }
        }
    }
}

// MARK: - Location Search Completer

@Observable
class LocationSearchCompleter: NSObject, MKLocalSearchCompleterDelegate {
    var results: [MKLocalSearchCompletion] = []
    private(set) var errorMessage: String?
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func search(query: String) {
        errorMessage = nil
        if query.isEmpty {
            results = []
        } else {
            completer.queryFragment = query
        }
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let completionResults = completer.results
        Task { @MainActor in
            self.errorMessage = nil
            self.results = completionResults
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        let detail = error.localizedDescription
        Task { @MainActor in
            self.results = []
            self.errorMessage = detail.isEmpty
                ? "Place search is temporarily unavailable."
                : "Place search failed: \(detail)"
        }
    }
}
