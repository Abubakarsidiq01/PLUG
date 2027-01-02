import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

extension AskView {
    var orderedOffers: [ServiceOffer] {
        switch offerOrder {
        case .soonest: return model.offers.enumerated().sorted {
            if $0.element.availableAt != $1.element.availableAt { return $0.element.availableAt < $1.element.availableAt }
            if $0.element.priceCents != $1.element.priceCents { return $0.element.priceCents < $1.element.priceCents }
            if $0.element.distanceM != $1.element.distanceM { return $0.element.distanceM < $1.element.distanceM }
            return $0.offset < $1.offset
        }.map(\.element)
        case .suggested: return model.offers
        case .price: return model.offers.enumerated().sorted {
            $0.element.priceCents == $1.element.priceCents ? $0.offset < $1.offset : $0.element.priceCents < $1.element.priceCents
        }.map(\.element)
        case .distance: return model.offers.enumerated().sorted {
            $0.element.distanceM == $1.element.distanceM ? $0.offset < $1.offset : $0.element.distanceM < $1.element.distanceM
        }.map(\.element)
        }
    }

    @ViewBuilder func offerList(_ request: ServiceRequest) -> some View {
        if !model.offers.isEmpty {
            if model.offers.contains(where: { $0.place != nil }) {
                SearchAreaMap(location: request.constraints.location, radius: request.constraints.maxDistanceM,
                              offers: model.offers, onSelect: { selectedOffer = $0 })
                    .id(request.requestId)
            }
            if model.offers.contains(where: { $0.source == .seed }) { caption(Self.exampleNote) }
            let sortLayout = typeSize >= .xxxLarge ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            sortLayout {
                Text("\(model.offers.count) \(model.offers.count == 1 ? "offer" : "offers")")
                    .plugText(.hero).accessibilityAddTraits(.isHeader)
                if model.offers.count > 1 {
                    if typeSize < .xxxLarge { Spacer() }
                    if model.offers.count > 2 {
                        Button("Compare offers") { comparingOffers = true }
                            .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
                            .accessibilityIdentifier("offers-compare")
                    }
                    Menu {
                        Picker("Sort offers", selection: $offerOrder) {
                            ForEach(OfferOrder.allCases, id: \.self) { order in Text(order.rawValue).tag(order) }
                        }
                    } label: {
                        Label(offerOrder.rawValue, systemImage: "arrow.up.arrow.down").plugText(.action)
                            .foregroundStyle(PlugTokens.Color.brandGreen).frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("offers-sort")
                }
            }
            if request.nextAction == .waitForOffers {
                caption(OfferDetailView.collectingLine).accessibilityIdentifier("offers-collecting")
            }
            // While replies are still coming in, the progress box above shows the same time.
            if request.status == .ranked, request.nextAction != .waitForOffers {
                caption("Open until \(moment(request.expiresAt))").accessibilityIdentifier("offers-open-until")
            }
            VStack(alignment: .leading, spacing: 0) {
                PlugDivider()
                ForEach(Array(orderedOffers.enumerated()), id: \.element.id) { index, offer in
                    VStack(spacing: 0) {
                        offerRow(offer).padding(.vertical, PlugTokens.Space.s4)
                        PlugDivider()
                    }
                    .plugArrival(index)
                }
            }
        }
    }

    /// Neighbor replies, in their own section and never mixed into the offers above.
    @ViewBuilder func neighborReplies(_ request: ServiceRequest) -> some View {
        if let live = service as? RequestService, live.client.environment.neighborsEnabled, !isGuest {
            NeighborRepliesSection(service: live, requestId: request.requestId).id(request.requestId)
        }
    }

    /// An offer as a row between hairlines: the name in the serif, and the price, larger, opposite.
    func offerRow(_ offer: ServiceOffer) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
            : AnyLayout(HStackLayout(spacing: PlugTokens.Space.s4))
        return PlaceAnswerClock(deadline: offer.expiresAt) { now in
        let expired = offer.expiresAt <= now
        // Expired rows use ink600 (no opacity) so contrast stays at or above 4.5:1.
        let main = expired ? PlugTokens.Color.ink600 : PlugTokens.Color.ink900
        Button { selectedOffer = offer } label: {
            layout {
                BusinessPortrait(name: offer.businessName, photo: offer.business?.photoBase64, size: 52)
                VStack(alignment: .leading, spacing: 4) {
                    Text(offer.businessName).plugText(.title3)
                        .foregroundStyle(main)
                        .fixedSize(horizontal: false, vertical: true)
                    if expired {
                        Text("Expired").plugText(.label)
                            .foregroundStyle(PlugTokens.Color.alert600)
                            .accessibilityIdentifier("offer-row-expired")
                    }
                    let facts = [moment(offer.availableAt), distance(offer.distanceM)] + [scoreText(offer.providerScore)].compactMap { $0 }
                    Text(facts.joined(separator: " · "))
                        .plugText(.bodySmall).foregroundStyle(main)
                        .accessibilityLabel(facts.joined(separator: ", "))
                    TruthBadge(label: offer.truthLabel, isOffer: true)
                    if let budget = model.request?.constraints.budgetCents, offer.priceCents > budget {
                        Text("+\(money(offer.priceCents - budget, offer.currency)) over budget")
                            .plugText(.caption).fontWeight(.semibold)
                            .foregroundStyle(PlugTokens.Color.alert600)
                            .accessibilityIdentifier("offer-above-budget")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    Text(money(offer.priceCents, offer.currency))
                        .plugText(.title2).monospacedDigit()
                        .foregroundStyle(expired ? PlugTokens.Color.ink600 : PlugTokens.Color.brandGreen)
                    Image(systemName: "chevron.right")
                        .foregroundStyle(PlugTokens.Color.ink600)
                        .frame(minWidth: 24, minHeight: 44)
                        .accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("offer-row")
        .accessibilityHint("Shows offer details")
        }
    }

    func offersTitle(_ request: ServiceRequest) -> String {
        let service = request.constraints.serviceName ?? "Offers"
        guard let budget = request.constraints.budgetCents else { return service }
        return "\(service), budget \(money(budget, request.constraints.currency))"
    }

    /// A place question: the human answer, the designed Unknown, and the web answer below them.
    @ViewBuilder func placeAnswer(_ place: PlaceQuestion, now: Date) -> some View {
        if place.status == .asking {
            EmptyView()
        } else if let answer = place.currentAnswer(at: now) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                Text(place.liveContext?.topic.title ?? place.text).plugText(.title3)
                ResultHeadline(value: answer.value, label: answer.truthLabel)
                Text(answer.summary).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                PlaceSources(answer: answer)
                caption("This answer stops being current at \(answer.expiresAt.formatted(date: .omitted, time: .shortened)).")
            }
            .plugCard()
        } else {
            let expired = place.status == .answered && (place.answer?.expiresAt ?? .distantFuture) <= now
            let hasReplies = place.progress.answered > 0
            let canInvite = (service as? RequestService)?.client.environment.liveChecksEnabled == true
            let nobodyAsked = place.nobodyAsked && !expired
            let message = place.liveContext?.places.count == 0
                ? (showingBooking ? "Start a new ask from Home with a neighborhood or landmark."
                   : "Add a neighborhood or landmark to identify the branch.")
                : (place.liveContext?.places.count ?? 0) > 1 ? "Choose a branch to see current answers."
                : expired ? (showingBooking ? "The last answer expired. Start a new ask from Home."
                             : "The last answer expired. Ask again for a fresh check.")
                : nobodyAsked ? "PLUG didn't ask anyone about this place."
                : place.liveContext != nil && canInvite ? "You can ask people nearby to check."
                : place.liveContext != nil ? "Try checking this place again later."
                : place.progress.answered > 0 ? "The replies didn’t establish a current answer."
                : "No one nearby could check this time."
            let ambiguous = place.liveContext.map { $0.places.count != 1 } ?? false
            let fallback = nobodyAsked ? "Not known"
                : hasReplies || place.liveContext != nil ? "No current answer" : showingBooking ? "No replies" : "No replies yet"
            PlugNotice(title: ambiguous ? "Which location?" : expired ? "Answer expired" : fallback,
                       unknown: true, subject: place.placeName, message: message,
                       detail: nobodyAsked && !ambiguous ? (place.liveContext != nil && canInvite ? "You can ask people nearby to check." : nil)
                           : place.liveContext != nil ? "No one has been contacted for this ask."
                           : "\(place.progress.notified) notified, \(place.progress.answered) answered")
                .accessibilityIdentifier("request-unknown")
            if let web = place.webAnswer, web.canDisplay(at: now) { WebAnswerCard(answer: web) }
        }
        if let context = place.liveContext, let live = service as? RequestService,
           live.client.environment.liveChecksEnabled {
            ForEach(context.places, id: \.placeId) { branch in
                Button(context.places.count == 1 ? "See what people there said" : branch.name) {
                    liveSelection = LiveSelection(place: branch, topic: context.topic)
                }
                .buttonStyle(PlugButtonStyle(kind: context.places.count == 1 ? .primary : .outline))
                .accessibilityIdentifier("ask-live-" + branch.placeId)
            }
        }
    }

    func nobody(_ title: String, _ detail: String, _ notified: Int, subject: String? = nil) -> some View {
        PlugNotice(title: title, unknown: true, subject: subject, message: detail,
                   detail: notified == 0 ? "Nobody was notified" : notified == 1 ? "1 person notified" : "\(notified) people notified")
            .accessibilityIdentifier("request-unknown")
    }

    @ViewBuilder var actions: some View {
        if model.askExpired {
            Button("Ask again") {
                if showingBooking {
                    dismiss()
                    onAskAgain(model.askedText)
                } else {
                    model.askAgain(model.askedText)
                    showValidation = false
                    textFocused = true
                }
            }
            .buttonStyle(FlowActionStyle(primary: true))
            // Only Home clears its ask here, which waits for a running read.
            .disabled(!showingBooking && model.isWorking)
            .accessibilityIdentifier("ask-again")
        } else if let request = model.request, request.status.canCancel, !(showingBooking && model.notVerified) {
            cancelButton(request)
                .buttonStyle(FlowActionStyle(destructive: true))
                .accessibilityIdentifier("request-cancel")
        } else if !showingBooking && model.placeQuestion?.status != .asking {
            // While the one question is open, answering it is the task; starting over is secondary.
            let hasLiveChoice = (model.placeQuestion?.liveContext?.places.count ?? 0) > 0
                && (service as? RequestService)?.client.environment.liveChecksEnabled == true
            let editableRequest = model.request?.nextAction == .showNoResult ? model.request : nil
            let editablePlace = model.placeQuestion.flatMap {
                $0.status != .asking && $0.currentAnswer(at: Date()) == nil ? $0 : nil
            }
            let editable = editableRequest != nil || editablePlace != nil
            if let request = editableRequest {
                Button("Edit request") {
                    model.startAgain()
                    model.text = request.text
                    showValidation = false
                    textFocused = true
                }
                .buttonStyle(FlowActionStyle(primary: true))
                .disabled(model.isWorking)
                .accessibilityIdentifier("request-edit")
            } else if let place = editablePlace {
                Button("Edit request") {
                    model.startAgain()
                    model.text = place.text
                    showValidation = false
                    textFocused = true
                }
                .buttonStyle(FlowActionStyle(primary: !hasLiveChoice))
                .disabled(model.isWorking)
                .accessibilityIdentifier("request-edit")
            }
            Button("Ask something else") { model.startAgain(); showValidation = false }
                .buttonStyle(FlowActionStyle(primary: model.askQuestion == nil && model.request?.clarification == nil
                    && !editable && !hasLiveChoice && !ratingActive))
                .disabled(model.isWorking)
        }
    }

    // MARK: Shared

    /// Says what failed and whether anything was saved.
    @ViewBuilder var failure: some View {
        if let message = model.errorMessage {
            PlugNotice(message: message,
                       tone: .alert,
                       actionTitle: model.hasAsk || model.askId != nil ? "Retry update" : nil,
                       actionDisabled: model.isWorking || !model.canRefresh) { Task { await model.refresh() } }
                .accessibilityIdentifier("request-error")
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
        }
    }
    func fieldError(_ value: String) -> some View {
        Label(value, systemImage: "exclamationmark.triangle.fill")
            .plugText(.bodySmall).fontWeight(.semibold).foregroundStyle(PlugTokens.Color.alert600)
            .fixedSize(horizontal: false, vertical: true)
    }
}
