import SwiftUI
import UIKit

struct ConnectView: View {
    @ObservedObject var vpnManager: VPNManager
    /// Set on the Duo inner display, where the server list sits beside this view: the server
    /// card stops opening the selector sheet and a settings button joins the logo row.
    var onOpenSettings: (() -> Void)? = nil
    @ObservedObject private var authService = AuthService.shared
    @State private var showServerDetails = false
    @State private var showServerSelector = false
    @State private var showAnnouncements = false

    // Unpaid accounts see an upgrade card where the connection timer would be, so the paywall
    // stays reachable after they dismiss it. Same exclusions as the up-front paywall: an
    // organization that stopped covering the account gets its own message on connect, and a
    // personal plan wouldn't fix that.
    private var showUpgradeCard: Bool {
        guard let user = authService.currentUser else { return false }
        return !user.hasEntitlement && user.lostOrganizationAccess == nil
    }

    var statusText: String { vpnManager.statusText }

    var statusColor: Color { vpnManager.statusColor }

    var isTransitioning: Bool { vpnManager.isShowingTransition }

    var locationText: String { vpnManager.displayLocation }

    var protectionLabel: String {
        vpnManager.connectionState == .connected ? "Protected" : "Unprotected"
    }

    var body: some View {
        ZStack {
            Color.vpnBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Logo
                HStack(spacing: 8) {
                    Image("WireDog Head Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 38)

                    Image("WireDog Text Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 52)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                // With the Duo's settings gear on the right, the envelope mirrors it on the left
                // so the pair doesn't crowd the logo. Elsewhere it stays on the right.
                .overlay(alignment: .leading) {
                    if onOpenSettings != nil {
                        AnnouncementsButton(showAnnouncements: $showAnnouncements)
                            .padding(.leading, 32)
                            // Nudged down to sit level with the gear.
                            .offset(y: 2)
                    }
                }
                .overlay(alignment: .trailing) {
                    HStack(spacing: 16) {
                        if onOpenSettings == nil {
                            AnnouncementsButton(showAnnouncements: $showAnnouncements)
                        }
                        if let onOpenSettings {
                            Button(action: onOpenSettings) {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: 22))
                                    .foregroundColor(.vpnTextSecondary)
                            }
                        }
                    }
                    .padding(.trailing, 32)
                }
                .padding(.top, 12)
                .padding(.bottom, 20)

                // Location & IP Info — tappable when connected to show connection stats
                VStack(spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Your Location")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.vpnTextSecondary)

                            Text(locationText)
                                .font(.custom("Iosevka Term Extended", size: 16))
                                .fontWeight(.semibold)
                                .foregroundColor(vpnManager.connectionState == .connected ? statusColor : .vpnRed)
                                .accessibilityIdentifier("connect.location")
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 4) {
                            Text("IP Address")
                                .font(.system(size: 12))
                                .foregroundColor(.vpnTextSecondary)

                            Text(vpnManager.displayIP)
                                .font(.custom("Iosevka Term Extended", size: 16))
                                .foregroundColor(vpnManager.connectionState == .connected ? statusColor : .vpnRed)
                                .accessibilityIdentifier("connect.ip")
                        }
                    }
                }
                .padding(16)
                .background(Color.vpnCardBackground)
                .cornerRadius(12)
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
                .onTapGesture {
                    if vpnManager.connectionState == .connected,
                       vpnManager.selectedServer != nil {
                        showServerDetails = true
                    }
                }

                Spacer()

                // Large Shield Power Button
                // The explanation under an unhealthy status needs room, which small screens only
                // have if the button gives some up.
                VStack(spacing: vpnManager.statusDetail == nil ? 24 : 14) {
                    PowerButton(vpnManager: vpnManager, scale: vpnManager.statusDetail == nil ? 1 : 0.72)

                    VStack(spacing: 8) {
                        Text(statusText)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundColor(statusColor)
                            .tracking(0.5)
                            .accessibilityIdentifier("connect.status")

                        if let detail = vpnManager.statusDetail {
                            Text(detail)
                                .font(.system(size: 13))
                                .foregroundColor(.vpnTextSecondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 32)
                        }

                        TurnOffBlockingButton(vpnManager: vpnManager)
                    }
                }

                Spacer()

                if showUpgradeCard {
                    UpgradeCard(onTap: { vpnManager.presentPaywall() })
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                } else {
                    // Connection Time Card
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Connection Time")
                            .font(.system(size: 14))
                            .foregroundColor(.vpnTextSecondary)

                        HStack(spacing: 8) {
                            if vpnManager.connectionState == .connected {
                                Text(vpnManager.connectionDuration.formattedHMS)
                                    .font(.custom("Iosevka Term Extended", size: 22))
                                    .fontWeight(.semibold)
                                    .foregroundColor(statusColor)
                            } else {
                                Text("00:00:00")
                                    .font(.custom("Iosevka Term Extended", size: 22))
                                    .fontWeight(.semibold)
                                    .foregroundColor(.vpnTextTertiary)
                            }
                            Spacer()
                        }
                    }
                    .padding(16)
                    .background(Color.vpnCardBackground)
                    .cornerRadius(12)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }

                // Server Info Card — always tappable to open server selector
                if let server = vpnManager.selectedServer {
                    Button(action: { showServerSelector = true }) {
                        ServerInfoCard(server: server)
                    }
                    .accessibilityIdentifier("connect.serverCard")
                    .disabled(onOpenSettings != nil)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
        }
        .connectSheets(
            vpnManager: vpnManager,
            showAnnouncements: $showAnnouncements,
            showServerDetails: $showServerDetails,
            showServerSelector: $showServerSelector
        )
    }
}

// Replaces the connection-time card for accounts with no active plan. The whole card is the
// button; the chevron is the tap affordance.
private struct UpgradeCard: View {
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Get a WireDog VPN")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.vpnTextPrimary)

                    Text("Choose your plan")
                        .font(.system(size: 14))
                        .foregroundColor(.vpnTextSecondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.vpnTextSecondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.vpnCardBackground)
            .cornerRadius(12)
        }
        .buttonStyle(.plain)
    }
}

#Preview {
    ConnectView(vpnManager: VPNManager())
}
