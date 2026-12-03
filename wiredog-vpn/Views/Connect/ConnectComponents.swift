import SwiftUI
import UIKit

// Pieces of the Connect screen that the standard layout and the Duo inner-display layouts share.

// Announcements — envelope icon. Hidden entirely when there's nothing relevant to show.
struct AnnouncementsButton: View {
    @ObservedObject private var broadcastService = BroadcastService.shared
    @Binding var showAnnouncements: Bool
    @State private var envelopePulse = false

    private var unreadAnnouncementCount: Int {
        broadcastService.unreadCount()
    }

    var body: some View {
        if !broadcastService.activeMessages().isEmpty {
            Button(action: { showAnnouncements = true }) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "envelope")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(.vpnTextPrimary)
                        .scaleEffect(envelopePulse ? 1.2 : 1.0)
                        .animation(.easeInOut(duration: 0.3).repeatCount(3, autoreverses: true), value: envelopePulse)

                    if unreadAnnouncementCount > 0 {
                        Text(unreadAnnouncementCount > 9 ? "9+" : "\(unreadAnnouncementCount)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Circle().fill(Color.vpnRed))
                            .offset(x: 10, y: -8)
                    }
                }
            }
            .offset(y: -1)
            .onChange(of: unreadAnnouncementCount) { count in
                guard count > 0 else { return }
                envelopePulse = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                    envelopePulse = false
                }
            }
        }
    }
}

// Large shield power button. `scale` shrinks the whole control (layout included) for tighter
// panes such as the Duo portrait controls card.
struct PowerButton: View {
    @ObservedObject var vpnManager: VPNManager
    var scale: CGFloat = 1
    @State private var isPulsing = false

    private var isConnecting: Bool {
        vpnManager.connectionState == .connecting || vpnManager.connectionState == .reconnecting
    }

    var body: some View {
        ZStack {
            if isConnecting {
                Circle()
                    .fill(vpnManager.statusColor.opacity(0.2))
                    .frame(width: 200, height: 200)
                    .scaleEffect(isPulsing ? 1.2 : 1.0)
                    .opacity(isPulsing ? 0 : 0.5)
                    .animation(.easeInOut(duration: 1.0).repeatForever(autoreverses: false), value: isPulsing)
                    .onAppear { isPulsing = true }
                    .onDisappear { isPulsing = false }
            }

            Circle()
                .stroke(vpnManager.statusColor, lineWidth: 4)
                .frame(width: 180, height: 180)

            Circle()
                .fill(vpnManager.statusColor)
                .frame(width: 140, height: 140)

            Image(systemName: vpnManager.statusIconName)
                .font(.system(size: 56, weight: .regular))
                .foregroundColor(.vpnBackground)
        }
        .scaleEffect(scale)
        .frame(width: 200 * scale, height: 200 * scale)
        .contentShape(Circle())
        .onTapGesture {
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.impactOccurred()
            vpnManager.toggleConnection()
        }
        // One button for VoiceOver and UI tests, instead of loose shapes and an icon.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(vpnManager.statusText)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { vpnManager.toggleConnection() }
        .accessibilityIdentifier("connect.power")
    }
}

// The way out when the kill switch is blocking and no tunnel is up. Needs no network.
struct TurnOffBlockingButton: View {
    @ObservedObject var vpnManager: VPNManager

    var body: some View {
        if vpnManager.isTrafficBlocked {
            Button(action: { vpnManager.turnOffBlocking() }) {
                Text("Turn off blocking")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.vpnTextPrimary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(Color.vpnCardBackground)
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.vpnBorderColor, lineWidth: 1)
                    )
            }
        }
    }
}

// Every sheet and alert the Connect screen can raise. Applied by each layout that shows
// connect controls so the paywall, announcements and error handling behave the same everywhere.
private struct ConnectSheetsModifier: ViewModifier {
    @ObservedObject var vpnManager: VPNManager
    @ObservedObject private var broadcastService = BroadcastService.shared
    @ObservedObject private var authService = AuthService.shared
    @Binding var showAnnouncements: Bool
    @Binding var showServerDetails: Bool
    @Binding var showServerSelector: Bool
    @State private var showExitSheet = false

