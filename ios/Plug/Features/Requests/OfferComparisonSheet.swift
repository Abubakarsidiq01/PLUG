import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

/// Side-by-side comparison for up to 3 offers, keeping missing values explicit.
struct OfferComparisonSheet: View {
    // No token is 210pt; Layout.index minus s8 (208) keeps two columns visible on narrow phones.
    @Environment(\.dynamicTypeSize) private var typeSize
    fileprivate static let columnWidth = PlugTokens.Layout.index - PlugTokens.Space.s8
    let offers: [ServiceOffer]
    let budgetCents: Int?
    let onSelect: (ServiceOffer) -> Void
    @State private var chosenIds: [String]
    @Environment(\.dismiss) private var dismiss

    init(offers: [ServiceOffer], budgetCents: Int?, onSelect: @escaping (ServiceOffer) -> Void) {
        self.offers = offers
        self.budgetCents = budgetCents
        self.onSelect = onSelect
        _chosenIds = State(initialValue: Array(offers.prefix(3).map(\.id)))
    }

    private var compared: [ServiceOffer] {
        offers.filter { chosenIds.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    Text("Compare offers side by side.")
                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                    if offers.count > 3 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: PlugTokens.Space.s2) {
                                ForEach(offers) { offer in
                                    let selected = chosenIds.contains(offer.id)
                                    PlugChip(title: offer.businessName, selected: selected) {
                                        if selected {
                                            if chosenIds.count > 2 { chosenIds.removeAll { $0 == offer.id } }
                                        } else if chosenIds.count < 3 {
                                            chosenIds.append(offer.id)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                            ForEach(compared) { offer in column(offer) }
                        }
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: PlugTokens.Space.s3) {
                                ForEach(compared) { offer in
                                    column(offer)
                                }
                            }
                            .padding(.bottom, PlugTokens.Space.s2)
                        }
                    }
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .padding(.horizontal, PlugTokens.Space.s6)
                .padding(.top, PlugTokens.Space.s2)
                .padding(.bottom, PlugTokens.Space.s8)
            }
            .background(PlugTokens.Color.paper)
            .navigationTitle("Compare offers").navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .confirmationAction) { dismiss() })
        }
        .tint(PlugTokens.Color.ink900)
    }

    private func column(_ offer: ServiceOffer) -> some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(offer.businessName)
                    .plugText(.title3)
                    .fixedSize(horizontal: false, vertical: true)
                TruthBadge(label: offer.truthLabel, isOffer: true)
            }
            PlugDivider()
            cell("Price", money(offer.priceCents, offer.currency))
            cell("Budget", budgetDelta(offer), alert: budgetCents.map { offer.priceCents > $0 } ?? false)
            cell("Time", moment(offer.availableAt, includeTimeZone: true))
            cell("Distance", distance(offer.distanceM))
            cell("Score", scoreText(offer.providerScore) ?? "Not shared")
            cell("Source", sourceLabel(offer.source))
            cell("Address", offer.place?.address ?? "Not shared")
            Spacer(minLength: PlugTokens.Space.s2)
            Button("View offer") { onSelect(offer) }
                .buttonStyle(PlugButtonStyle(kind: .outline))
        }
        .padding(PlugTokens.Space.s4)
        .frame(width: typeSize.isAccessibilitySize ? nil : Self.columnWidth, alignment: .leading)
        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil, alignment: .leading)
        .background(PlugTokens.Color.card, in: shape)
        .overlay(shape.strokeBorder(PlugTokens.Color.rule300, lineWidth: PlugShape.rule))
    }

    private func cell(_ label: String, _ value: String, alert: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            Text(value).plugText(.bodySmall).monospacedDigit()
                .foregroundStyle(alert ? PlugTokens.Color.alert600 : PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func budgetDelta(_ offer: ServiceOffer) -> String {
        guard let budgetCents else { return "No budget set" }
        let delta = offer.priceCents - budgetCents
        if delta > 0 { return "+\(money(delta, offer.currency)) over" }
        if delta < 0 { return "\(money(-delta, offer.currency)) under" }
        return "At budget"
    }

    private func sourceLabel(_ source: ServiceOffer.Source) -> String {
        switch source {
        case .portal: return "In-app provider"
        case .sms: return "SMS provider"
        case .seed: return "Example offer"
        }
    }
}
