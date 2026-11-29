import SwiftUI
import UIKit

// Building blocks for the iPhone Duo inner-display layouts, where Servers and Connect merge
// into one view split along the hinge.

enum DuoLayout {
    /// The unfolded inner display is regular × regular. The folded outer display is compact
    /// horizontally in portrait and compact × compact in landscape, and a Split View window on
    /// the inner display is compact wide, so all of those keep the standard tabs. Size classes,
    /// not orientation or screen size, because the inner display is used in both orientations.
    /// An iPad is regular × regular too, and this layout is not meant for it, so phones only.
    static func isInnerDisplay(horizontal: UserInterfaceSizeClass?, vertical: UserInterfaceSizeClass?) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone && horizontal == .regular && vertical == .regular
    }
}

/// Map with the star backdrop, driven by the same selection state as the Servers tab.
struct DuoMapView: View {
    @ObservedObject var vpnManager: VPNManager

    var body: some View {
        ZStack {
            Color.vpnBackground
            StarPatternView()
            SVGView(
                svgName: "map",
                servers: vpnManager.availableServers,
                selectedServerId: vpnManager.selectedServer?.id,
                connectionState: vpnManager.connectionState,
                isSwitchingServer: vpnManager.isSwitchingServer,
                onServerTapped: { serverId in
                    vpnManager.selectServerFromMap(serverId)
                }
            )
        }
        .clipped()
    }
}

/// Search field, count header and a flat, scrollable server list.
struct DuoServerList: View {
    @ObservedObject var vpnManager: VPNManager
    @State private var searchText = ""

    private var servers: [Server] {
        let filtered = searchText.isEmpty ? vpnManager.availableServers : vpnManager.availableServers.filter {
            $0.countryName.localizedCaseInsensitiveContains(searchText) ||
            ($0.gatewayName?.localizedCaseInsensitiveContains(searchText) ?? false) ||
            ($0.city?.localizedCaseInsensitiveContains(searchText) ?? false) ||
            $0.countryCode.localizedCaseInsensitiveContains(searchText)
        }
        // Favorites first, then alphabetical by state / city / id, as in the Servers tab.
        return filtered.sorted {
            if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
            if $0.countryName != $1.countryName { return $0.countryName < $1.countryName }
            let c0 = $0.city ?? "", c1 = $1.city ?? ""
            return c0 == c1 ? $0.id < $1.id : c0 < c1
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            SearchBarView(searchText: $searchText)
                .onChange(of: searchText) { newValue in
                    let sanitized = String(newValue.filter { !$0.isNewline && !($0.asciiValue.map({ $0 < 0x20 }) ?? false) }.prefix(100))
                    if sanitized != newValue { searchText = sanitized }
                }

            HStack {
                Text("LOCATIONS (\(servers.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.vpnTextSecondary)
                Spacer()
            }

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 8) {
                    ForEach(servers) { server in
                        ServerRowView(
                            server: server,
                            isSelected: vpnManager.selectedServer?.id == server.id,
                            action: { vpnManager.selectServer(server) },
                            onToggleFavorite: { vpnManager.toggleFavorite(server) }
                        )
                        .id("\(server.id)-\(server.isFavorite)")
                    }
                }
                .padding(.bottom, 16)
            }
        }
    }
}

/// Settings with a title bar for panes that don't sit inside a tab.
struct DuoSettingsPane: View {
    @ObservedObject var vpnManager: VPNManager
    var onDone: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            if let onDone {
                HStack {
                    Text("Settings")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(.vpnTextPrimary)
                    Spacer()
                    Button("Done", action: onDone)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.vpnPrimary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 4)
            }
            SettingsView(vpnManager: vpnManager)
        }
        .background(Color.vpnBackground.ignoresSafeArea())
    }
}
