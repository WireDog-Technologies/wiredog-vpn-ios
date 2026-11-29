import SwiftUI

// Layout adjustments for folding iPhones, applied from screens shared with other iPhones.
// Each one returns its content untouched when the device doesn't fold.

extension DuoLayout {
    /// The unfolded inner display held sideways. The height floor excludes the outer display.
    static func isWide(_ size: CGSize) -> Bool {
        size.width > size.height && size.height > 500
    }
}

private struct DuoShortScreenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set inside `duoColumn()` on the outer display and the sideways inner display, so a tall
    /// screen can tighten its spacing. Always false on iPhones that don't fold.
    var duoShortScreen: Bool {
        get { self[DuoShortScreenKey.self] }
        set { self[DuoShortScreenKey.self] = newValue }
    }
}

/// Keeps a single-column screen at a readable width on the wide inner display. The screen stays
/// fixed, as on other iPhones, and only scrolls if the display is too short for it. Pass
/// `scrolls: false` for a screen that already has its own scroll view.
private struct DuoColumnModifier: ViewModifier {
    let scrolls: Bool
    @ObservedObject private var duo = DuoDevice.shared

    func body(content: Content) -> some View {
        if duo.isFoldable {
            GeometryReader { proxy in
                let column = content
                    .environment(\.duoShortScreen, proxy.size.height < 800)
                    .frame(maxWidth: DuoLayout.isWide(proxy.size) ? 520 : .infinity)
                if scrolls {
                    ScrollView {
                        column.frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    }
                    .duoScrollsOnlyIfNeeded()
                } else {
                    column.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color.vpnBackground.ignoresSafeArea())
        } else {
            content
        }
    }
}

/// Insets a full-width settings section so it lines up with the buttons below it. Clipping also
/// stops the section's background from running under the status column on the side.
private struct DuoCardModifier: ViewModifier {
    @ObservedObject private var duo = DuoDevice.shared

    func body(content: Content) -> some View {
        if duo.isFoldable {
            content
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
        } else {
            content
        }
    }
}

extension View {
    func duoColumn(scrolls: Bool = true) -> some View { modifier(DuoColumnModifier(scrolls: scrolls)) }

    /// Locks a scroll view whose content fits, so it can't be dragged or bounced.
    @ViewBuilder
    func duoScrollsOnlyIfNeeded() -> some View {
        // Folding iPhones are all on a newer iOS than this.
        if #available(iOS 16.4, *) {
            scrollBounceBehavior(.basedOnSize)
        } else {
            self
        }
    }
    func duoCard() -> some View { modifier(DuoCardModifier()) }
}
