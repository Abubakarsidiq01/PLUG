import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

/// Report and Block. Hidden only when the server says it has neither for this interaction.
struct SafetyControl: View {
    let service: RequestService
    let reference: String
    var subtle = false
    @State private var missing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if RequestService.safetyEnabled, !missing {
                SafetyLink(service: service, reference: reference, subtle: subtle)
            }
        }
        .task(id: reference) {
            guard RequestService.safetyEnabled else { return }
            let offered = await service.offersSafety(reference)
            if !Task.isCancelled { missing = !offered }
        }
    }
}

/// The offer in full, as a sheet over the results. Choosing asks the provider to confirm; it
/// never books by itself.
struct OfferDetailView: View {
    enum Choice { case none, collecting, signIn, available, unavailable }
    static let collectingLine = "You can choose once PLUG finishes collecting replies."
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
    @State private var switchingAccount = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                PlaceAnswerClock(deadline: offer.expiresAt) { now in
                    let expired = offer.expiresAt <= now
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                        headline
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                            Text(offer.businessName).plugText(.title)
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
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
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
                            if let service, offer.source == .portal {
                                SafetyControl(service: service, reference: offer.offerId, subtle: true)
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
                    .background(PlugTokens.Color.card.ignoresSafeArea(edges: .bottom))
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
        if choice == .collecting {
            bar { caption(Self.collectingLine).accessibilityIdentifier("offer-collecting") }
        } else if choice == .signIn, live {
            bar {
                caption("Guest sessions can browse offers, but booking requires a verified account.")
                Button("Create account or sign in") { switchingAccount = true }
                .buttonStyle(PlugButtonStyle(kind: .primary))
                .accessibilityIdentifier("offer-sign-in")
                // Profile's own question: this guest's request is still running.
                .alert("Switch accounts?", isPresented: $switchingAccount) {
                    Button("Continue") {
                        dismiss()
                        NotificationCenter.default.post(name: AuthenticationModel.signInWanted, object: nil)
                    }
                    Button("Stay in guest account", role: .cancel) {}
                } message: {
                    Text("Signing into an existing account switches identities without merging your guest request or booking history.")
                }
            }
        } else if choice == .available, live {
            bar {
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
        } else if choice == .unavailable {
            bar {
                caption("Booking isn’t available yet. Nothing was booked.")
                    .accessibilityIdentifier("offer-booking-unavailable")
            }
        }
    }

    /// Solid: a price and a commitment never sit on glass.
    private func bar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) {
            PlugDivider()
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2, content: content)
                .padding(.horizontal, PlugTokens.Space.s6).padding(.vertical, PlugTokens.Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The price first and largest, with how sure it is beside it.
    private var headline: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: PlugTokens.Space.s4) {
                priceText.fixedSize()
                Spacer(minLength: 0)
                TruthBadge(label: offer.truthLabel, large: true, isOffer: true)
            }
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                priceText
                TruthBadge(label: offer.truthLabel, large: true, isOffer: true)
            }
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
        return HStack(alignment: .top, spacing: PlugTokens.Space.s2) {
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
