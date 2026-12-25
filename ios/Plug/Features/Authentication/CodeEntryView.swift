import SwiftUI

/// Entering the code from the message, and the two ways that goes wrong. A wrong code and
/// an expired one look different here because the person can do different things about
/// them: try again, or ask for a new code.
struct CodeEntryView: View {
    let challengeID: String
    let expiresAt: Date?
    let attemptsRemaining: Int?
    let problem: AuthenticationState.CodeRejection?
    let environment: AppEnvironment
    let onSubmit: (String) -> Void
    let onStartOver: () -> Void
    let onResend: () -> Void

    @State private var code = ""
    @State private var canResend = false

    var body: some View {
        VStack(alignment: .leading, spacing: PlugSpacing.medium) {
            Text("Enter the code we sent you")
                .plugText(.title)
                .fixedSize(horizontal: false, vertical: true)
            if let expiresAt {
                Text("Expires at \(expiresAt.formatted(date: .omitted, time: .shortened)).")
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: false, vertical: true)
            }
            PlugTextField(title: "Six-digit code", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: code) { _, value in code = String(value.filter { "0123456789".contains($0) }.prefix(6)) }

            if let problem {
                StateMessage(title: title(for: problem), detail: detail(for: problem),
                             systemImage: "exclamationmark.triangle")
            } else if let attemptsRemaining {
                Text("\(attemptsRemaining) \(attemptsRemaining == 1 ? "attempt" : "attempts") left.")
                    .plugText(.bodySmall)
                    .monospacedDigit()
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if code.count != 6 && problem != .expired {
                Text("Enter all six digits to continue.")
                    .plugText(.bodySmall)
                    .foregroundStyle(PlugTokens.Color.ink600)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if problem == .expired {
                PlugPrimaryButton(title: "Request a new code", action: onResend)
            } else {
                PlugPrimaryButton(title: "Continue") { onSubmit(code) }
                    .disabled(code.count != 6)
            }

            if problem != .expired {
                VStack(alignment: .leading, spacing: PlugTokens.Space.s2) {
                    Button("Resend code", action: onResend)
                        .disabled(!canResend)
                        .buttonStyle(PlugButtonStyle(kind: .outline))
                    if !canResend {
                        Text("You can request a new code after 30 seconds.")
                            .plugText(.bodySmall)
                            .foregroundStyle(PlugTokens.Color.ink600)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Button("Change phone number", action: onStartOver)
                .buttonStyle(PlugButtonStyle(kind: .tertiary, fullWidth: false))

        }
        .accessibilityElement(children: .contain)
        .task {
            do {
                try await Task.sleep(for: .seconds(30))
                canResend = true
            } catch { /* Leaving this screen cancels the cooldown. */ }
        }
    }

    private func title(for problem: AuthenticationState.CodeRejection) -> String {
        switch problem {
        case .invalid: return "That code is not correct"
        case .expired: return "That code has expired"
        }
    }

    private func detail(for problem: AuthenticationState.CodeRejection) -> String {
        switch problem {
        case .invalid: return "Check the message and enter the six digits again."
        case .expired: return "Codes expire after a few minutes. Request a new one to continue."
        }
    }
}
