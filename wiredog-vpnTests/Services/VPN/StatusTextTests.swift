import Testing
import Foundation
@testable import wiredog_vpn

/// Every status label under the power button. The device tests (wiredog-vpnUITests) wait for these
/// exact texts, so a change here must be made there too.
struct StatusTextTests {

    private func text(_ state: ConnectionState, healthy: Bool = true, killSwitch: Bool = false,
                      blocked: Bool = false) -> String {
        VPNStatusPresentation(state: state, isHealthy: healthy, isKillSwitchActive: killSwitch, isBlocked: blocked).text
    }

    @Test func disconnected_isUnprotected() {
        #expect(text(.disconnected) == "UNPROTECTED")
        #expect(text(.disconnected, killSwitch: true) == "UNPROTECTED")
    }

    @Test func disconnectedAndBlocked_saysInternetBlocked_andExplains() {
        let presentation = VPNStatusPresentation(state: .disconnected, isHealthy: true, isKillSwitchActive: true, isBlocked: true)
        #expect(presentation.text == "INTERNET BLOCKED")
        #expect(presentation.detail?.contains("turn off blocking") == true)
    }

    @Test func transitions_haveTheirOwnLabels_andNoExplanation() {
        #expect(text(.connecting) == "CONNECTING...")
        #expect(text(.reconnecting) == "RECONNECTING...")
        #expect(text(.disconnecting) == "DISCONNECTING...")
        for state in [ConnectionState.connecting, .reconnecting, .disconnecting] {
            #expect(VPNStatusPresentation(state: state, isHealthy: true, isKillSwitchActive: false).detail == nil)
        }
    }

    @Test func connectedUnhealthy_dependsOnTheKillSwitch() {
        #expect(text(.connected, healthy: false, killSwitch: true) == "PROTECTED (NO VPN)")
        #expect(text(.connected, healthy: false, killSwitch: false) == "CONNECTION ISSUE")
    }

    @Test func connectedHealthy_isGreenProtected_whateverTheKillSwitch() {
        #expect(text(.connected, killSwitch: false) == "PROTECTED")
        #expect(text(.connected, killSwitch: true) == "PROTECTED")
        #expect(VPNStatusPresentation(state: .connected, isHealthy: true, isKillSwitchActive: false).iconName == "shield.fill")
    }

    @Test func blockedFlag_onlyChangesTheDisconnectedLabel() {
        #expect(text(.connected, blocked: true) == "PROTECTED")
        #expect(text(.connecting, blocked: true) == "CONNECTING...")
    }
}
