import CoreLocation
import Foundation
import MapKit
import SwiftUI

struct SavedPlace: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var address: String
    let latitude: Double
    let longitude: Double

    /// The old list every account on the phone shared. It belongs to nobody, so it is only ever deleted.
    static let sharedKey = "plug.saved_places"
    static func key(for userId: String) -> String { "plug.saved_places." + userId }
}

@MainActor
final class RequestLocationModel: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    @Published var address = "" {
        didSet {
            if !applyingResolvedAddress && address != oldValue {
                generation = UUID(); location = nil; fixedAt = nil; label = nil; areaName = nil; isWorking = false; geocoder.cancelGeocode()
            }
        }
    }
    private var applyingResolvedAddress = false
    @Published private(set) var location: RequestLocation?
    /// Increments on every valid device/resolved fix so waiters wake even at identical coarse coordinates.
    @Published private(set) var fixSequence = 0
    @Published private(set) var label: String?
    /// Reverse-geocoded city/state (e.g. "Ruston, LA") for the current device GPS fix.
    @Published private(set) var areaName: String?
    @Published private(set) var errorMessage: String?
    /// True when the error is that location access is off, so screens pick their copy by case.
    @Published private(set) var accessOff = false
    @Published private(set) var isWorking = false
    /// Location is allowed and the first silent fix is on its way; turns off after 6 s without one.
    @Published private(set) var awaitingFix = false
    private var awaitingFixTimeout: Task<Void, Never>?
    @Published private(set) var savedPlaces: [SavedPlace] = []
    /// True while the area follows device GPS automatically; false once the user picks a manual address.
    @Published private(set) var followsDeviceLocation = true
    /// When the current device fix was taken; nil for a typed address, which does not go stale.
    private(set) var fixedAt: Date?
    static let maxFixAge: TimeInterval = 10 * 60
    private let savedPlacesKey: String?
    private let defaults: UserDefaults
    private let manager: CLLocationManager
    private let geocoder = CLGeocoder()
    private var generation = UUID()
    private var deviceGeneration: UUID?
    private var locationTimeout: Task<Void, Never>?
    private var lastGeocodedLocation: CLLocation?
    private var isFollowing = false
    private var bestFix: CLLocation?
    private var refineTask: Task<Void, Never>?

    /// Without a `userId` no saved address is read from or written to the phone.
    init(userId: String? = nil, manager: CLLocationManager = CLLocationManager(), defaults: UserDefaults = .standard) {
        savedPlacesKey = userId.map(SavedPlace.key(for:))
        self.defaults = defaults
        self.manager = manager
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 500
        if let savedPlacesKey, let data = defaults.data(forKey: savedPlacesKey),
           let decoded = try? JSONDecoder().decode([SavedPlace].self, from: data) {
            savedPlaces = decoded
        }
    }

    func setResolvedLocation(label: String, latitude: Double, longitude: Double,
                             addressText: String? = nil, areaName: String? = nil) {
        let resolved = RequestLocation(latitude: latitude, longitude: longitude, precision: .coarse)
        guard resolved.isValid else { return }
        generation = UUID()
        deviceGeneration = nil
        locationTimeout?.cancel()
        locationTimeout = nil
        stopFollowingUpdates()
        followsDeviceLocation = false
        geocoder.cancelGeocode()
        lastGeocodedLocation = nil
        isWorking = false
        if let addressText {
            applyingResolvedAddress = true
            address = addressText
            applyingResolvedAddress = false
        }
        location = resolved
        fixSequence += 1
        fixedAt = nil
        self.areaName = (areaName?.isEmpty == false) ? areaName : nil
        errorMessage = nil
        accessOff = false
        self.label = label
    }

    func savePlace(name: String, address: String, latitude: Double, longitude: Double) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = RequestLocation(latitude: latitude, longitude: longitude, precision: .coarse)
        guard !cleanName.isEmpty, !cleanAddress.isEmpty, resolved.isValid else { return }
        if let index = savedPlaces.firstIndex(where: { $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) {
            savedPlaces[index] = SavedPlace(id: savedPlaces[index].id, name: cleanName, address: cleanAddress,
                                            latitude: latitude, longitude: longitude)
        } else {
            savedPlaces.append(SavedPlace(id: UUID().uuidString, name: cleanName, address: cleanAddress,
                                          latitude: latitude, longitude: longitude))
        }
        persistSavedPlaces()
    }

    func removeSavedPlace(_ id: String) {
        savedPlaces.removeAll { $0.id == id }
        persistSavedPlaces()
    }

    private func persistSavedPlaces() {
        if let savedPlacesKey, let data = try? JSONEncoder().encode(savedPlaces) {
            defaults.set(data, forKey: savedPlacesKey)
        }
    }

    @discardableResult
    func resolveAddress(_ rawAddress: String) async -> RequestLocation? {
        address = rawAddress
        await resolveAddress()
        return location
    }

    func resolveAddress() async {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 200 else {
            errorMessage = "Enter a street address and city, up to 200 characters."
            return
        }
        generation = UUID()
        let current = generation
        locationTimeout?.cancel()
        locationTimeout = nil
        stopFollowingUpdates()
        followsDeviceLocation = false
        geocoder.cancelGeocode()
        lastGeocodedLocation = nil
        deviceGeneration = nil
        location = nil
        areaName = nil
        errorMessage = nil
        isWorking = true
        do {
            let matches = try await geocoder.geocodeAddressString(value)
            guard generation == current else { return }
            guard matches.count == 1, let match = matches.first, let coordinate = match.location?.coordinate else {
                errorMessage = "We could not identify one location. Add the street, city and state, then try again."
                isWorking = false
                return
            }
            location = RequestLocation(latitude: coordinate.latitude, longitude: coordinate.longitude, precision: .coarse)
            fixSequence += 1
            accessOff = false
            fixedAt = nil
            areaName = [match.locality, match.administrativeArea].compactMap { $0 }.joined(separator: ", ")
            label = [match.name, match.locality, match.administrativeArea].compactMap { $0 }.joined(separator: ", ")
        } catch {
            guard generation == current else { return }
            errorMessage = "The address could not be checked. Your address is kept; reconnect and try again."
        }
        if generation == current { isWorking = false }
    }

    /// A device fix older than ten minutes is asked for again before it is sent with an ask.
    func isStale(now: Date = Date()) -> Bool { Self.isStale(fixedAt: fixedAt, now: now) }
    static func isStale(fixedAt: Date?, now: Date) -> Bool {
        guard let fixedAt else { return false }
        return now.timeIntervalSince(fixedAt) > maxFixAge
    }

    /// `prompting: false` never raises a system location prompt.
    func useDeviceLocation(prompting: Bool = true) {
        if !prompting && manager.authorizationStatus == .notDetermined { return }
        generation = UUID()
        let current = generation
        deviceGeneration = current
        followsDeviceLocation = true
        locationTimeout?.cancel()
        locationTimeout = nil
        geocoder.cancelGeocode()
        errorMessage = nil
        accessOff = false

        switch manager.authorizationStatus {
        case .notDetermined:
            location = nil
            areaName = nil
            isWorking = true
            manager.requestWhenInUseAuthorization()
            scheduleLocationTimeout(for: current)
        case .authorizedAlways, .authorizedWhenInUse:
            // If CoreLocation already has a recent valid fix, deliver it immediately without
            // clearing state or risking a stalled requestLocation() callback.
            if let existing = manager.location,
               Self.isPrecise(existing),
               abs(existing.timestamp.timeIntervalSinceNow) < Self.maxFixAge {
                applyDeviceFix(existing, explicit: true)
                startFollowingUpdates()
                return
            }
            location = nil
            areaName = nil
            isWorking = true
            bestFix = nil
            // Tighter settings only while this request refines; endDeviceRequest() restores them.
            manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            manager.distanceFilter = kCLDistanceFilterNone
            if prompting && manager.accuracyAuthorization == .reducedAccuracy {
                manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "AskNearby")
            }
            scheduleRefineWindow(for: current)
            // Restarting startUpdatingLocation() always triggers a fresh callback and never
            // hits CoreLocation's "Ignoring requestLocation due to ongoing location" drop.
            stopFollowingUpdates()
            startFollowingUpdates()
            scheduleLocationTimeout(for: current)
        default:
            denied()
        }
    }

    /// Quietly keeps the displayed area in sync with the device while the app is open,
    /// without prompting for permission if the user has not already granted it.
    func startFollowingIfAuthorized() {
        guard followsDeviceLocation else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            startFollowingUpdates()
            guard location == nil || isStale() else { return }
            awaitingFix = true
            awaitingFixTimeout?.cancel()
            awaitingFixTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.awaitingFix = false
            }
        default:
            break
        }
    }

    func pauseFollowing() {
        awaitingFixTimeout?.cancel()
        awaitingFix = false
        if deviceGeneration != nil {
            endDeviceRequest()
            errorMessage = Self.noFixMessage
        }
        stopFollowingUpdates()
    }

    private static let noFixMessage = "Couldn’t get your location right now. Enter an address below to continue."

    /// Every way a device request ends: no timer left behind, and the ordinary following accuracy back on.
    private func endDeviceRequest() {
        deviceGeneration = nil
        locationTimeout?.cancel()
        locationTimeout = nil
        refineTask?.cancel()
        refineTask = nil
        bestFix = nil
        isWorking = false
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 500
    }

    private func scheduleLocationTimeout(for token: UUID) {
        locationTimeout?.cancel()
        locationTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, !Task.isCancelled, self.deviceGeneration == token else { return }
            self.endDeviceRequest()
            self.errorMessage = Self.noFixMessage
        }
    }

    static let preciseAccuracy: CLLocationAccuracy = 200
    static func isPrecise(_ fix: CLLocation) -> Bool {
        fix.horizontalAccuracy >= 0 && fix.horizontalAccuracy <= preciseAccuracy
    }

    /// After ~4 s (inside the 6 s timeout) take the best fix seen so far instead of waiting on a precise one.
    private func scheduleRefineWindow(for token: UUID) {
        refineTask?.cancel()
        refineTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.deviceGeneration == token, let best = self.bestFix else { return }
            self.applyDeviceFix(best, explicit: true)
        }
    }

    private func startFollowingUpdates() {
        guard !isFollowing else { return }
        isFollowing = true
        manager.startUpdatingLocation()
    }

    private func stopFollowingUpdates() {
        guard isFollowing else { return }
        isFollowing = false
        manager.stopUpdatingLocation()
    }

    private func applyDeviceFix(_ fix: CLLocation, explicit: Bool) {
        if explicit { endDeviceRequest() }
        let movedFar = lastGeocodedLocation.map { fix.distance(from: $0) >= 350 } ?? true
        let reduced = manager.accuracyAuthorization == .reducedAccuracy
        let device = RequestLocation(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude, precision: .coarse)
        location = device
        fixSequence += 1
        fixedAt = fix.timestamp
        label = reduced ? "Approximate area (Precise Location is off)" : "Current approximate location"
        errorMessage = nil
        accessOff = false
        guard movedFar || areaName == nil else { return }
        lastGeocodedLocation = fix
        let current = generation
        geocoder.cancelGeocode()
        // Apple receives the rounded point, never the exact fix.
        let coarse = device.coarsened
        let approximate = CLLocation(latitude: coarse.latitude, longitude: coarse.longitude)
        Task { [weak self] in
            guard let self else { return }
            if let placemark = try? await self.geocoder.reverseGeocodeLocation(approximate).first,
               self.generation == current {
                let city = [placemark.locality, placemark.administrativeArea]
                    .compactMap { $0 }
                    .joined(separator: ", ")
                if !city.isEmpty {
                    // Reduced-accuracy fixes are fuzzed by km, so the city may be a neighbour.
                    self.areaName = reduced ? "Near \(city)" : city
                }
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            if deviceGeneration == generation {
                stopFollowingUpdates()
                startFollowingUpdates()
                if refineTask == nil { scheduleRefineWindow(for: generation) }
            } else if followsDeviceLocation {
                startFollowingUpdates()
            }
        case .denied, .restricted:
            stopFollowingUpdates()
            if deviceGeneration == generation { denied() }
        default: break
        }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let isExplicitRequest = (deviceGeneration == generation)
        guard isExplicitRequest || (followsDeviceLocation && isFollowing) else { return }
        guard let fix = locations.last, fix.horizontalAccuracy >= 0,
              abs(fix.timestamp.timeIntervalSinceNow) < Self.maxFixAge else {
            if isExplicitRequest {
                endDeviceRequest()
                errorMessage = "A current location is unavailable. Enter an address below."
            }
            return
        }
        if isExplicitRequest, !Self.isPrecise(fix) {
            // Wi-Fi/cell or fuzzed fix: keep the best and wait for a precise one or the refine window.
            if fix.horizontalAccuracy < (bestFix?.horizontalAccuracy ?? .infinity) { bestFix = fix }
            return
        }
        applyDeviceFix(fix, explicit: isExplicitRequest)
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard deviceGeneration == generation else { return }
        endDeviceRequest()
        errorMessage = "Location is unavailable. Enter an address below to continue."
    }
    private func denied() {
        endDeviceRequest()
        accessOff = true
        errorMessage = "Location access is off. You can still search by entering an address below."
    }
}

