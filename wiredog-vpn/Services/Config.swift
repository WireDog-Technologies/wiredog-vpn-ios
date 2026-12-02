import Foundation

enum Config {
    // API Configuration (from xcconfig WIREDOG_API_BASE_URL → Info.plist WireDogAPIBaseURL)
    // Falls back to placeholder if not configured (indicates missing Config.xcconfig)
    static let apiBaseURL: URL = {
        let urlString = Bundle.main.infoDictionary?["WireDogAPIBaseURL"] as? String ?? "https://api.example.com/api"
        return URL(string: urlString) ?? URL(string: "https://api.example.com/api")!
    }()

    // App Group Identifier (from xcconfig WIREDOG_APP_GROUP_ID → Info.plist WireDogAppGroupID)
    // Falls back to placeholder if not configured (indicates missing Config.xcconfig)
    static let appGroupIdentifier: String = {
        Bundle.main.infoDictionary?["WireDogAppGroupID"] as? String ?? "group.com.example.vpn"
    }()

    // Tunnel Bundle Identifier (from xcconfig WIREDOG_TUNNEL_BUNDLE_ID → Info.plist WireDogTunnelBundleID)
    // Falls back to placeholder if not configured (indicates missing Config.xcconfig)
    static let tunnelBundleIdentifier: String = {
        Bundle.main.infoDictionary?["WireDogTunnelBundleID"] as? String ?? "com.example.vpn.tunnel"
    }()

    // Web URLs (from xcconfig WIREDOG_URL_* → Info.plist WireDogURL*)
    static let dashboardURL: URL = URL(string: Bundle.main.infoDictionary?["WireDogURLDashboard"] as? String ?? "https://www.example.com/dashboard")!

    // Where the one-time handoff code is redeemed (org-required 2FA setup). Same constraint as
    // checkoutURL: must match the environment WIREDOG_API_BASE_URL points at.
    static let dashboardHandoffURL: URL = URL(string: Bundle.main.infoDictionary?["WireDogURLDashboardHandoff"] as? String ?? "https://www.example.com/dashboard")!

    static let privacyPolicyURL: URL = URL(string: Bundle.main.infoDictionary?["WireDogURLPrivacy"] as? String ?? "https://www.example.com/legal/privacy")!

    static let termsOfServiceURL: URL = URL(string: Bundle.main.infoDictionary?["WireDogURLTerms"] as? String ?? "https://www.example.com/legal/terms")!

    static let getStartedURL: URL = URL(string: Bundle.main.infoDictionary?["WireDogURLGetStarted"] as? String ?? "https://www.example.com/get-started")!

    // tvOS only: the QR code on the pairing screen deep-links here with a ?code= query item.
    static let tvPairingURL: URL = URL(string: Bundle.main.infoDictionary?["WireDogURLTvPairing"] as? String ?? "https://www.example.com/tv-pairing")!

    // Must match the environment WIREDOG_API_BASE_URL points at — the checkout page
    // exchanges a handoff code against whichever API/DB minted it, so pointing this at
    // prod while running against the int API (or vice versa) always fails the exchange.
    static let checkoutURL: URL = URL(string: Bundle.main.infoDictionary?["WireDogURLCheckout"] as? String ?? "https://www.example.com/checkout")!

    // The free-trial checkout is the same page as checkoutURL with ?trial=1 (card only, no discount
    // codes). It receives the same one-time handoff code in the URL fragment.
    static var trialCheckoutURL: URL {
        guard var components = URLComponents(url: checkoutURL, resolvingAgainstBaseURL: false) else { return checkoutURL }
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "trial", value: "1")]
        return components.url ?? checkoutURL
    }

    // Apple's own page for cancelling or changing an App Store subscription.
    static let manageAppleSubscriptionsURL: URL = URL(string: "https://apps.apple.com/account/subscriptions")!

    static let appStoreURL: URL = URL(string: Bundle.main.infoDictionary?["WireDogAppStoreURL"] as? String ?? "https://apps.apple.com/app/example/id0")!

    static let pricingURL: URL = URL(string: "https://www.wiredogvpn.com/#pricing")!

    static let supportURL: URL = URL(string: "https://www.wiredogvpn.com/help")!
    static let supportEmail: String = "support@wiredogvpn.com"

    // Timeouts
    static let apiRequestTimeout: TimeInterval = 30
    static let apiResourceTimeout: TimeInterval = 60
    static let vpnConnectionTimeout: TimeInterval = 30

    // Change servers by reconfiguring the running tunnel. false = stop it and start again.
    static let switchInsideTunnel = true

    // Statistics polling interval
    static let statisticsPollingInterval: TimeInterval = 2.0
}
