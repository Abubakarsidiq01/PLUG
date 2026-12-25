import SwiftUI

struct HealthView: View {
    let client: APIClient
    @State private var check: HealthCheck?
    @State private var errorMessage: String?
    @State private var isLoading = false
    @State private var retryTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PlugTokens.Space.s6) {
                Text("API Status").plugText(.display).accessibilityAddTraits(.isHeader)

                VStack(alignment: .leading, spacing: PlugTokens.Space.s3) {
                    if isLoading {
                        ProgressView("Connecting…").tint(PlugTokens.Color.brandGreen)
                    } else if let check {
                        Label("Connected", systemImage: "checkmark.circle.fill")
                            .plugText(.title3)
                            .foregroundStyle(PlugTokens.Color.brandGreen)
                        PlugDivider()
                        LabeledContent("Version", value: check.response.version)
                            .plugText(.body)
                        if let commit = check.response.commit {
                            LabeledContent("Commit", value: commit)
                                .plugText(.body)
                        }
                    } else if let errorMessage {
                        Label("Not connected", systemImage: "exclamationmark.triangle")
                            .plugText(.title3)
                            .foregroundStyle(PlugTokens.Color.alert600)
                        Text(errorMessage)
                            .plugText(.bodySmall)
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .plugCard(errorMessage != nil && check == nil ? PlugTokens.Color.alert50 : PlugTokens.Color.card)
                .overlay {
                    if errorMessage != nil && check == nil {
                        RoundedRectangle(cornerRadius: PlugShape.tile, style: .continuous)
                            .strokeBorder(PlugTokens.Color.alertBorder, lineWidth: PlugShape.rule)
                    }
                }

                Button("Retry", action: load)
                    .buttonStyle(PlugButtonStyle(kind: .primary))
                    .disabled(isLoading)
            }
            .foregroundStyle(PlugTokens.Color.ink900)
            .padding(PlugTokens.Space.s6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(PlugTokens.Color.paper)
        .navigationTitle("API Status")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadHealth() }
        .onDisappear { retryTask?.cancel() }
    }

    private func load() {
        retryTask?.cancel()
        retryTask = Task { await loadHealth() }
    }

    @MainActor
    private func loadHealth() async {
        guard !isLoading else { return }
        isLoading = true
        check = nil
        errorMessage = nil
        defer { isLoading = false }
        do { check = try await client.health() }
        catch is CancellationError { return }
        catch let error as URLError where error.code == .cancelled { return }
        catch {
            errorMessage = HealthFailure.message(for: error)
        }
    }
}

enum HealthFailure {
    static func message(for error: Error) -> String {
        guard let urlError = error as? URLError else {
            return "The server returned an invalid response. Please try again."
        }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost:
            return "Check your internet connection, then try again."
        case .timedOut:
            return "The connection timed out. Please try again."
        case .badURL:
            return "The API address is not configured correctly."
        case .badServerResponse, .cannotParseResponse, .dataLengthExceedsMaximum:
            return "The server returned an invalid response. Please try again."
        default:
            return "The server could not be reached. Please try again."
        }
    }
}