    init(
        vpnManager: VPNManager,
        showAnnouncements: Binding<Bool>,
        showServerDetails: Binding<Bool>,
        showServerSelector: Binding<Bool>
    ) {
        self.vpnManager = vpnManager
        self._showAnnouncements = showAnnouncements
        self._showServerDetails = showServerDetails
        self._showServerSelector = showServerSelector
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showAnnouncements) {
                BroadcastListView(broadcastService: broadcastService)
            }
            .sheet(isPresented: $showServerDetails) {
                if let server = vpnManager.selectedServer {
                    ServerDetailsSheet(
                        server: server,
                        connectionDuration: vpnManager.connectionDuration,
                        originalIP: vpnManager.originalIP,
                        vpnIP: vpnManager.publicIP,
                        isConnected: vpnManager.connectionState == .connected
                    )
                }
            }
            .sheet(isPresented: $showServerSelector) {
                if #available(iOS 16, *) {
                    ServerSelectorSheet(vpnManager: vpnManager)
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.hidden)
                } else {
                    ServerSelectorSheet(vpnManager: vpnManager)
                }
            }
            .alert("Error", isPresented: Binding(
                get: { vpnManager.errorMessage != nil },
                set: { if !$0 { vpnManager.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(vpnManager.errorMessage ?? "")
            }
            .sheet(isPresented: Binding(
                get: { vpnManager.needsSubscription },
                set: { if !$0 { vpnManager.needsSubscription = false } }
            ), onDismiss: handlePaywallDismissed) {
                SubscriptionSheet {
                    vpnManager.needsSubscription = false
                    if let server = vpnManager.pendingServer {
                        vpnManager.connect(to: server)
                    }
                }
            }
            .sheet(isPresented: $showExitSheet, onDismiss: {
                // Sent or swiped away, bring the reminder schedule up to date.
                Task { await ReminderService.shared.sync(for: authService.currentUser) }
            }) {
                PaywallExitSheet { reason in
                    // Kept on this device so reminder wording can match it.
                    ReminderService.shared.recordExitReason(reason, for: authService.currentUser)
                }
            }
    }

    /// Called whenever the paywall closes. A first-time visitor who leaves without buying is
    /// counted once, then asked once (per account) what is holding them back.
    private func handlePaywallDismissed() {
        guard let user = authService.currentUser, user.isUnpaidNeverPaid else { return }
        MilestoneService.shared.record(.paywallDismissed)

        let shownKey = "paywall_exit_shown_\(user.id)"
        guard !UserDefaults.standard.bool(forKey: shownKey) else { return }
        UserDefaults.standard.set(true, forKey: shownKey)

        // Let the paywall finish closing before the next sheet comes up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            showExitSheet = true
        }
    }
}

extension View {
    func connectSheets(
        vpnManager: VPNManager,
        showAnnouncements: Binding<Bool>,
        showServerDetails: Binding<Bool>,
        showServerSelector: Binding<Bool>
    ) -> some View {
        modifier(ConnectSheetsModifier(
            vpnManager: vpnManager,
            showAnnouncements: showAnnouncements,
            showServerDetails: showServerDetails,
            showServerSelector: showServerSelector
        ))
    }
}

// Display strings for the connect info card, shared by every layout that shows one.
extension VPNManager {
    var isShowingTransition: Bool {
        if isFetchingNetworkInfo { return true }
        switch connectionState {
        case .connecting, .disconnecting, .reconnecting: return true
        case .connected, .disconnected: return false
        }
    }

    var displayLocation: String {
        if isShowingTransition { return "Loading..." }
        if connectionState == .connected, let server = selectedServer {
            return server.gatewayName ?? "\(server.city ?? server.countryName), \(server.countryCode)"
        }
        return currentLocation ?? "Unknown"
    }

    var displayIP: String {
        if isShowingTransition { return "Loading..." }
        return publicIP ?? "Unknown"
    }
}
