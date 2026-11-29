import SwiftUI

/// Inner display, landscape: map and server list on the left, connect controls on the right.
/// The panes split at the middle of the screen, so the hinge falls on the divider, not on content.
struct DuoLandscapeView: View {
    @ObservedObject var vpnManager: VPNManager
    @State private var showSettings = false

    var body: some View {
        GeometryReader { proxy in
            // The system rail makes the left and right safe-area insets unequal, so the middle
            // of the safe area is not the middle of the screen. Size the left pane from the
            // screen's midpoint instead.
            let insets = proxy.safeAreaInsets
            let screenWidth = proxy.size.width + insets.leading + insets.trailing
            let leftWidth = screenWidth / 2 - insets.leading
            let rightWidth = proxy.size.width - leftWidth

            HStack(spacing: 0) {
                listPane
                    .frame(width: leftWidth)

                Group {
                    if showSettings {
                        DuoSettingsPane(vpnManager: vpnManager, onDone: { showSettings = false })
                    } else {
                        ConnectView(vpnManager: vpnManager, onOpenSettings: { showSettings = true })
                    }
                }
                .frame(width: rightWidth)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.vpnBorderColor)
                        .frame(width: 1)
                        .ignoresSafeArea()
                }
            }
        }
        .background(Color.vpnBackground.ignoresSafeArea())
    }

    private var listPane: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .top) {
                // The map runs under the rail and status bar; the pill and list stay inside
                // the safe area.
                DuoMapView(vpnManager: vpnManager)
                    .ignoresSafeArea(edges: [.top, .leading])

                LinearGradient(
                    colors: [.clear, .vpnBackground],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 70)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)

                StatusBannerView(vpnManager: vpnManager)
                    .padding(.top, 12)
                    .allowsHitTesting(false)
            }
            .frame(height: 250)

            DuoServerList(vpnManager: vpnManager)
                .padding(.horizontal, 16)
        }
        .background(Color.vpnBackground)
    }
}
