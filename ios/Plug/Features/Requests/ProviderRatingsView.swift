import SwiftUI

#if DEBUG
struct ProviderRatingsView: View {
    let service: RequestService
    @State private var profile: ReputationV2?
    @State private var reviews: [ProviderReview] = []
    @State private var selected: ProviderReview?
    @State private var loading = false
    @State private var failed = false
    @State private var sent = false
    @State private var hasMore = false
    @State private var pageFailed = false

    var body: some View {
        ScrollView {
            // Eager on purpose: two cards and the reviews loaded so far. As a LazyVStack, scrolling
            // to the end of the page left the app never idle and UI tests timed out waiting for it.
            VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                if sent {
                    PlugNotice(title: "Dispute received", message: "This rating won’t count while we review it.")
                }
                if failed {
                    PlugNotice(message: "We couldn’t refresh your ratings.", tone: .alert,
                               actionTitle: "Try again", actionDisabled: loading) { Task { await refresh() } }
                } else if let profile {
                    VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                        if profile.verified {
                            Label("Verified provider", systemImage: "checkmark.seal.fill")
                                .plugText(.title3).foregroundStyle(PlugTokens.Color.brandGreen)
                        }
                        scoreRow("Overall", profile.overall, style: .hero)
                        ForEach(profile.skills.keys.sorted(), id: \.self) { key in
                            if let skill = profile.skills[key] {
                                PlugDivider()
                                scoreRow(key.replacingOccurrences(of: "_", with: " ").capitalized, skill)
                            }
                        }
                        Text("Your preview uses approved ratings. Ratings show after you complete a few jobs.")
                            .plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .plugCard()

                    VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                        Text("Reviews").plugText(.title2).accessibilityAddTraits(.isHeader)
                        PlugDivider()
                        if reviews.isEmpty {
                            Text("No reviews yet.").plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                                .padding(.vertical, PlugTokens.Space.s2)
                        }
                        ForEach(reviews) { item in
                            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                                Text(item.submittedAt, style: .date)
                                    .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                if item.status == .published {
                                    Text("\(item.score) / 100")
                                        .plugText(.title3).monospacedDigit()
                                    if let review = item.review {
                                        Text(verbatim: review).plugText(.body)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    if item.canDispute {
                                        Button("Dispute rating") { selected = item }
                                            .disabled(loading)
                                            .buttonStyle(PlugButtonStyle(kind: .outline))
                                    } else {
                                        Text("Review complete")
                                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                        Text("Rating upheld")
                                            .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                    }
                                } else {
                                    Text(item.status == .held ? "Under review" : "Overturned")
                                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                    Text("Not counted")
                                        .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                                }
                            }
                            .padding(.vertical, PlugTokens.Space.s4)
                            PlugDivider()
                        }
                    }
                    if hasMore {
                        Button(pageFailed ? "Retry older reviews" : "Load older reviews") {
                            Task { await loadMore() }
                        }
                        .buttonStyle(PlugButtonStyle(kind: .outline))
                        .disabled(loading)
                        .accessibilityIdentifier("older-reviews")
                    }
                } else { PlugLoadingRows(label: "Loading ratings…") }
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading).frame(maxWidth: .infinity)
            .padding(PlugTokens.Space.s6)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("Ratings and reviews")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .task { await refresh() }
        .refreshable { await refresh() }
        .sheet(item: $selected) { item in
            DisputeForm(service: service, item: item) {
                selected = nil
                sent = true
                profile = nil
                reviews = []
                Task { await refresh() }
            }
        }
    }

    private func scoreRow(_ label: String, _ score: ReputationV2.Score, style: PlugTextStyle = .title2) -> some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
            Text(label).plugText(.title3)
            Text(score.value.map { "\($0) / 100" } ?? (score.state == .new ? "New" : "Too new"))
                .plugText(style).monospacedDigit()
            Text("\(score.completedJobs) completed \(score.completedJobs == 1 ? "job" : "jobs")")
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
        }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        failed = false
        defer { loading = false }
        do {
            async let snapshot = service.reputation()
            async let page = service.providerReviews()
            let (summary, items) = try await (snapshot, page)
            try Task.checkCancellation()
            profile = summary
            reviews = Array(items.prefix(RequestService.reviewPageSize))
            hasMore = items.count > RequestService.reviewPageSize
            pageFailed = false
        } catch { if !Task.isCancelled { failed = true } }
    }

    private func loadMore() async {
        guard !loading, hasMore, let cursor = reviews.last?.id else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await service.providerReviews(after: cursor)
            try Task.checkCancellation()
            guard reviews.last?.id == cursor else { return }
            let existing = Set(reviews.map(\.id))
            guard !page.contains(where: { existing.contains($0.id) }) else {
                throw APIError.contractViolation(requestID: nil)
            }
            reviews.append(contentsOf: page.prefix(RequestService.reviewPageSize))
            hasMore = page.count > RequestService.reviewPageSize
            pageFailed = false
        } catch { if !Task.isCancelled { pageFailed = true } }
    }
}

private struct DisputeForm: View {
    let service: RequestService
    let item: ProviderReview
    let submitted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var key = UUID().uuidString
    @State private var busy = false
    @State private var failed = false
    private var reason: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
                    Text("What should we check?").plugText(.title2)
                    Text("You can dispute this rating once. A person will review the booking. Leave out contact details.")
                        .plugText(.body).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: false, vertical: true)
                    TextField("Reason for review", text: $text, axis: .vertical)
                        .plugText(.body)
                        .accessibilityIdentifier("dispute-reason")
                        .lineLimit(4...10)
                        .padding(PlugTokens.Space.s4)
                        .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                            .strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule))
                        .disabled(busy)
                        .onChange(of: text) { _, _ in key = UUID().uuidString }
                    Text("\(reason.unicodeScalars.count) / 500")
                        .plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                    if failed {
                        PlugNotice(message: "We couldn’t confirm your dispute. Retry or close and refresh your reviews.", tone: .alert)
                    }
                    Button(busy ? "Sending…" : "Submit dispute") { Task { await send() } }
                        .buttonStyle(PlugButtonStyle(kind: .primary))
                        .disabled(busy || reason.isEmpty || reason.unicodeScalars.count > 500)
                }
                .foregroundStyle(PlugTokens.Color.ink900)
                .padding(PlugTokens.Space.s6)
            }
            .background(PlugTokens.Color.paper)
            .navigationTitle("Dispute rating")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlugTokens.Color.paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { Button("Cancel") { dismiss() }.disabled(busy) }
            .interactiveDismissDisabled(busy)
        }
        .presentationBackground(PlugTokens.Color.paper)
        .presentationCornerRadius(PlugShape.sheet)
    }

    private func send() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await service.dispute(item, reason: reason, key: key)
            submitted()
        } catch { failed = true }
    }
}
#endif