/// Live address and place autocomplete powered natively by MapKit (`MKLocalSearchCompleter` + `MKLocalSearch`).
/// Requires no external API keys or billing and keeps queries strictly on Apple's platform geocoder.
@MainActor
final class AddressAutocompleteModel: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    @Published private(set) var resolving = false
    @Published private(set) var errorMessage: String?

    private let completer = MKLocalSearchCompleter()
    private var suppressNextQuery = false

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func updateQuery(_ text: String, near: RequestLocation? = nil) {
        errorMessage = nil
        if suppressNextQuery {
            suppressNextQuery = false
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            suggestions = []
            completer.cancel()
            return
        }
        if let near = near?.coarsened, near.isValid {
            let center = CLLocationCoordinate2D(latitude: near.latitude, longitude: near.longitude)
            completer.region = MKCoordinateRegion(center: center, latitudinalMeters: 40_000, longitudinalMeters: 40_000)
        }
        completer.queryFragment = trimmed
    }

    func clear() {
        suggestions = []
        errorMessage = nil
        completer.cancel()
    }

    func select(_ completion: MKLocalSearchCompletion, into location: RequestLocationModel) async -> Bool {
        resolving = true
        errorMessage = nil
        defer { resolving = false }
        let request = MKLocalSearch.Request(completion: completion)
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first, let coordinate = item.placemark.location?.coordinate else {
                errorMessage = "Couldn’t find coordinates for that address. Try another match."
                return false
            }
            let display = Self.formattedLabel(from: completion, placemark: item.placemark)
            let cityState = [item.placemark.locality, item.placemark.administrativeArea]
                .compactMap { $0 }
                .joined(separator: ", ")
            suppressNextQuery = true
            suggestions = []
            completer.cancel()
            location.setResolvedLocation(label: display,
                                         latitude: coordinate.latitude,
                                         longitude: coordinate.longitude,
                                         addressText: display,
                                         areaName: cityState.isEmpty ? nil : cityState)
            return true
        } catch {
            errorMessage = "Couldn’t look up that address right now. Try again."
            return false
        }
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let top = Array(completer.results.prefix(5))
        Task { @MainActor [weak self] in
            self?.suggestions = top
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.suggestions = []
        }
    }

    private static func formattedLabel(from completion: MKLocalSearchCompletion, placemark: CLPlacemark) -> String {
        let parts = [completion.title, completion.subtitle]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !parts.isEmpty { return parts.joined(separator: ", ") }
        return [placemark.name, placemark.locality, placemark.administrativeArea]
            .compactMap { $0 }
            .joined(separator: ", ")
    }
}

