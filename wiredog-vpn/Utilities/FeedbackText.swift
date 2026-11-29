import Foundation

/// Plain-text rules for what is typed on the exit surveys. The server applies the same
/// rules again (wiredog-backend `lib/feedbackText.ts`) and is the authority; this only keeps the
/// text box honest and short. Keep the two in step.
///
/// Allowed: letters and numbers in any script, spaces, and . , ! ? ' " - ( ) / : ; & % $ @ # +
/// Everything else (angle brackets, backticks, braces, control and zero-width characters) is dropped.
enum FeedbackText {
    static let maxLength = 250

    private static let allowedPunctuation = CharacterSet(charactersIn: ".,!?'\"-()/:;&%$@#+")

    /// iOS types curly quotes by default; straighten them so they are not dropped.
    private static func straightened(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar {
        case "\u{2018}", "\u{2019}": return "'"
        case "\u{201C}", "\u{201D}": return "\""
        default: return scalar
        }
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.letters.contains(scalar)
            || CharacterSet.decimalDigits.contains(scalar)
            || allowedPunctuation.contains(scalar)
    }

    /// Applied on every keystroke: drops what the server would drop, turns line breaks into spaces,
    /// and caps the length. Spaces stay as typed, because trimming here would make it impossible to
    /// type the space between two words.
    static func filterWhileTyping(_ input: String) -> String {
        var result = ""
        for typed in input.precomposedStringWithCompatibilityMapping.unicodeScalars {
            let scalar = straightened(typed)
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                result.unicodeScalars.append(" ")
            } else if isAllowed(scalar) {
                result.unicodeScalars.append(scalar)
            }
        }
        return truncated(result)
    }

    /// Cut by code point, which is what the server counts.
    private static func truncated(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(maxLength)))
    }

    /// The form that is sent: single spaces, nothing at either end.
    static func sanitize(_ input: String) -> String {
        let words = filterWhileTyping(input).split(separator: " ", omittingEmptySubsequences: true)
        return truncated(words.joined(separator: " "))
    }
}
