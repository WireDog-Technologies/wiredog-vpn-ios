import SwiftUI

struct ChangeLogEntry: Identifiable {
    let id = UUID()
    let version: String
    let date: String
    let changes: [String]
}

private let changeLog: [ChangeLogEntry] = [
    ChangeLogEntry(
        version: "1.8.2",
        date: "November 2026",
        changes: [
            "Added iPhone Duo support.",
            "WireDog's own servers provide location and IP address lookups instead of previously using a third party.",
            "Small UI tweaks.",
            "Added the ability to delete your app and service logs from the Logs screen.",
            "The VPN private key is no longer saved in the device's VPN profile.",
            "Small bug fixes.",
        ]
    ),
    ChangeLogEntry(
        version: "1.8.1",
        date: "October 2026",
        changes: [
            "New accounts can start a 14-day free trial from the plans screen. Anonymous accounts aren't eligible.",
            "In-app notifications added",
            "Initiating account deletion now explains cancellation of your subscription",
            "Sign in with SSO now goes straight to your organization's sign-in when your email is already entered.",
            "Fixed a bug where connecting could use up an extra device slot.",
        ]
    ),
    ChangeLogEntry(
        version: "1.8.0",
        date: "October 2026",
        changes: [
            "WireDog is now available on Apple TV.",
            "WireDog Business support: SSO sign-in, two-factor authentication, and organization Dedicated IPs.",
            "Manage Account now opens your account dashboard already signed in.",
            "Fixed server latency appearing higher than it really is while connected.",
        ]
    ),
    ChangeLogEntry(
        version: "1.7.0",
        date: "August 2026",
        changes: [
            "You can now toggle your VPN connections directly from the iOS settings page.",
            "Connecting now automatically disconnects other active VPNs on your device.",
            "New in-app announcements have been added to update the user on server maintenance, information, or incidents.",
            "Servers page now displays your current connection status.",
        ]
    ),
    ChangeLogEntry(
        version: "1.6.0",
        date: "August 2026",
        changes: [
            "Live connection-status map markers — server markers now turn green when connected, gold while connecting, and red when idle.",
            "You can now cancel a connection attempt — tap Connect again while connecting or reconnecting to stop it.",
            "Switching servers while connected now reconnects to the new server automatically, instead of requiring a manual disconnect first.",
            "Fixed the connection timer resetting to 0 after reopening the app while still connected.",
            "Fixed the connected server and location sometimes displaying incorrectly after reopening the app.",
            "Fixed an occasional \"Unable to verify subscription status\" error when connecting.",
            "Fixed the public IP occasionally not updating right after connecting or disconnecting.",
        ]
    ),
    ChangeLogEntry(
        version: "1.5.0",
        date: "July 2026",
        changes: [
            "Togglable DNS filters — Block Ads and Block Malware can now be switched on or off independently in Settings.",
            "Clearer VPN conflict errors — Connecting while another VPN configuration is active now shows a specific message telling you to select WireDog VPN in Settings, instead of a generic system error.",
        ]
    ),
    ChangeLogEntry(
        version: "1.4.0",
        date: "June 2026",
        changes: [
            "Real latency measurement — Live TCP probes with triple sampling replace server-reported latency values, improving recommendation accuracy.",
            "Protocol upgraded from WireGuard to AmneziaWG — Operates on port 443 with packet obfuscation for improved compatibility on restricted and censored networks.",
        ]
    ),
    ChangeLogEntry(
        version: "1.3.0",
        date: "May 2026",
        changes: [
            "Initial release",
            "WireGuard protocol support only",
            "Kill Switch protection",
            "Auto-Connect on startup",
            "Interactive world map for server selection",
            "Server stats — load, speed, and latency per server",
            "Server Selector sheet with Favorites, Recommended, and All Servers sections",
            "Active connection stats sheet",
            "DNS leak protection",
            "IPv6 leak protection",
        ]
    )
]

struct ChangeLogView: View {
    @Environment(\.presentationMode) var presentationMode

    var body: some View {
        ZStack {
            Color.vpnBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Button(action: { presentationMode.wrappedValue.dismiss() }) {
                        HStack(spacing: 8) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                            Text("Back")
                        }
                        .foregroundColor(.vpnPrimary)
                    }
                    Spacer()
                }
                .padding(16)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Change Log")
                        .font(.system(size: 32, weight: .bold))
                        .foregroundColor(.vpnTextPrimary)

                    Text("Release history and updates")
                        .font(.system(size: 14))
                        .foregroundColor(.vpnTextSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)

                ScrollView {
                    VStack(spacing: 16) {
                        ForEach(changeLog) { entry in
                            VStack(alignment: .leading, spacing: 0) {
                                HStack {
                                    Text("v\(entry.version)")
                                        .font(.system(size: 16, weight: .bold))
                                        .foregroundColor(.vpnTextPrimary)
                                    Spacer()
                                    Text(entry.date)
                                        .font(.system(size: 13))
                                        .foregroundColor(.vpnTextSecondary)
                                }
                                .padding(16)
                                .background(Color.vpnSecondaryBackground)

                                VStack(alignment: .leading, spacing: 12) {
                                    ForEach(entry.changes, id: \.self) { change in
                                        HStack(alignment: .top, spacing: 10) {
                                            Circle()
                                                .fill(Color.vpnPrimary)
                                                .frame(width: 6, height: 6)
                                                .padding(.top, 5)
                                            Text(change)
                                                .font(.system(size: 14))
                                                .foregroundColor(.vpnTextPrimary)
                                        }
                                    }
                                }
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.vpnCardBackground)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }
        }
    }
}

#Preview {
    ChangeLogView()
}
