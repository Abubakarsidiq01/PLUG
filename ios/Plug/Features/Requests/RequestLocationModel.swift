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
}

@MainActor
final class RequestLocationModel: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    @Published var address = "" {
        didSet {
            if !applyingResolvedAddress && address != oldValue {
                generation = UUID(); location = nil; fixedAt = nil; label = nil; isWorking = false; geocoder.cancelGeocode()
            }
        }
    }
    private var applyingResolvedAddress = false
    @Published private(set) var location: RequestLocation?
    @Published private(set) var label: String?
    @Published private(set) var errorMessage: String?
    /// True when the error is that location access is off, so screens pick their copy by case.
    @Published private(set) var accessOff = false
    @Published private(set) var isWorking = false
    @Published private(set) var savedPlaces: [SavedPlace] = []
    /// When the current device fix was taken; nil for a typed address, which does not go stale.
    private(set) var fixedAt: Date?
    static let maxFixAge: TimeInterval = 10 * 60
    private static let savedPlacesKey = "plug.saved_places"
    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var generation = UUID()
    private var deviceGeneration: UUID?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        if let data = UserDefaults.standard.data(forKey: Self.savedPlacesKey),
           let decoded = try? JSONDecoder().decode([SavedPlace].self, from: data) {
            savedPlaces = decoded
        }
    }

    func setResolvedLocation(label: String, latitude: Double, longitude: Double, addressText: String? = nil) {
        let resolved = RequestLocation(latitude: latitude, longitude: longitude, precision: .coarse)
        guard resolved.isValid else { return }
        generation = UUID()
        deviceGeneration = nil
        geocoder.cancelGeocode()
        isWorking = false
        if let addressText {
            applyingResolvedAddress = true
            address = addressText
            applyingResolvedAddress = false
        }
        location = resolved
        fixedAt = nil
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
        if let data = try? JSONEncoder().encode(savedPlaces) {
            UserDefaults.standard.set(data, forKey: Self.savedPlacesKey)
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
        geocoder.cancelGeocode()
        deviceGeneration = nil
        location = nil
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
            accessOff = false
            fixedAt = nil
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

    func useDeviceLocation() {
        generation = UUID()
        deviceGeneration = generation
        geocoder.cancelGeocode()
        location = nil
        errorMessage = nil
        accessOff = false
        isWorking = true
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse: manager.requestLocation()
        default: denied()
        }
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard deviceGeneration == generation else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: manager.requestLocation()
        case .denied, .restricted: denied()
        default: break
        }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard deviceGeneration == generation else { return }
        deviceGeneration = nil
        isWorking = false
        guard let fix = locations.last, fix.horizontalAccuracy >= 0,
              abs(fix.timestamp.timeIntervalSinceNow) < 120 else {
            errorMessage = "A current location is unavailable. Enter an address below."
            return
        }
        location = RequestLocation(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude, precision: .coarse)
        fixedAt = fix.timestamp
        label = "Current approximate location"
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard deviceGeneration == generation else { return }
        deviceGeneration = nil
        isWorking = false
        errorMessage = "Location is unavailable. Enter an address below to continue."
    }
    private func denied() {
        deviceGeneration = nil
        isWorking = false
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
        if let near, near.isValid {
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
            suppressNextQuery = true
            suggestions = []
            completer.cancel()
            location.setResolvedLocation(label: display,
                                         latitude: coordinate.latitude,
                                         longitude: coordinate.longitude,
                                         addressText: display)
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
                        .disabled(disabled || autocomplete.resolving)
                        .accessibilityIdentifier("address-suggestion-\(index)")
                        if index < autocomplete.suggestions.count - 1 {
                            PlugDivider()
                        }
                    }
                }
                .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                    .strokeBorder(PlugTokens.Color.rule300, lineWidth: PlugShape.rule))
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
