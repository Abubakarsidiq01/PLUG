import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

#if DEBUG
struct JobRatingForm: View {
    private static let quickTags = ["On time", "Clean work", "Fair price", "Great communication"]
    let service: RequestService
    let requestID: String
    @Binding var active: Bool
    @State private var stars: Int = 0
    @State private var chosenTags: Set<String> = []
    @State private var review = ""
    @State private var receipt: RatingReceipt?
    @State private var loaded = false
    @State private var busy = false
    @State private var failed = false
    @State private var attempt: (body: JobRating, key: String)?

    private var note: String {
        let tagList = Self.quickTags.filter { chosenTags.contains($0) }.joined(separator: ", ")
        let typed = review.trimmingCharacters(in: .whitespacesAndNewlines)
        if tagList.isEmpty { return typed }
        if typed.isEmpty { return tagList }
        return "\(tagList). \(typed)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlugTokens.Space.s4) {
            if let receipt {
                PlugNotice(title: "Rating received", message: message(receipt.status))
            } else if loaded {
                Text("How was the service?").plugText(.title3)
                HStack(spacing: PlugTokens.Space.s2) {
                    ForEach(1...5, id: \.self) { value in
                        Button {
                            stars = value
                        } label: {
                            Image(systemName: value <= stars ? "star.fill" : "star")
                                .font(.title2)
                                .foregroundStyle(value <= stars ? PlugTokens.Color.brandGreen : PlugTokens.Color.ink600)
                                .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(value) \(value == 1 ? "star" : "stars")")
                        .accessibilityAddTraits(value <= stars ? .isSelected : [])
                        .accessibilityIdentifier("rating-star-\(value)")
                        .plugTapFeedback(trigger: stars)
                    }
                    Spacer(minLength: 0)
                    if stars > 0 {
                        Text("\(stars) / 5").plugText(.bodySmall).monospacedDigit()
                            .foregroundStyle(PlugTokens.Color.ink600)
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: PlugTokens.Space.s2) {
                        ForEach(Self.quickTags, id: \.self) { tag in
                            let on = chosenTags.contains(tag)
                            PlugChip(title: tag, selected: on) {
                                if on { chosenTags.remove(tag) } else { chosenTags.insert(tag) }
                            }
                        }
                    }
                }
                TextField("Write a review (optional)", text: $review, axis: .vertical)
                    .plugText(.body)
                    .lineLimit(2...5)
                    .padding(PlugTokens.Space.s4)
                    .background(PlugTokens.Color.card, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous)
                        .strokeBorder(PlugTokens.Color.ruleControl, lineWidth: PlugShape.rule))
                    .accessibilityLabel("Write a review (optional)")
                if note.unicodeScalars.count > 1000 {
                    Text("Shorten your review to 1,000 characters.").plugText(.caption).foregroundStyle(PlugTokens.Color.alert600)
                }
                Text("You can rate this job once. Leave out personal details.").plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                Button(busy ? "Sending…" : "Submit rating") { Task { await send() } }
                    .buttonStyle(PlugButtonStyle(kind: .primary))
                    .disabled(stars == 0 || note.unicodeScalars.count > 1000)
                    .accessibilityIdentifier("submit-rating")
            } else if !failed {
                ProgressView("Checking for a rating…")
            }
            if failed {
                Text("We couldn’t confirm your rating. Check again before submitting.").plugText(.caption)
                Button("Check again") { Task { await load() } }.buttonStyle(PlugButtonStyle(kind: .outline))
            }
        }
        .plugCard()
        .disabled(busy)
        .onAppear { active = receipt == nil }
        .onChange(of: receipt) { _, value in active = value == nil }
        .onDisappear { active = false }
        .task { await load() }
    }

    private func message(_ status: RatingReceipt.Status) -> String {
        switch status {
        case .submitted: return "Thanks for sharing your experience."
        case .held: return "Your rating is under review."
        case .published: return "Your rating has been published."
        case .overturned: return "This rating no longer counts toward the provider’s score."
        }
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        failed = false
        defer { busy = false }
        do {
            receipt = try await service.rating(requestID)
            loaded = true
        } catch {
            loaded = false
            failed = true
        }
    }

    private func send() async {
        guard !busy, receipt == nil, stars > 0 else { return }
        busy = true
        defer { busy = false }
        let body = JobRating(score: stars * 20, review: note.isEmpty ? nil : note)
        let key = attempt?.body == body ? attempt?.key ?? UUID().uuidString : UUID().uuidString
        attempt = (body, key)
        do { receipt = try await service.rate(requestID, body: body, key: key) }
        catch {
            loaded = false
            failed = true
        }
    }
}
#endif
