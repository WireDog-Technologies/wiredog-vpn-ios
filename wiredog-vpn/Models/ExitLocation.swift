import Foundation

/// A place someone can ask for under "Server locations" on the exit surveys. The backend accepts
/// only these codes (wiredog-backend EXIT_LOCATION_CODES); keep the two in step.
struct ExitLocation: Identifiable, Equatable {
    let code: String
    let name: String

    var id: String { code }

    static let outsideUS = ExitLocation(code: "FOREIGN", name: "Outside the US (worldwide)")

    /// "Outside the US" first, then the states and DC alphabetically.
    static let all: [ExitLocation] = [outsideUS] + [
        ("AL", "Alabama"), ("AK", "Alaska"), ("AZ", "Arizona"), ("AR", "Arkansas"), ("CA", "California"),
        ("CO", "Colorado"), ("CT", "Connecticut"), ("DE", "Delaware"), ("DC", "District of Columbia"),
        ("FL", "Florida"), ("GA", "Georgia"), ("HI", "Hawaii"), ("ID", "Idaho"), ("IL", "Illinois"),
        ("IN", "Indiana"), ("IA", "Iowa"), ("KS", "Kansas"), ("KY", "Kentucky"), ("LA", "Louisiana"),
        ("ME", "Maine"), ("MD", "Maryland"), ("MA", "Massachusetts"), ("MI", "Michigan"),
        ("MN", "Minnesota"), ("MS", "Mississippi"), ("MO", "Missouri"), ("MT", "Montana"),
        ("NE", "Nebraska"), ("NV", "Nevada"), ("NH", "New Hampshire"), ("NJ", "New Jersey"),
        ("NM", "New Mexico"), ("NY", "New York"), ("NC", "North Carolina"), ("ND", "North Dakota"),
        ("OH", "Ohio"), ("OK", "Oklahoma"), ("OR", "Oregon"), ("PA", "Pennsylvania"),
        ("RI", "Rhode Island"), ("SC", "South Carolina"), ("SD", "South Dakota"), ("TN", "Tennessee"),
        ("TX", "Texas"), ("UT", "Utah"), ("VT", "Vermont"), ("VA", "Virginia"), ("WA", "Washington"),
        ("WV", "West Virginia"), ("WI", "Wisconsin"), ("WY", "Wyoming"),
    ].map { ExitLocation(code: $0.0, name: $0.1) }
}

/// What someone has filled in on an exit survey, and what of it belongs to the chosen reason.
struct ExitAnswer: Equatable {
    var reason: String?
    var text = ""
    var locations: Set<String> = []

    var takesText: Bool { reason == ExitReason.otherKey || reason == ExitReason.missingFeatureKey }
    var takesLocations: Bool { reason == ExitReason.serverLocationsKey }

    /// The chosen reason has the detail it requires. False with no reason chosen.
    var isComplete: Bool {
        guard reason != nil else { return false }
        if takesText { return !FeedbackText.sanitize(text).isEmpty }
        if takesLocations { return !locations.isEmpty }
        return true
    }

    var textToSend: String? {
        guard takesText else { return nil }
        let cleaned = FeedbackText.sanitize(text)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// In list order, known codes only.
    var locationsToSend: [String]? {
        guard takesLocations else { return nil }
        let codes = ExitLocation.all.map(\.code).filter(locations.contains)
        return codes.isEmpty ? nil : codes
    }
}
