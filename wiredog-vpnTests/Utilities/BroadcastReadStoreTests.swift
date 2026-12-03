import Testing
import Foundation
@testable import wiredog_vpn

/// Which announcements the user has read.
@Suite(.serialized)
struct BroadcastReadStoreTests {

    private let key = "broadcastReadMessageIds"

    @Test func nothingSaved_isEmpty() {
        UserDefaults.standard.removeObject(forKey: key)
        #expect(BroadcastReadStore.loadReadIds().isEmpty)
    }

    @Test func roundTrip() {
        defer { UserDefaults.standard.removeObject(forKey: key) }
        BroadcastReadStore.save(["a", "b"])
        #expect(BroadcastReadStore.loadReadIds() == ["a", "b"])
        BroadcastReadStore.save(["c"])
        #expect(BroadcastReadStore.loadReadIds() == ["c"])
    }

    @Test func corruptData_isEmpty() {
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(Data("{".utf8), forKey: key)
        #expect(BroadcastReadStore.loadReadIds().isEmpty)
    }
}
