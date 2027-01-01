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
                                choice: choice(for: offer),
                                choosing: model.isSending, canRetry: model.canRetry && model.choosePause == nil,
                                requiresMemberUpgrade: model.requiresMemberUpgrade,
                                error: model.errorMessage ?? model.choosePause) {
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

    private func choice(for offer: ServiceOffer) -> OfferDetailView.Choice {
        guard offer.source != .seed, let request = model.request else { return .none }
        if request.nextAction == .waitForOffers { return .collecting }
        guard request.status == .ranked else { return .none }
        return isGuest ? .signIn : model.bookingUnavailable ? .unavailable : .available
    }

    var answerScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                answerBand
                VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                    failure
                    if model.bookingEnded {
                        PlugNotice(message: Reservation.endedLine).accessibilityIdentifier("booking-ended")
                    }
                    Group {
                        if model.askExpired {
                            PlugNotice(message: "This ask expired before you answered. Ask again.")
                                .accessibilityIdentifier("ask-expired")
                        } else if let question = model.askQuestion {
                            questionCard(question)
                        } else if let place = model.placeQuestion {
                            PlaceAnswerClock(deadline: place.answer?.expiresAt ?? place.webAnswer?.expiresAt) { now in
                                placeAnswer(place, now: now)
                            }
                        } else if let request = model.request {
                            serviceAnswer(request)
                        } else if showingBooking, model.isWorking {
                            ProgressView("Loading…")
                                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else if showingBooking, model.askId == nil, model.errorMessage == nil {
                            PlugNotice(message: "This ask has ended.")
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
        // A new booking opens at its header, not wherever the offers were scrolled to.
        .id(openBooking == nil)
    }

    func answerChrome<Content: View>(_ content: Content) -> some View {
        content
        .background(PlugTokens.Color.paper)
        .plugToast($toast)
        .navigationTitle(model.request == nil ? "Your ask" : "Your request")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(heroArea == nil || typeSize.isAccessibilitySize ? .visible : .automatic, for: .navigationBar)
        .refreshable { await model.refresh() }
        .sensoryFeedback(.success, trigger: model.offers.count) { (old: Int, new: Int) -> Bool in old == 0 && new > 0 }
        .sensoryFeedback(.error, trigger: model.errorMessage) { (_: String?, new: String?) -> Bool in new != nil }
        .modifier(FlatToolbarButton(systemImage: "arrow.clockwise", label: "Refresh",
                                    disabled: model.isWorking || !model.canRefresh || (!model.hasAsk && model.askId == nil),
                                    plate: overMap) {
            Task { await model.refresh() }
        })
        .modifier(PlugMapBar(title: model.request == nil ? "Your ask" : "Your request", shown: overMap,
                             back: showingBooking ? nil : { path = [] }))
    }

    /// The rough area behind a live request. An ended ask, a question or Unknown has no map.
    var heroArea: RequestLocation? {
        guard model.askQuestion == nil, let request = model.request,
              [.waitForOffers, .chooseOffer, .awaitSupplierConfirmation].contains(request.nextAction)
                || openBooking != nil || !model.offers.isEmpty else { return nil }
        return request.constraints.location
    }

    private var asking: Bool {
        model.askQuestion == nil && (model.request?.nextAction == .waitForOffers || model.placeQuestion?.status == .asking)
    }

    /// The reservation this page is about: pending, confirmed, or confirmed and since completed.
    var openBooking: Reservation? {
        guard model.askQuestion == nil, let request = model.request, let reservation = request.reservation else { return nil }
        switch request.nextAction {
        case .awaitSupplierConfirmation: return reservation
        case .showResult where reservation.status == .confirmed: return reservation
        default: return nil
        }
    }

    /// What was asked, or who it is booked with, over the map; then the live count of people asked.
    var answerBand: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlugHero(area: heroArea, radiusMeters: openBooking == nil ? model.request?.constraints.maxDistanceM : nil,
                     clearance: PlugTokens.Space.s16 + (openBooking == nil ? PlugTokens.Space.s2 : PlugTokens.Space.s12)) {
                if let reservation = openBooking { bookingHeader(reservation) } else { askHeader }
            }
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                if model.isCached {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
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
            .padding(.top, heroArea != nil && (model.isCached || asking) ? PlugTokens.Space.s6 : 0)
            .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    /// On glass every word is ink900.
    @ViewBuilder private var askHeader: some View {
        if let place = model.placeQuestion {
            SymbolTile(name: PlaceKind.resolve(place.placeName ?? place.text).rawValue)
        }
        Text(model.placeQuestion?.placeName ?? model.askedText).plugText(.title).foregroundStyle(PlugTokens.Color.ink900)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        if let place = model.placeQuestion, place.status == .asking {
            Text(place.liveContext?.topic.title ?? place.text)
                .plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let status = bandStatus {
            HStack(alignment: .firstTextBaseline, spacing: PlugTokens.Space.s2) {
                AskingPulse()
                Text(status).plugText(.body).foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if let request = model.request, heroArea != nil, !model.offers.isEmpty {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(offersTitle(request))
                Text("Within \(distance(request.constraints.maxDistanceM))")
            }
            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink900)
            .accessibilityElement(children: .combine)
        }
    }

    /// "Booked" appears only when the server says confirmed.
    @ViewBuilder private func bookingHeader(_ reservation: Reservation) -> some View {
        let confirmed = reservation.status == .confirmed
        let completed = model.request?.status == .completed
        let name = bookedName(reservation)
        Label {
            Text(completed ? "Service completed" : model.notVerified ? "Not verified" : confirmed ? "Confirmed by the provider" : "Action pending")
                .foregroundStyle(model.notVerified ? PlugTokens.Color.ink600 : PlugTokens.Color.ink900)
        } icon: {
            Group {
                if confirmed, !model.notVerified { DrawnCheck(size: 22, circled: true) } else { Image(systemName: "clock") }
            }.foregroundStyle(model.notVerified ? PlugTokens.Color.ink600 : PlugTokens.Color.brandGreen)
        }
        .plugText(.title3)
        Text(confirmed ? "Booked with \(name)" : "Waiting for \(name) to confirm")
            .plugText(.hero).foregroundStyle(PlugTokens.Color.ink900)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
            Text("Booking reference").plugText(.label)
            Text(reservation.bookingRef).plugDisplay(PlugTokens.TypeSize.title1, weight: 500).monospaced().kerning(4)
                .accessibilityLabel(reservation.bookingRef.map(String.init).joined(separator: " "))
        }
        .foregroundStyle(PlugTokens.Color.ink900)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("booking-ref")
    }

    private func bookedName(_ reservation: Reservation) -> String {
        let offer = model.offers.first { $0.offerId == reservation.offerId }
        return offer?.business?.name ?? offer?.place?.name ?? "the provider"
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
                peopleAsked(contacted: request.progress.contacted, replied: request.progress.replied,
                            summary: "\(request.progress.contacted) notified, \(request.progress.replied) replied",
                            spoken: "\(request.progress.replied) replied")
                // Only providers and helpers get local alerts.
                if request.expiresAt > Date() {
                    Text("PLUG can't alert you about offers yet. Check back before \(moment(request.expiresAt)).")
                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink900)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("offers-no-alerts")
                }
            }
            .accessibilityIdentifier("request-progress")
        } else if let place = model.placeQuestion, place.status == .asking {
            progressBox(deadline: place.expiresAt) {
                peopleAsked(contacted: place.progress.notified, replied: place.progress.answered,
                            summary: "\(place.progress.notified) notified, \(place.progress.opened) opened, \(place.progress.answered) answered",
                            spoken: "\(place.progress.opened) opened, \(place.progress.answered) answered")
            }
            .accessibilityIdentifier("place-progress")
        }
    }

    /// The server's count, largest on the page until there is an offer to look at.
    private func peopleAsked(contacted: Int, replied: Int, summary: String, spoken: String) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            if model.offers.isEmpty {
                Text(summary).plugText(.hero).monospacedDigit().foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            }
            PeopleProgress(contacted: contacted, replied: replied, summary: model.offers.isEmpty ? "" : summary, spokenCounts: spoken)
        }
    }

    func progressBox<Content: View>(deadline: Date, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            content()
            PlugDeadlineTag(until: deadline)
            PlugDivider()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func questionCard(_ question: ServiceRequest.Clarification) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            Text(question.question).plugText(.hero).fixedSize(horizontal: false, vertical: true)
            ForEach(question.options, id: \.value) { option in
                Button { Task { await model.answer(option.value) } } label: {
                    HStack {
                        Text(option.label).multilineTextAlignment(.leading)
                        Spacer(minLength: PlugTokens.Space.s4)
                        Image(systemName: "arrow.right").fontWeight(.medium).accessibilityHidden(true)
                    }
                }.buttonStyle(PlugButtonStyle(kind: .outline)).disabled(model.isWorking || !model.canRetry)
            }
            // Rewording needs the ask box, which only Home has.
            if !showingBooking {
                Button("Rephrase my ask") {
                    let current = model.askedText
                    model.prepareRetweak(text: current)
                    showValidation = false
                    textFocused = true
                }
                .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))
                .disabled(model.isWorking)
                .accessibilityIdentifier("clarify-rephrase")
            }
        }.foregroundStyle(PlugTokens.Color.ink900)
    }

    @ViewBuilder func serviceAnswer(_ request: ServiceRequest) -> some View {
        switch request.nextAction {
        case .answerClarification:
            if let question = request.clarification { questionCard(question) }
        case .waitForOffers:
            offerList(request)
            neighborReplies(request)
        case .awaitSupplierConfirmation:
            if let reservation = request.reservation { bookingCard(reservation) }
            neighborReplies(request)
        case .showResult where request.status == .completed:
            if let reservation = request.reservation { bookingCard(reservation) }
            #if DEBUG
            if ProcessInfo.processInfo.environment["PLUG_RATINGS_ENABLED"] == "YES",
               let client = service as? RequestService {
                JobRatingForm(service: client, requestID: request.requestId, active: $ratingActive)
                    .id(request.requestId)
            }
            #endif
        case .showResult where request.reservation?.status == .confirmed:
            if let reservation = request.reservation { bookingCard(reservation) }
            neighborReplies(request)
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
                    .disabled(model.isWorking || !model.canRefresh)
            }
            neighborReplies(request)
        case .showNoResult:
            switch request.noResultReason {
            case .notConfirmed:
                PlugNotice(title: "Not confirmed", message: ServiceRequest.NoResultReason.notConfirmed.explanation)
                    .accessibilityIdentifier("booking-not-confirmed")
            case .noCoverage:
                let radius = distance(request.constraints.maxDistanceM)
                PlugNotice(title: "No providers within \(radius)",
                           message: showingBooking ? "Nothing will be sent until you ask again."
                               : "Try a wider distance below, or change your area. Nothing will be sent until you ask again.")
                .accessibilityIdentifier("request-no-coverage")
                quickTweakChips(for: request)
                if !showingBooking {
                    Button("Change area") { showArea = true }
                        .buttonStyle(PlugButtonStyle(kind: .outline))
                        .accessibilityIdentifier("change-area")
                }
            case .clarificationUnanswered:
                PlugNotice(title: "Request expired", message: showingBooking ? "Start a new ask from Home."
                               : "Add the missing detail and ask again.")
            case .noOffers, nil:
                let noReplies = request.progress.contacted > 0 && request.progress.replied == 0
                let repliedWithoutOffers = request.progress.replied > 0 && request.progress.offersReady == 0
                nobody(noReplies ? "No replies" : repliedWithoutOffers ? "No offers from replies" : "No current offers",
                       repliedWithoutOffers ? "Providers replied, but none could make an offer."
                           : showingBooking ? "Start a new ask from Home to try again."
                           : "Try another time or edit your request.",
                       request.progress.contacted)
                quickTweakChips(for: request)
            }
        case .none:
            if request.reservation?.status == .canceled {
                PlugNotice(title: "This request was canceled", message: "Nothing is booked, and nobody else will be contacted.")
            } else {
                PlugNotice(title: "You stopped asking", message: "This request is closed. Nobody else will be contacted.")
            }
        }
    }

    @ViewBuilder func quickTweakChips(for request: ServiceRequest) -> some View {
        let base = request.text
        if !showingBooking {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: PlugTokens.Space.s2) {
                        if let cents = request.constraints.budgetCents {
                            let bumped = (cents / 100) + 15
                            tweakChip("Up to $\(bumped)", tweaked: "\(base), up to $\(bumped)")
                        }
                        if request.constraints.maxDistanceM < 16_093 {
                            tweakChip("Within 10 mi", tweaked: "\(base) within 10 miles")
                        }
                        tweakChip("Later today", tweaked: "\(base) later today")
                    }
                }
            }
            .accessibilityIdentifier("quick-tweak-chips")
        }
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

    /// The facts and actions of the reservation named in the header.
    func bookingCard(_ reservation: Reservation) -> some View {
        let offer = model.offers.first { $0.offerId == reservation.offerId }
        let name = bookedName(reservation)
        let confirmed = reservation.status == .confirmed
        let completed = model.request?.status == .completed
        let closed = completed || model.notVerified
        return VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if confirmed, let offer {
                BusinessIdentity(name: offer.businessName, business: offer.business, score: offer.providerScore)
            }
            VStack(spacing: 0) {
                if confirmed { PlugDivider() }
                if let offer {
                    valueRow("Price", money(offer.priceCents, offer.currency))
                    valueRow("Starts", moment(offer.availableAt, includeTimeZone: true))
                    if let place = offer.place {
                        valueRow("Where", place.address)
                    } else if confirmed, !closed, offer.source == .portal {
                        valueRow("Where", "Coordinate below")
                    }
                }
                if confirmed, let at = reservation.confirmedAt {
                    valueRow("Confirmed at", moment(at, includeTimeZone: true), last: true)
                } else {
                    valueRow("They confirm by", moment(reservation.deadline(startsAt: offer?.availableAt), includeTimeZone: true), last: true)
                }
            }
            Text(closed ? "This booking is closed." : confirmed ? "Both of you can quote this reference. Pay provider directly in person." : "Nothing is booked until they confirm.")
                .plugText(.body).fontWeight(confirmed ? .regular : .medium)
                .fixedSize(horizontal: false, vertical: true)
            if confirmed, let offer {
                VStack(spacing: PlugTokens.Space.s2) {
                    if let live = service as? RequestService, let requestId = model.request?.requestId {
                        BookingCoordinationCard(requestId: requestId, service: live, myRole: .customer, isPortal: offer.source == .portal,
                                                readOnly: closed)
                        BookingOutcomeCard(requestId: requestId, service: live, availableAt: offer.availableAt)
                    }
                    if !closed {
                    ShareLink(item: CalendarEventFile(reservation: reservation, offer: offer, name: name),
                              preview: SharePreview("\(offer.serviceName) with \(name)")) {
                        Label("Add to Calendar", systemImage: "calendar.badge.plus")
                    }
                    .buttonStyle(PlugButtonStyle(kind: .secondary))
                    }
                    if let place = offer.place,
                       let url = CalendarEventFile.mapsURL(for: "\(place.name), \(place.address)") {
                        Button { openURL(url) } label: {
                            Label("Open in Maps", systemImage: "map")
                        }
                        .buttonStyle(PlugButtonStyle(kind: .tertiary))
                    }
                }
                if let live = service as? RequestService, offer.source == .portal {
                    SafetyControl(service: live, reference: offer.offerId, subtle: true)
                }
            }
        }
        .plugCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(confirmed ? "booking-confirmed" : "booking-pending")
    }
}
