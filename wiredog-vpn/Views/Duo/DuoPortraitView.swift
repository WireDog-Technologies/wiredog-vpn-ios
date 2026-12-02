import SwiftUI

/// Inner display, portrait: map and status above the hinge, power button and server list below
/// it. Connect and Settings are the only tabs; Servers lives on the lower half of Connect.
struct DuoPortraitView: View {
    @ObservedObject var vpnManager: VPNManager
    @State private var tab = 0
    @State private var showAnnouncements = false
    @State private var showServerDetails = false
    @State private var showServerSelector = false

    private static let tabBarHeight: CGFloat = 49

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if tab == 0 {
                    connectPane
                } else {
                    DuoSettingsPane(vpnManager: vpnManager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            tabBar
        }
        .background(Color.vpnBackground.ignoresSafeArea())
        .connectSheets(
            vpnManager: vpnManager,
            showAnnouncements: $showAnnouncements,
            showServerDetails: $showServerDetails,
            showServerSelector: $showServerSelector
        )
    }

    // MARK: - Connect

    private var connectPane: some View {
        GeometryReader { proxy in
            // The hinge sits at the middle of the screen, which is not the middle of the safe
            // area, so measure the split against the full screen height.
            let top = proxy.safeAreaInsets.top
            let bottom = proxy.safeAreaInsets.bottom + Self.tabBarHeight
            let hingeY = (proxy.size.height + top + bottom) / 2 - top

            VStack(spacing: 0) {
                topHalf
                    .frame(height: hingeY)
                bottomHalf
            }
        }
    }

    private var topHalf: some View {
        ZStack(alignment: .top) {
            DuoMapView(vpnManager: vpnManager)
                .ignoresSafeArea(edges: .top)

            LinearGradient(colors: [.clear, .vpnBackground], startPoint: .top, endPoint: .bottom)
                .frame(height: 120)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)

            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image("WireDog Head Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 34)
                    Image("WireDog Text Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 46)
                }
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) {
                    AnnouncementsButton(showAnnouncements: $showAnnouncements)
                        .padding(.trailing, 28)
                }
                .padding(.top, 4)

                StatusBannerView(vpnManager: vpnManager)
                    .allowsHitTesting(false)

                Spacer()

                infoCard
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
            }
        }
    }

    private var infoCard: some View {
        let connected = vpnManager.connectionState == .connected
        let accent = connected ? vpnManager.statusColor : Color.vpnRed
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Your Location")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.vpnTextSecondary)
                Text(vpnManager.displayLocation)
                    .font(.custom("Iosevka Term Extended", size: 16))
                    .fontWeight(.semibold)
                    .foregroundColor(accent)
            }
            Spacer()
            VStack(spacing: 4) {
                Text("Connection Time")
                    .font(.system(size: 12))
                    .foregroundColor(.vpnTextSecondary)
                Text(connected ? vpnManager.connectionDuration.formattedHMS : "00:00:00")
                    .font(.custom("Iosevka Term Extended", size: 16))
                    .fontWeight(.semibold)
                    .foregroundColor(connected ? vpnManager.statusColor : .vpnTextTertiary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text("IP Address")
                    .font(.system(size: 12))
                    .foregroundColor(.vpnTextSecondary)
                Text(vpnManager.displayIP)
                    .font(.custom("Iosevka Term Extended", size: 16))
                    .foregroundColor(accent)
            }
        }
        .padding(16)
        .background(Color.vpnCardBackground)
        .cornerRadius(12)
        .onTapGesture {
            if connected, vpnManager.selectedServer != nil {
                showServerDetails = true
            }
        }
    }

    private var bottomHalf: some View {
        HStack(alignment: .top, spacing: 12) {
            controlsCard
                .frame(width: 230)

            DuoServerList(vpnManager: vpnManager)
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 12)
    }

    private var controlsCard: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)

            PowerButton(vpnManager: vpnManager, scale: 0.8)

            VStack(spacing: 6) {
                Text(vpnManager.statusText)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(vpnManager.statusColor)
                    .tracking(0.5)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                if let detail = vpnManager.statusDetail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundColor(.vpnTextSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                TurnOffBlockingButton(vpnManager: vpnManager)
            }
            .padding(.horizontal, 12)

            if let server = vpnManager.selectedServer {
                VStack(spacing: 2) {
                    Text(server.gatewayName ?? server.countryName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.vpnTextPrimary)
                    Text(server.isDedicated ? "Dedicated" : server.id)
                        .font(.custom("Iosevka Term Extended", size: 12))
                        .foregroundColor(.vpnPrimary)
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.vpnCardBackground)
        .cornerRadius(16)
    }

    // MARK: - Tab bar

    private var tabBar: some View {
        HStack(spacing: 0) {
            tabButton("Connect", systemImage: "power.circle.fill", index: 0)
            tabButton("Settings", systemImage: "gear", index: 1)
        }
        .frame(height: Self.tabBarHeight)
        .frame(maxWidth: .infinity)
        .background(Color.vpnCardBackground.ignoresSafeArea(edges: .bottom))
    }

    private func tabButton(_ title: String, systemImage: String, index: Int) -> some View {
        Button(action: { tab = index }) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: 22))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(tab == index ? .vpnPrimary : Color(white: 0.56))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
    }
}
