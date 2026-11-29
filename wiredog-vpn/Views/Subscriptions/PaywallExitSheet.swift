#if os(iOS)
import SwiftUI

/// Shown once per account, right after the paywall is first dismissed without buying: why, with
/// details for some reasons. There is no Skip button, but it can be swiped away. The answer is
/// counted anonymously on the backend and also kept on this
/// device so reminder wording can match it (see ReminderService). Notification permission is not
/// asked here; that happens when the app opens.
struct PaywallExitSheet: View {
    /// Called with the chosen reason key when an answer is sent. Not called if swiped away.
    let onFinish: (String) -> Void

    @State private var answer = ExitAnswer()
    @State private var isSubmitting = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.vpnBackground.ignoresSafeArea()

            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Not ready yet?")
                                .font(.system(size: 26, weight: .bold))
                                .foregroundColor(.vpnTextPrimary)

                            Text("Tell us what's holding you back. It helps us make WireDog better. Your answer isn't linked to your account.")
                                .font(.system(size: 14))
                                .foregroundColor(.vpnTextSecondary)
                        }
                        .padding(.top, 28)

                        ExitReasonPicker(
                            reasons: ExitReason.paywall,
                            answer: $answer,
                            showsPrivacyHint: false
                        )
                    }
                    .padding(.horizontal, 20)
                }

                VStack(spacing: 8) {
                    if let hint = missingDetailHint {
                        Text(hint)
                            .font(.system(size: 12))
                            .foregroundColor(.vpnTextSecondary)
                    }

                    GradientActionButton(
                        title: "Send",
                        isLoading: isSubmitting,
                        isDisabled: !answer.isComplete || isSubmitting
                    ) {
                        submit()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
        }
    }

    private var missingDetailHint: String? {
        guard answer.reason != nil, !answer.isComplete else { return nil }
        return answer.takesLocations ? "Choose at least one location to send." : "Add a few words to send."
    }

    private func submit() {
        guard let reason = answer.reason, answer.isComplete, !isSubmitting else { return }
        isSubmitting = true
        Task {
            await ExitFeedbackService.shared.submit(kind: .paywall, answer: answer)
            onFinish(reason)
            dismiss()
        }
    }
}
#endif
