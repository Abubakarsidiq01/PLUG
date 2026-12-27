import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

extension AskView {
    // MARK: 2 to 4. The answer

    var answerScreen: some View {
        answerChrome(answerScroll)
            .sheet(item: $selectedOffer) { offer in
                OfferDetailView(offer: offer, budgetCents: model.request?.constraints.budgetCents, cached: model.isCached, service: service as? RequestService,
                                choice: model.request?.status == .ranked && offer.source != .seed
                                    ? (model.bookingUnavailable ? .unavailable : .available) : .none,
                                choosing: model.isWorking, canRetry: model.canRetry,
                                requiresMemberUpgrade: model.requiresMemberUpgrade,
                                error: model.errorMessage) {
                    Task { await model.select(offer) }
                }
                    // Full height: at the medium detent the sheet edge cut through text, which the
                    // accessibility audit reports as clipped.
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(PlugTokens.Color.paper)
                    .presentationCornerRadius(PlugShape.sheet)
            }
            .sheet(isPresented: $comparingOffers) {
                OfferComparisonSheet(offers: orderedOffers, budgetCents: model.request?.constraints.budgetCents) { offer in
                    comparingOffers = false
                    selectedOffer = offer
                }
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(PlugTokens.Color.paper)
                    .presentationCornerRadius(PlugShape.sheet)
            }
            .onChange(of: model.request?.reservation) { previous, _ in
                guard scenePhase == .active, !model.isCached,
                      let message = model.request?.bookingAnnouncement(after: previous) else { return }
                AccessibilityNotification.Announcement(message).post()
            }
            // Chosen: the sheet gives way to the pending reservation the server returned.
            .onChange(of: model.request?.status) { _, status in
                if status != .ranked { selectedOffer = nil }
            }
    }