/// Reusable text field with instant MapKit address auto-suggestions styled with PlugTokens.
struct AddressAutocompleteField: View {
    let title: String
    @ObservedObject var location: RequestLocationModel
    var fieldIdentifier: String? = nil
    var disabled = false
    var onResolved: () -> Void = {}

    @StateObject private var autocomplete = AddressAutocompleteModel()

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            field
            if autocomplete.resolving {
                HStack(spacing: PlugTokens.Space.s2) {
                    ProgressView().controlSize(.small)
                    Text("Selecting address…").plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                }
            }
            if let error = autocomplete.errorMessage {
                Text(error).plugText(.caption).foregroundStyle(PlugTokens.Color.alert600)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !autocomplete.suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(autocomplete.suggestions.enumerated()), id: \.offset) { index, suggestion in
                        Button {
                            Task {
                                if await autocomplete.select(suggestion, into: location) {
                                    onResolved()
                                }
                            }
                        } label: {
                            HStack(alignment: .top, spacing: PlugTokens.Space.s3) {
                                Image(systemName: "mappin.and.ellipse")
                                    .font(.system(size: PlugTokens.TypeSize.body, weight: .medium))
                                    .foregroundStyle(PlugTokens.Color.brandGreen)
                                    .padding(.top, 2)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(suggestion.title)
                                        .plugText(.body).fontWeight(.medium)
                                        .foregroundStyle(PlugTokens.Color.ink900)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if !suggestion.subtitle.isEmpty {
                                        Text(suggestion.subtitle)
                                            .plugText(.caption)
                                            .foregroundStyle(PlugTokens.Color.ink600)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, PlugTokens.Space.s3)
                            .padding(.horizontal, PlugTokens.Space.s3)
                            .frame(minHeight: PlugTokens.minTouchTarget, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .multilineTextAlignment(.leading)
                        .accessibilityElement(children: .combine)
                        .disabled(disabled || autocomplete.resolving)
                        .accessibilityIdentifier("address-suggestion-\(index)")
                        if index < autocomplete.suggestions.count - 1 {
                            PlugDivider()
                        }
                    }
                }
                .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                    .strokeBorder(PlugTokens.Color.rule200, lineWidth: PlugShape.rule))
                .accessibilityIdentifier("address-suggestions")
            }
        }
        .onChange(of: location.address) { _, newValue in
            autocomplete.updateQuery(newValue, near: location.location)
        }
        .onDisappear { autocomplete.clear() }
    }

    @ViewBuilder private var field: some View {
        let base = PlugTextField(title: title, text: $location.address)
            .textContentType(.fullStreetAddress)
            .autocorrectionDisabled()
            .disabled(disabled || autocomplete.resolving)
        if let fieldIdentifier {
            base.accessibilityIdentifier(fieldIdentifier)
        } else {
            base
        }
    }
}
