import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

/// The offer in full, as a sheet over the results. Choosing asks the provider to confirm; it
/// never books by itself.
struct OfferDetailView: View {
    enum Choice { case none, available, unavailable }
    let offer: ServiceOffer
    let budgetCents: Int?
    let cached: Bool
    let service: RequestService?
    var choice: Choice = .none
    var choosing = false
    var canRetry = true
    var requiresMemberUpgrade = false
    var error: String? = nil
    var onChoose: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var expiredNow = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                PlaceAnswerClock(deadline: offer.expiresAt) { now in
                    let expired = offer.expiresAt <= now
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                            Text(offer.businessName).plugText(.display)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(offer.serviceName).plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                            if offer.source == .seed { caption("Example offer for preview. Nothing is booked.") }
                            if let line = scoreText(offer.providerScore) {
                                Text(line).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                            }
                        }
                        if expired {
                            PlugNotice(message: "This offer expired. Go back to check current offers.")
                        } else if cached {
                            PlugNotice(message: "This saved offer needs a fresh check. Go back and refresh.")
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .bottom, spacing: PlugTokens.Space.s3) {
                                priceText.fixedSize()
                                Spacer(minLength: 0)
                                TruthBadge(label: offer.truthLabel, large: true, isOffer: true).padding(.bottom, PlugTokens.Space.s3)
                            }
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                                priceText
                                TruthBadge(label: offer.truthLabel, large: true, isOffer: true)
                            }
                        }
                        if let budgetCents, offer.priceCents > budgetCents {
                            Text("This offer is \(money(offer.priceCents - budgetCents, offer.currency)) above your \(money(budgetCents, offer.currency)) budget.")
                                .plugText(.label).accessibilityIdentifier("offer-above-budget")
                        }
                        facts
                        if ![.confirmed, .recent].contains(offer.truthLabel) { explanation }
                        // Contract: shown to the asker as plain text. Untrusted, so never markup or a link.
                        if let note = offer.note {
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                                Text("Their note").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                                Text(verbatim: note).plugText(.body).fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("offer-note")
                        }
                        if let about = offer.business?.about {
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                                BusinessIdentity(name: offer.businessName, business: offer.business, score: offer.providerScore)
                                Text(about).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let links = offer.business?.links, !links.isEmpty {
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                                Text("See their work").plugText(.title2)
                                BusinessLinks(links: links)
                            }
                            .padding(.top, PlugTokens.Space.s2)
                        }
                        HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                            DetailsButton(title: "How choosing works") { OfferDetails(offer: offer) }
                            Spacer()
                            if RequestService.safetyEnabled, let service, offer.source == .portal {
                                SafetyLink(service: service, reference: offer.offerId, subtle: true)
                            }
                        }
                    }
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .padding(.horizontal, PlugTokens.Space.s6)
                    .padding(.top, PlugTokens.Space.s2)
                    .padding(.bottom, PlugTokens.Space.s8)
                }
            }
            .background(PlugTokens.Color.paper)
            // The request button stays in view while the details scroll.
            .safeAreaInset(edge: .bottom) {
                chooseSection(live: !cached && !expiredNow && offer.expiresAt > Date())
                    .padding(.horizontal, PlugTokens.Space.s6)
                    .padding(.vertical, PlugTokens.Space.s3)
                    .frame(maxWidth: .infinity)
                    .background(PlugTokens.Color.paper)
            }
            .task(id: offer.expiresAt) {
                expiredNow = false
                let wait = offer.expiresAt.timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                if !Task.isCancelled { expiredNow = true }
            }
            .navigationTitle("Offer").navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .modifier(FlatToolbarButton(label: "Close", showsTitle: true, placement: .confirmationAction) { dismiss() })
        }
        .tint(PlugTokens.Color.ink900)
    }

    @ViewBuilder private func chooseSection(live: Bool) -> some View {
        switch choice {
        case .available where live:
            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                caption("Nothing is booked until they confirm.")
                Button { onChoose() } label: {
                    ZStack {
                        Text("Request this provider").opacity(choosing ? 0 : 1)
                        if choosing {
                            HStack(spacing: PlugTokens.Space.s2) {
                                ProgressView().tint(PlugTokens.Color.paper).controlSize(.small)
                                Text("Asking them to confirm")
                            }
                        }
                    }
                }
                .buttonStyle(PlugButtonStyle(kind: .primary))
                .disabled(choosing || !canRetry)
                .accessibilityIdentifier("offer-choose")
                .accessibilityHint("Asks the provider to confirm. Nothing is booked until they do.")
                .plugTapFeedback(trigger: choosing)
                if requiresMemberUpgrade {
                    PlugNotice(title: "Sign in to book",
                               message: "Guest sessions can browse offers, but booking requires a verified account. Open Profile to sign in.")
                        .accessibilityIdentifier("offer-member-upgrade")
                } else if let error {
                    PlugNotice(message: error, tone: .alert)
                }
            }
        case .unavailable:
            caption("Booking isn’t available yet. Nothing was booked.")
                .accessibilityIdentifier("offer-booking-unavailable")
        default:
            EmptyView()
        }
    }

    private var priceText: some View {
        Text(money(offer.priceCents, offer.currency)).plugText(.hero).monospacedDigit()
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(typeSize.isAccessibilitySize ? 1 : 0.25)
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlugDivider()
            valueRow("Away", distance(offer.distanceM))
            valueRow("Earliest", moment(offer.availableAt, includeTimeZone: true))
            if let duration = offer.estimatedDurationM {
                valueRow("Estimated duration", "\(duration) min")
            }
            if let place = offer.place {
                valueRow("Where to find them", place.address)
            }
            valueRow("Offer ends", moment(offer.expiresAt, includeTimeZone: true), last: true)
        }
    }

    /// What the label means for this offer, in its own colour and edge.
    private var explanation: some View {
        let label = offer.truthLabel
        let shape = RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
        let dashed = ![ServiceOffer.TruthLabel.confirmed, .recent].contains(label)
        return HStack(alignment: .top, spacing: PlugTokens.Space.s3) {
            TruthGlyph(label: label, size: 18).foregroundStyle(label.foreground)
            Text(label.offerExplanation).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(PlugTokens.Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(label.surface, in: shape)
        .overlay { if dashed { shape.strokeBorder(label.border, style: StrokeStyle(lineWidth: PlugShape.rule, dash: [4, 3])) } }
        .accessibilityElement(children: .combine)
    }
}