    var answerScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                answerBand
                VStack(alignment: .leading, spacing: model.offers.isEmpty ? PlugTokens.Space.s6 : 12) {
                    failure
                    Group {
                        if let question = model.askQuestion {
                            questionCard(question)
                        } else if let place = model.placeQuestion {
                            PlaceAnswerClock(deadline: place.answer?.expiresAt ?? place.webAnswer?.expiresAt) { now in
                                placeAnswer(place, now: now)
                            }
                        } else if let request = model.request {
                            serviceAnswer(request)
                        }
                    }
                    // Offers fade up row by row (offerList); the rest of a server change lands in place.
                    actions
                    if let request = model.request, model.askQuestion == nil {
                        DetailsButton { RequestDetails(request: request) }
                    } else if let place = model.placeQuestion {
                        DetailsButton { PlaceDetails(place: place) }
                    }
                }
                .padding(.horizontal, PlugTokens.Space.s6)
                .padding(.top, PlugTokens.Space.s6)
                .padding(.bottom, PlugTokens.Space.s4)
                .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .foregroundStyle(PlugTokens.Color.ink900)
        }
    }

    func answerChrome<Content: View>(_ content: Content) -> some View {
        content
        .background(PlugTokens.Color.paper)
        .plugToast($toast)
        .navigationTitle(model.request == nil ? "Your ask" : "Your request")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .refreshable { await model.refresh() }
        .sensoryFeedback(.success, trigger: model.offers.count) { (old: Int, new: Int) -> Bool in old == 0 && new > 0 }
        .sensoryFeedback(.error, trigger: model.errorMessage) { (_: String?, new: String?) -> Bool in new != nil }
        .modifier(FlatToolbarButton(systemImage: "arrow.clockwise", label: "Refresh", disabled: model.isWorking || !model.canRetry) {
            Task { await model.refresh() }
        })
    }

    /// The ask itself in the serif, the status in plain words, and the live count of people
    /// being asked between hairlines.
    var answerBand: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            if let place = model.placeQuestion {
                SymbolTile(name: PlaceKind.resolve(place.placeName ?? place.text).rawValue)
            }
            Text(model.placeQuestion?.placeName ?? model.askedText).plugText(.display).foregroundStyle(PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let place = model.placeQuestion, place.status == .asking {
                Text(place.liveContext?.topic.title ?? place.text)
                    .plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let status = bandStatus {
                HStack(alignment: .firstTextBaseline, spacing: PlugTokens.Space.s2) {
                    AskingPulse()
                    Text(status).plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.isCached {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Label("Saved result. Refresh to check it is still current.", systemImage: "clock.arrow.circlepath")
                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink900)
                        .accessibilityIdentifier("request-cached")
                    if let at = model.refreshedAt {
                        caption("Last updated \(moment(at))")
                    }
                }
            }
            // Lands in place: a moving layout under the counts read as a moving target.
            progressCard
        }
        .padding(.horizontal, PlugTokens.Space.s6)
        .padding(.top, PlugTokens.Space.s4)
        .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    var bandStatus: String? {
        if model.askQuestion == nil, let request = model.request, request.nextAction == .waitForOffers {
            if let name = request.constraints.serviceName?.lowercased() {
                return "Asking nearby providers for \(name)"
            }
            return "Asking nearby providers"
        }
        if model.askQuestion == nil, model.request?.nextAction == .awaitSupplierConfirmation {
            return nil
        }
        if let place = model.placeQuestion, place.status == .asking {
            return "Asking people near \(place.placeName ?? "this place")"
        }
        return nil
    }

    /// Reply counts come from the server; the visual never implies elapsed-time progress.
    @ViewBuilder var progressCard: some View {
        if model.askQuestion == nil, let request = model.request, request.nextAction == .waitForOffers {
            progressBox(deadline: request.expiresAt) {
                PeopleProgress(contacted: request.progress.contacted, replied: request.progress.replied,
                               note: "Offers from people nearby show up here.")
            }
            .accessibilityIdentifier("request-progress")
        } else if let place = model.placeQuestion, place.status == .asking {
            progressBox(deadline: place.expiresAt) {
                PeopleProgress(contacted: place.progress.notified, replied: place.progress.answered,
                               summary: "\(place.progress.notified) notified, \(place.progress.opened) opened, \(place.progress.answered) answered",
                               spokenCounts: "\(place.progress.opened) opened, \(place.progress.answered) answered",
                               note: "Checking with people nearby.")
            }
            .accessibilityIdentifier("place-progress")
        }
    }

    func progressBox<Content: View>(deadline: Date, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            PlugDivider()
            content()
            PlugDeadlineTag(until: deadline)
            PlugDivider()
        }
        .padding(.top, PlugTokens.Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func questionCard(_ question: ServiceRequest.Clarification) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                Text(question.question).plugText(.display).fixedSize(horizontal: false, vertical: true)
                Text("One quick detail to find the right help.").plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
            }
            ForEach(question.options, id: \.value) { option in
                Button { Task { await model.answer(option.value) } } label: {
                    HStack {
                        Text(option.label).multilineTextAlignment(.leading)
                        Spacer(minLength: PlugTokens.Space.s3)
                        Image(systemName: "arrow.right").fontWeight(.medium).accessibilityHidden(true)
                    }
                }.buttonStyle(PlugButtonStyle(kind: .outline)).disabled(model.isWorking || !model.canRetry)
            }
            Button("Rephrase my ask") {
                let current = model.askedText
                model.prepareRetweak(text: current)
                showValidation = false
                textFocused = true
            }
            .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
            .disabled(model.isWorking)
            .accessibilityIdentifier("clarify-rephrase")
        }.foregroundStyle(PlugTokens.Color.ink900)
    }

    @ViewBuilder func serviceAnswer(_ request: ServiceRequest) -> some View {
        switch request.nextAction {
        case .answerClarification:
            if let question = request.clarification { questionCard(question) }
        case .waitForOffers:
            offerList(request)
        case .awaitSupplierConfirmation:
            if let reservation = request.reservation { bookingCard(reservation) }
        case .showResult where request.status == .completed:
            PlugNotice(title: "Service completed", message: "This booking is closed.")
            #if DEBUG
            if ProcessInfo.processInfo.environment["PLUG_RATINGS_ENABLED"] == "YES",
               let client = service as? RequestService {
                JobRatingForm(service: client, requestID: request.requestId, active: $ratingActive)
                    .id(request.requestId)
            }
            #endif
        case .showResult where request.reservation?.status == .confirmed:
            if let reservation = request.reservation { bookingCard(reservation) }
        case .chooseOffer, .showResult:
            if request.isRecovering, !model.offers.isEmpty {
                PlugNotice(title: request.reservation?.status == .timedOut ? "They didn't confirm in time" : "They couldn't confirm",
                           message: "Here are your other offers.",
                           detail: "Nothing was booked. Choose another offer below.")
                    .accessibilityIdentifier("booking-recovery")
            }
            offerList(request)
            if model.offers.isEmpty, !model.isWorking {
                nobody("No current offers", "Refresh to check whether this request is still open.", request.progress.contacted)
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(PlugButtonStyle(kind: .outline))
                    .disabled(model.isWorking || !model.canRetry)
            }
        case .showNoResult:
            switch request.noResultReason {
            case .notConfirmed:
                PlugNotice(title: "Not confirmed", message: ServiceRequest.NoResultReason.notConfirmed.explanation)
                    .accessibilityIdentifier("booking-not-confirmed")
            case .noCoverage:
                let radius = distance(request.constraints.maxDistanceM)
                PlugNotice(title: "No providers within \(radius)",
                           message: "Edit your distance or try another area. Nothing will be sent until you ask again.",
                           actionTitle: "Change area") {
                    showArea = true
                }
                .accessibilityIdentifier("request-no-coverage")
                quickTweakChips(for: request)
            case .clarificationUnanswered:
                PlugNotice(title: "Request expired", message: "Add the missing detail and ask again.")
            case .noOffers, nil:
                let noReplies = request.progress.contacted > 0 && request.progress.replied == 0
                let repliedWithoutOffers = request.progress.replied > 0 && request.progress.offersReady == 0
                nobody(noReplies ? "No replies" : repliedWithoutOffers ? "No offers from replies" : "No current offers",
                       repliedWithoutOffers ? "Providers replied, but none could make an offer."
                           : "Try another time or edit your request.",
                       request.progress.contacted)
                quickTweakChips(for: request)
            }
        case .none:
            if request.reservation?.status == .canceled {
                PlugNotice(title: "You canceled this request", message: "Nothing is booked, and nobody else will be contacted.")
            } else {
                PlugNotice(title: "You stopped asking", message: "This request is closed. Nobody else will be contacted.")
            }
        }
    }

    func quickTweakChips(for request: ServiceRequest) -> some View {
        let base = request.text
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            Text("Try adjusting").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: PlugTokens.Space.s2) {
                    if let cents = request.constraints.budgetCents {
                        let bumped = (cents / 100) + 15
                        tweakChip("Up to $\(bumped)", tweaked: "\(base), up to $\(bumped)")
                    }
                    tweakChip("Within 10 mi", tweaked: "\(base) within 10 miles")
                    tweakChip("Later today", tweaked: "\(base) later today")
                }
            }
        }
        .accessibilityIdentifier("quick-tweak-chips")
    }

    func tweakChip(_ label: String, tweaked: String) -> some View {
        Button(label) {
            model.prepareRetweak(text: tweaked)
            showValidation = false
            textFocused = true
        }
        .buttonStyle(PlugButtonStyle(kind: .outline, fullWidth: false))
        .disabled(model.isWorking)
    }

    /// The reservation, pending or confirmed. "Booked" appears only when the server says confirmed.
    func bookingCard(_ reservation: Reservation) -> some View {
        let offer = model.offers.first { $0.offerId == reservation.offerId }
        let name = offer?.business?.name ?? offer?.place?.name ?? "the provider"
        let confirmed = reservation.status == .confirmed
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if confirmed {
                Label { Text("Confirmed by the provider") } icon: { DrawnCheck(size: 22, circled: true) }
                    .plugText(.title3).foregroundStyle(PlugTokens.Color.brandGreen)
                if let offer {
                    BusinessIdentity(name: name, business: offer.business, score: offer.providerScore)
                }
            } else {
                Overline("Action pending")
            }
            Text(confirmed ? "Booked with \(name)" : "Waiting for \(name) to confirm")
                .plugText(.display).fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text("Booking reference").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                Text(reservation.bookingRef).plugDisplay(PlugTokens.TypeSize.hero, weight: 500).monospaced().kerning(4)
                    .accessibilityLabel(reservation.bookingRef.map(String.init).joined(separator: " "))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("booking-ref")
            VStack(spacing: 0) {
                PlugDivider()
                if let offer {
                    valueRow("Price", money(offer.priceCents, offer.currency))
                    valueRow("Starts", moment(offer.availableAt, includeTimeZone: true))
                    if let place = offer.place {
                        valueRow("Where", place.address)
                    } else if offer.source == .portal {
                        valueRow("Where", "Coordinate below")
                    }
                }
                if confirmed, let at = reservation.confirmedAt {
                    valueRow("Confirmed at", moment(at, includeTimeZone: true), last: true)
                } else {
                    valueRow("They confirm by", moment(reservation.confirmBy, includeTimeZone: true), last: true)
                }
            }
            Text(confirmed ? "Both of you can quote this reference. Pay provider directly in person." : "Nothing is booked until they confirm.")
                .plugText(.body).fontWeight(confirmed ? .regular : .medium)
                .fixedSize(horizontal: false, vertical: true)
            if confirmed, let offer {
                VStack(spacing: PlugTokens.Space.s2) {
                    if let live = service as? RequestService, let requestId = model.request?.requestId {
                        BookingCoordinationCard(requestId: requestId, service: live, myRole: .customer, isPortal: offer.source == .portal)
                        BookingOutcomeCard(requestId: requestId, service: live, availableAt: offer.availableAt)
                    }
                    ShareLink(item: CalendarEventFile(reservation: reservation, offer: offer, name: name),
                              preview: SharePreview("\(offer.serviceName) with \(name)")) {
                        Label("Add to Calendar", systemImage: "calendar.badge.plus")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .secondary))
                    if let place = offer.place,
                       let url = CalendarEventFile.mapsURL(for: "\(place.name), \(place.address)") {
                        Button { openURL(url) } label: {
                            Label("Open in Maps", systemImage: "map")
                        }
                        .buttonStyle(PlugButtonStyle(kind: .outline))
                    }
                }
            } else if !confirmed {
                caption("If they can't make it, you can choose from your other offers.")
            }
        }
        .plugCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(confirmed ? "booking-confirmed" : "booking-pending")
    }
}
