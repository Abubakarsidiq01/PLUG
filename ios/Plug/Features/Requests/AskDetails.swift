import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Details

/// A time the server sent: the clock alone today, the day too otherwise.
func moment(_ date: Date, includeTimeZone: Bool = false) -> String {
    let base = Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
        : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    guard includeTimeZone, let zone = TimeZone.current.abbreviation(for: date) else { return base }
    return "\(base) \(zone)"
}

func detailSection<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
        Text(title).plugText(.title2).foregroundStyle(PlugTokens.Color.ink900).accessibilityAddTraits(.isHeader)
        content()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
}

/// The illustrated stand-in when there is no position to show: no coordinates were sent.
struct DetailsArt: View {
    let art: String
    let title: String
    let line: String
    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
            SymbolTile(name: art, size: 54)
            Text(title).plugText(.title).fixedSize(horizontal: false, vertical: true)
            caption(line)
        }
    }
}

/// The search area of a service request: the approximate point the request carries, with a soft
/// circle for its distance limit. No pin, so it never reads as a precise position.
struct SearchAreaMap: View {
    let location: RequestLocation
    let radius: Int
    var offers: [ServiceOffer] = []
    var onSelect: (ServiceOffer) -> Void = { _ in }
    @State private var pins: [String: CLLocationCoordinate2D] = [:]
    @State private var showPrices = false

    var body: some View {
        let centre = CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
        let span = Double(radius) * 2.8
        let shape = RoundedRectangle(cornerRadius: PlugShape.illustration, style: .continuous)
        if !offers.isEmpty {
            Button { showPrices.toggle() } label: {
                Label(showPrices ? "Hide map" : "Show offers on the map", systemImage: "map")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        if offers.isEmpty || showPrices {
            Map(initialPosition: .region(MKCoordinateRegion(center: centre, latitudinalMeters: span, longitudinalMeters: span)),
                interactionModes: showPrices ? [.zoom, .pan] : []) {
                MapCircle(center: centre, radius: CLLocationDistance(radius))
                    .foregroundStyle(PlugTokens.Color.brandGreen.opacity(0.06))
                    .stroke(PlugTokens.Color.brandGreen.opacity(0.5), lineWidth: 1)
                Annotation("Search center", coordinate: centre) {
                    Circle().fill(PlugTokens.Color.ink900).frame(width: PlugTokens.Space.s3, height: PlugTokens.Space.s3)
                        .overlay(Circle().stroke(PlugTokens.Color.paper, lineWidth: 2))
                }.annotationTitles(.hidden)
                ForEach(offers) { offer in
                    if let point = pins[offer.id] {
                        Annotation(offer.businessName, coordinate: point) {
                            Button { onSelect(offer) } label: {
                                Text(money(offer.priceCents, offer.currency))
                                    .plugText(.label).fontWeight(.semibold)
                                    .foregroundStyle(PlugTokens.Color.paper)
                                    .padding(.horizontal, PlugTokens.Space.s2)
                                    .padding(.vertical, PlugTokens.Space.s1)
                                    .frame(minWidth: PlugTokens.minTouchTarget, minHeight: PlugTokens.minTouchTarget)
                                    .background(PlugTokens.Color.brandGreen,
                                                in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                            }.accessibilityLabel("\(offer.businessName), \(money(offer.priceCents, offer.currency))")
                        }.annotationTitles(.hidden)
                    }
                }
            }
            .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll, showsTraffic: false))
            .mapControls { }
            .frame(height: offers.isEmpty ? 220 : 175)
            .clipShape(shape)
            .overlay(shape.strokeBorder(PlugTokens.Color.rule300, lineWidth: PlugShape.rule))
            .accessibilityIdentifier("details-map")
            Color.clear.frame(height: 0).task(id: offers.map(\.id)) {
                        guard showPrices else { return }
                        pins = [:]
                        let geocoder = CLGeocoder()
                        let origin = CLLocation(latitude: centre.latitude, longitude: centre.longitude)
                        for offer in offers.prefix(10) {
                            guard !Task.isCancelled else { return }
                            guard let address = offer.place?.address, !address.isEmpty,
                                  let matches = try? await geocoder.geocodeAddressString(address),
                                  matches.count == 1, let match = matches.first,
                                  match.thoroughfare != nil, match.subThoroughfare != nil,
                                  let point = match.location, point.distance(from: origin) <= Double(radius),
                                  !Task.isCancelled else { continue }
                            pins[offer.id] = point.coordinate
                        }
                    }
        }
    }
}

/// Your ask: where PLUG is looking, what has happened so far, and what comes next.
struct RequestDetails: View {
    let request: ServiceRequest

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s8) {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                SearchAreaMap(location: request.constraints.location, radius: request.constraints.maxDistanceM)
                caption("Searching within \(distance(request.constraints.maxDistanceM)) of where you asked. The map shows the area, not your exact spot.")
            }
            detailSection("So far") { DetailTimeline(steps: steps) }
            detailSection("What happens next") {
                Text(next).plugText(.body).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var steps: [DetailTimeline.Step] {
        let progress = request.progress
        let open = request.status.canCancel
        var steps = [DetailTimeline.Step(title: "Asked", value: moment(request.createdAt))]
        steps.append(.init(title: "People nearby",
                           value: progress.contacted == 0 ? "Nobody notified yet"
                               : "\(progress.contacted) notified, \(progress.replied) replied",
                           done: progress.contacted > 0))
        if progress.offersReady > 0 {
            steps.append(.init(title: "Offers", value: "\(progress.offersReady) \(progress.offersReady == 1 ? "offer" : "offers") ready"))
        }
        steps.append(.init(title: open ? "Offers stop" : "Closed", value: open ? moment(request.expiresAt) : status,
                           done: !open))
        return steps
    }

    private var status: String {
        switch request.status {
        case .expired: return "Ended at \(moment(request.expiresAt))"
        case .canceled: return request.reservation == nil ? "You stopped asking" : "Canceled"
        case .blocked: return "Not sent"
        case .confirmed: return "Confirmed by the provider"
        case .completed: return "Completed"
        default: return "Closed"
        }
    }

    private var next: String {
        switch request.nextAction {
        case .answerClarification: return "Answer the question on your ask so PLUG knows who to ask."
        case .waitForOffers: return "People nearby who offer this see your ask and can send an offer. Offers show up on your ask."
        case .chooseOffer: return "Compare the offers by price, time and distance. Nothing is booked until a provider confirms."
        case .awaitSupplierConfirmation: return "The provider has been asked to confirm. Nothing is booked until they do."
        case .showResult: return "This request is finished."
        case .showNoResult: return request.noResultReason?.explanation ?? "No current offers are available."
        case .none: return "This request is closed. Nobody else will be contacted."
        }
    }
}

/// Update source ages each minute and hide expired evidence even when offline.
struct PlaceAnswerClock<Content: View>: View {
    let deadline: Date?
    @ViewBuilder let content: (Date) -> Content
    @Environment(\.scenePhase) private var phase
    @State private var lastTick = Date.distantPast

    var body: some View {
        content(max(lastTick, Date.now))
            .task(id: phase == .active ? deadline : nil) {
                guard phase == .active, let deadline else { return }
                while !Task.isCancelled {
                    lastTick = Date.now
                    guard lastTick < deadline else { return }
                    do { try await Task.sleep(for: .seconds(min(60, deadline.timeIntervalSince(lastTick)))) }
                    catch { return }
                }
            }
    }
}

/// A place question: who was asked, what came back and how long it holds.
struct PlaceDetails: View {
    let place: PlaceQuestion

    var body: some View {
        PlaceAnswerClock(deadline: place.answer?.expiresAt ?? place.webAnswer?.expiresAt) { now in
            details(now: now)
        }
    }

    private func details(now: Date) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s8) {
            DetailsArt(art: PlaceKind.resolve(place.placeName ?? place.text).rawValue, title: place.placeName ?? "Your question",
                       line: "Answered by people nearby.")
            detailSection("So far") { DetailTimeline(steps: steps(at: now)) }
            if let web = place.webAnswer, web.canDisplay(at: now) {
                detailSection("From the web") {
                    HStack { TruthBadge(label: .notVerified); Spacer(minLength: 0) }
                    caption("\(web.sourceName), read \(web.retrievedAt.formatted(.relative(presentation: .named))). No person checked this.")
                }
            }
            detailSection("What happens next") {
                Text(next(at: now)).plugText(.body).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func steps(at now: Date) -> [DetailTimeline.Step] {
        let progress = place.progress
        var steps = [DetailTimeline.Step(title: "Asked", value: moment(place.createdAt)),
                     .init(title: "People nearby",
                           value: progress.notified == 0 ? "Nobody notified"
                               : "\(progress.notified) notified, \(progress.opened) opened, \(progress.answered) answered",
                           done: progress.notified > 0)]
        switch place.status {
        case .asking:
            steps.append(.init(title: "Question open until", value: moment(place.expiresAt), done: false))
        case .answered:
            if let answer = place.currentAnswer(at: now) {
                steps.append(.init(title: "Answer", value: answer.value))
                steps.append(.init(title: "Current until", value: moment(answer.expiresAt), done: false))
            } else {
                steps.append(.init(title: "Answer", value: "Unknown. The last answer expired."))
            }
        case .unknown:
            steps.append(.init(title: "Answer", value: "Unknown. There is no current answer."))
        }
        return steps
    }

    private func next(at now: Date) -> String {
        switch place.status {
        case .asking: return "People nearby can see your question and answer it. Answers show up on your ask."
        case .answered:
            return place.currentAnswer(at: now) == nil ? "Ask again for a fresh check."
                : "This answer is current until the time above."
        case .unknown: return "You can ask again later."
        }
    }
}

/// An offer: how far, when, and how choosing works today.
struct OfferDetails: View {
    let offer: ServiceOffer

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s8) {
            if let place = offer.place {
                DetailsArt(art: PlaceKind.resolve(place.name).rawValue, title: "\(distance(offer.distanceM)) away",
                           line: "\(place.name), \(place.address)")
            } else {
                DetailsArt(art: "briefcase.fill", title: "\(distance(offer.distanceM)) away",
                           line: "This provider works through PLUG and has no public address.")
            }
            detailSection("Timing") {
                DetailTimeline(steps: [
                    .init(title: "Information recorded", value: moment(offer.observedAt)),
                    .init(title: "Earliest", value: moment(offer.availableAt), done: offer.availableAt <= Date()),
                    .init(title: "Offer ends", value: moment(offer.expiresAt), done: offer.expiresAt <= Date())
                ])
            }
            detailSection("How choosing works") {
                Text(offer.source == .seed
                     ? "This is an example offer for preview. Nothing is booked."
                     : "Choosing an offer asks the provider to confirm it. Nothing is booked until they do. If they can't, your other offers stay open.")
                    .plugText(.body).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
