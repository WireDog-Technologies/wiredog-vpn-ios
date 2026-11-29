#if os(iOS)
import SwiftUI

/// Pick-one list of reasons. "Other" and "Missing a feature" open a text box; "Server locations"
/// opens a list of places. Used by the paywall exit sheet and the account-deletion flow. Typed
/// text is filtered as it is entered (see FeedbackText) and again by the server.
struct ExitReasonPicker: View {
    let reasons: [ExitReason]
    @Binding var answer: ExitAnswer
    /// Adds "Please don't include personal information." under the counter.
    var showsPrivacyHint = true
    @State private var showLocations = false

    var body: some View {
        VStack(spacing: 10) {
            ForEach(reasons) { reason in
                reasonRow(reason)

                // Directly under the choice it belongs to.
                if answer.reason == reason.key {
                    if answer.takesText {
                        textEntry
                    } else if answer.takesLocations {
                        locationsButton
                    }
                }
            }
        }
        .sheet(isPresented: $showLocations) {
            ExitLocationList(selected: $answer.locations)
        }
    }

    private func reasonRow(_ reason: ExitReason) -> some View {
        let isSelected = answer.reason == reason.key
        return Button {
            select(isSelected ? nil : reason.key)
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .stroke(isSelected ? Color.vpnRedMedium : Color.vpnBorderColor, lineWidth: 1.5)
                        .frame(width: 22, height: 22)
                    if isSelected {
                        Circle()
                            .fill(Color.vpnRedMedium)
                            .frame(width: 12, height: 12)
                    }
                }
                Text(reason.label)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.vpnTextPrimary)
                    .multilineTextAlignment(.leading)
                Spacer()
            }
            .padding(14)
            .background(Color.vpnCardBackground)
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Color.vpnRedMedium : Color.clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
    }

    private func select(_ key: String?) {
        // Text written for one reason is never sent as another's.
        if key != nil && key != answer.reason {
            answer.text = ""
        }
        answer.reason = key
        if answer.takesLocations && answer.locations.isEmpty {
            showLocations = true
        }
    }

    private var textEntry: some View {
        VStack(alignment: .leading, spacing: 6) {
            textField
                .textFieldStyle(VPNTextFieldStyle())
                .onChange(of: answer.text) { newValue in
                    let filtered = FeedbackText.filterWhileTyping(newValue)
                    if filtered != newValue { answer.text = filtered }
                }

            Text("\(answer.text.unicodeScalars.count)/\(FeedbackText.maxLength)" + (showsPrivacyHint ? " · Please don't include personal information." : ""))
                .font(.system(size: 11))
                .foregroundColor(.vpnTextSecondary)
        }
    }

    @ViewBuilder
    private var textField: some View {
        let prompt = Text(answer.reason == ExitReason.missingFeatureKey ? "What are you looking for?" : "Tell us more")
            .foregroundColor(.vpnTextTertiary)
        // Wraps over a few lines where the system allows it.
        if #available(iOS 16.0, *) {
            TextField("", text: $answer.text, prompt: prompt, axis: .vertical)
                .lineLimit(3...6)
        } else {
            TextField("", text: $answer.text, prompt: prompt)
        }
    }

    private var locationsButton: some View {
        Button { showLocations = true } label: {
            HStack {
                Text(locationsSummary)
                    .font(.system(size: 14))
                    .foregroundColor(.vpnTextPrimary)
                    .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.vpnTextSecondary)
            }
            .padding(14)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.vpnBorderColor, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var locationsSummary: String {
        let names = ExitLocation.all.filter { answer.locations.contains($0.code) }.map(\.name)
        if names.isEmpty { return "Choose locations" }
        if names.count <= 3 { return names.joined(separator: ", ") }
        return "\(names.count) locations selected"
    }
}

/// The page where someone picks any number of places.
struct ExitLocationList: View {
    @Binding var selected: Set<String>
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.vpnBackground.ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Where would you like servers?")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(.vpnTextPrimary)
                        Text("Select all that apply")
                            .font(.system(size: 13))
                            .foregroundColor(.vpnTextSecondary)
                    }
                    Spacer()
                    Button("Done") { dismiss() }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.vpnPrimary)
                }
                .padding(20)

                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(ExitLocation.all) { location in
                            row(location)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
        }
    }

    private func row(_ location: ExitLocation) -> some View {
        let isSelected = selected.contains(location.code)
        return Button {
            if isSelected {
                selected.remove(location.code)
            } else {
                selected.insert(location.code)
            }
        } label: {
            HStack {
                Text(location.name)
                    .font(.system(size: 15, weight: location == .outsideUS ? .semibold : .regular))
                    .foregroundColor(.vpnTextPrimary)
                Spacer()
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 20))
                    .foregroundColor(isSelected ? .vpnRedMedium : .vpnTextTertiary)
            }
            .padding(14)
            .background(Color.vpnCardBackground)
            .cornerRadius(10)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif
