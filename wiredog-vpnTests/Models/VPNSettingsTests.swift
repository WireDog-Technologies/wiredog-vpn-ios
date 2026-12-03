import Testing
import Foundation
@testable import wiredog_vpn

/// Settings defaults and storage. The defaults are a privacy promise (blocking on, kill switch
/// opt-in), and saved settings must survive an app update that adds a new setting.
@Suite(.serialized)
struct VPNSettingsTests {

    private let storageKey = "vpnSettings"

    @Test func defaults() {
        let settings = VPNSettings()
        #expect(settings.isKillSwitchEnabled == false)
        #expect(settings.isAutoConnectEnabled == false)
        #expect(settings.isIPv6Enabled == true)
        #expect(settings.isLANAccessEnabled == true)
        #expect(settings.isBlockAdsEnabled == true)
        #expect(settings.isBlockMalwareEnabled == true)
        #expect(settings.protocolType == "AmneziaWG")
    }

    @Test func decodingOldSavedSettings_fillsMissingKeysWithDefaults() throws {
        let old = #"{"isKillSwitchEnabled": true, "isIPv6Enabled": false}"#.data(using: .utf8)!
        let settings = try JSONDecoder().decode(VPNSettings.self, from: old)
        #expect(settings.isKillSwitchEnabled == true)
        #expect(settings.isIPv6Enabled == false)
        #expect(settings.isAutoConnectEnabled == false)
        #expect(settings.isLANAccessEnabled == true)
        #expect(settings.isBlockAdsEnabled == true)
        #expect(settings.isBlockMalwareEnabled == true)
    }

    @Test func storage_roundTrip() {
        defer { UserDefaults.standard.removeObject(forKey: storageKey) }
        var settings = VPNSettings()
        settings.isKillSwitchEnabled = true
        settings.isAutoConnectEnabled = true
        settings.isBlockAdsEnabled = false
        SettingsStorage.saveSettings(settings)
        #expect(SettingsStorage.loadSettings() == settings)
    }

    @Test func storage_nothingSaved_givesDefaults() {
        UserDefaults.standard.removeObject(forKey: storageKey)
        #expect(SettingsStorage.loadSettings() == VPNSettings())
    }

    @Test func storage_corruptData_givesDefaults() {
        defer { UserDefaults.standard.removeObject(forKey: storageKey) }
        UserDefaults.standard.set(Data("not json".utf8), forKey: storageKey)
        #expect(SettingsStorage.loadSettings() == VPNSettings())
    }
}
