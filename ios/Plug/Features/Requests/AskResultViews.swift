import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

/// Ready-made asks for each category tile, from skills in contracts/skills.yaml. The first is
/// the one shown in the sheet's box when it opens.
enum Example {
    static let hairBeauty = ["Someone to do knotless braids, $120 max", "Barber under $35 in the next hour",
                             "Nails done this afternoon", "Brows shaped today"]
    static let homeHelp = ["Fix a leaking sink today", "Mount a TV this weekend",
                           "Build a bed frame tomorrow", "House cleaning on Saturday morning"]
    static let tech = ["I need help repairing my laptop", "Fix a cracked phone screen today",
                       "Phone battery replacement this week"]
}

/// The server's score wording, or nil when it sent a scored state without a value: no number
/// is ever filled in on the phone.
func scoreText(_ score: ProviderScore) -> String? {
    switch score.state {
    case .new: return score.completedJobs == 0 ? "New provider"
        : "New provider, \(score.completedJobs) \(score.completedJobs == 1 ? "job" : "jobs")"
    case .scored:
        guard let value = score.value else { return nil }
        return "Score \(value) from \(score.completedJobs) jobs"
    }
}

func caption(_ text: String) -> some View {
    Text(text).plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
        .fixedSize(horizontal: false, vertical: true)
}

/// Values right-aligned in a key/value column so they scan vertically.
func valueRow(_ label: String, _ value: String, last: Bool = false) -> some View {
    VStack(spacing: 0) {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: PlugTokens.Space.s2)
                Text(value).plugText(.title3).monospacedDigit().foregroundStyle(PlugTokens.Color.ink900)
                    .fixedSize(horizontal: true, vertical: false)
                    .multilineTextAlignment(.trailing)
            }
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(label).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                Text(value).plugText(.title3).monospacedDigit().foregroundStyle(PlugTokens.Color.ink900)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, PlugTokens.Space.s2)
        if !last { PlugDivider() }
    }
    .accessibilityElement(children: .combine)
}

func distance(_ metres: Int) -> String {
    Measurement(value: Double(metres), unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))
}

func money(_ cents: Int, _ currency: String) -> String {
    (Decimal(cents) / 100).formatted(.currency(code: currency).precision(.fractionLength(cents % 100 == 0 ? 0 : 2)))
}

/// Keep the value dominant; move the evidence below it when large text needs room.
struct ResultHeadline: View {
    let value: String
    let label: ServiceOffer.TruthLabel
    var size: CGFloat = PlugTokens.TypeSize.hero
    var color: Color = PlugTokens.Color.ink900
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // At accessibility sizes always stacked, so the value keeps the full width over the badge.
        if typeSize.isAccessibilitySize {
            stacked
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: PlugTokens.Space.s2) {
                    title.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    TruthBadge(label: label, large: true).accessibilityLabel(label.title)
                }
                stacked
            }
        }
    }
    private var stacked: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            title.fixedSize(horizontal: false, vertical: true)
            TruthBadge(label: label, large: true).accessibilityLabel(label.title)
        }
    }
    private var title: some View {
        Text(value).plugDisplay(size, weight: 500).monospacedDigit().foregroundStyle(color)
    }
}

struct PlaceSources: View {
    let answer: PlaceAnswer
    @ScaledMetric(relativeTo: .footnote) private var sourceMark: CGFloat = PlugTokens.Space.s8 + 4

    var body: some View {
        if !answer.sources.isEmpty {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                PlugDivider()
                Text("Who answered").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
                PlugFlowLayout(spacing: PlugTokens.Space.s4) {
                    ForEach(Array(answer.sources.enumerated()), id: \.offset) { _, source in
                        // Each source is a person, so their initials sit in a circle.
                        HStack(spacing: PlugTokens.Space.s2) {
                            Text(source.initials).plugText(.label).foregroundStyle(PlugTokens.Color.paper)
                                .frame(minWidth: sourceMark, minHeight: sourceMark)
                                .background(PlugTokens.Color.ink900, in: Circle())
                            Text(source.answeredAt.formatted(.relative(presentation: .numeric)))
                                .plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .accessibilityIdentifier("place-answer-sources")
        }
        DisclosureGroup("How replies were counted") {
            Text("Each person counts once. Only their latest unexpired reply counts. If current reports disagree, the answer stays Unknown.")
                .plugText(.bodySmall).frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).padding(.vertical, PlugTokens.Space.s2)
        }
        .frame(minHeight: 44)
        .accessibilityIdentifier("place-counting-details")
    }
}

/// What the web says: a dashed hairline, labelled Not verified, and set smaller and quieter than
/// any human answer above it. Never a human answer.
struct WebAnswerCard: View {
    let answer: WebAnswer
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
        VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
            HStack {
                TruthBadge(label: .notVerified)
                Spacer(minLength: 0)
            }
            Text(answer.headline).plugText(.title2)
                .foregroundStyle(PlugTokens.Color.ink900)
                .fixedSize(horizontal: false, vertical: true)
            Label("From the web", systemImage: "globe").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            Text(answer.summary).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                .fixedSize(horizontal: false, vertical: true)
            PlugDivider()
            Text("Where this came from").plugText(.label).foregroundStyle(PlugTokens.Color.ink600)
            Text("\(answer.sourceName), retrieved \(answer.retrievedAt.formatted(.relative(presentation: .numeric)))")
                .plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink900)
            caption("No person checked this. Conditions may have changed.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(PlugShape.cardPadding)
        .overlay(shape.strokeBorder(PlugTokens.Color.ruleControl, style: StrokeStyle(lineWidth: PlugShape.rule, dash: [4, 3])))
    }
}
