import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

struct SearchAreaSheet: View {
    @ObservedObject var location: RequestLocationModel
    @Environment(\.dismiss) private var dismiss
    @State private var placeName = ""
    @State private var savedNotice: String?
    @State private var removing: SavedPlace?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        Text("Your search area helps match your ask. Choose GPS, enter an address, or pick a saved place.")
                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        Button {
                            location.useDeviceLocation()
                            dismiss()
                        } label: {
                            Label("Use my approximate location", systemImage: "location.fill")
                        }
                        .buttonStyle(PlugButtonStyle(kind: .primary))
                        .accessibilityIdentifier("area-use-gps")
                        caption(location.followsDeviceLocation
                                ? "Updates automatically as you move while the app is open. Apple Maps uses it to list nearby places. PLUG receives it only when you ask."
                                : "Tap above to follow your current location again.")
                    }

                    PlugDivider()

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                        Text("Enter an address, city, or ZIP").plugText(.title3)
                        AddressAutocompleteField(title: "Street address, city, or ZIP",
                                                 location: location,
                                                 fieldIdentifier: "area-address-field")
                        if let error = location.errorMessage {
                            Text(error).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.alert600)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button(location.isWorking ? "Finding address…" : "Use this address") {
                            Task {
                                await location.resolveAddress()
                                if location.location != nil && location.errorMessage == nil {
                                    dismiss()
                                }
                            }
                        }
                        .buttonStyle(PlugButtonStyle(kind: .secondary))
                        .disabled(location.isWorking || location.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("area-use-address")

                        if let resolved = location.location, let resolvedLabel = location.label,
                           !location.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack(spacing: PlugTokens.Space.s2) {
                                PlugTextField(title: "Label (e.g. Home, Work)", text: $placeName)
                                Button("Save") {
                                    let chosen = placeName.trimmingCharacters(in: .whitespacesAndNewlines)
                                    location.savePlace(name: chosen.isEmpty ? "Saved place" : chosen,
                                                       address: resolvedLabel,
                                                       latitude: resolved.latitude,
                                                       longitude: resolved.longitude)
                                    savedNotice = "Saved \(chosen.isEmpty ? "Saved place" : chosen)."
                                    placeName = ""
                                }
                                .buttonStyle(PlugButtonStyle(kind: .outline, fullWidth: false))
                            }
                        }
                        if let savedNotice {
                            caption(savedNotice)
                        }
                    }

                    if !location.savedPlaces.isEmpty {
                        PlugDivider()
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                            Text("Saved places").plugText(.title3)
                            ForEach(location.savedPlaces) { place in
                                HStack(alignment: .center, spacing: PlugTokens.Space.s2) {
                                    Button {
                                        location.setResolvedLocation(label: place.name,
                                                                     latitude: place.latitude,
                                                                     longitude: place.longitude)
                                        dismiss()
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(place.name).plugText(.body).fontWeight(.semibold)
                                            Text(place.address).plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    Button {
                                        removing = place
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(PlugTokens.Color.ink600)
                                            .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove \(place.name)")
                                }
                                PlugDivider()
                            }
                        }
                    }
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .padding(PlugTokens.Space.s6)
            }
            .background(PlugTokens.Color.paper)
            .navigationTitle("Search area")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .confirmationAction) { dismiss() })
            .alert("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                   presenting: removing) { place in
                Button("Remove", role: .destructive) { location.removeSavedPlace(place.id) }
                Button("Cancel", role: .cancel) {}
            }
        }
        .presentationDetents([.large])
        .presentationBackground(PlugTokens.Color.paper)
        .presentationCornerRadius(PlugShape.sheet)
    }
}
