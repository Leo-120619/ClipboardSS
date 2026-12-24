import ClipboardCore
import dnssd
import Foundation
import Network
import Testing
@testable import ClipboardSS

@MainActor
@Suite("Peer browser")
struct PeerBrowserTests {
    @Test("parses Android Bonjour records with a device name")
    func parsesAndroidBonjourRecordWithDeviceName() throws {
        let identityId = UUID()
        let androidId = try #require(UUID(uuidString: "367c33ad-2707-4c1f-b9dc-5ff7f482bd00"))

        let peer = PeerBrowser.peer(
            serviceName: "367c33ad-2707-4c1f-b9dc-5ff7f482bd00",
            txt: [
                "deviceName": "Android Device",
                "deviceId": androidId.uuidString.lowercased(),
                "v": "2",
            ],
            identityId: identityId
        )

        #expect(peer == Peer(id: androidId, name: "Android Device", host: androidId.uuidString.lowercased(), port: 0))
    }

    @Test("uses service name when Android Bonjour TXT record omits device name")
    func usesServiceNameWhenAndroidBonjourRecordOmitsDeviceName() throws {
        let identityId = UUID()
        let androidId = try #require(UUID(uuidString: "367c33ad-2707-4c1f-b9dc-5ff7f482bd00"))

        let peer = PeerBrowser.peer(
            serviceName: "Android Device",
            txt: [
                "deviceId": androidId.uuidString.lowercased(),
                "v": "2",
            ],
            identityId: identityId
        )

        #expect(peer == Peer(id: androidId, name: "Android Device", host: "Android Device", port: 0))
    }

    @Test("lists a v1 peer but marks it as needing an update")
    func listsV1PeerAsNeedingUpdate() throws {
        let oldId = try #require(UUID(uuidString: "367c33ad-2707-4c1f-b9dc-5ff7f482bd00"))

        let peer = try #require(PeerBrowser.peer(
            serviceName: "Old Phone",
            txt: ["deviceName": "Old Phone", "deviceId": oldId.uuidString.lowercased(), "v": "1"],
            identityId: UUID()
        ))

        #expect(peer.protocolVersion == 1)
        #expect(peer.needsUpdate)
    }

    @Test("a v2 peer does not need an update")
    func v2PeerIsCurrent() throws {
        let peer = try #require(PeerBrowser.peer(
            serviceName: "Phone",
            txt: ["deviceId": UUID().uuidString.lowercased(), "v": "2"],
            identityId: UUID()
        ))
        #expect(!peer.needsUpdate)
    }

    @Test("ignores the local device")
    func ignoresLocalDevice() throws {
        let identityId = try #require(UUID(uuidString: "8fb5790c-4533-47bb-90af-827291247fe1"))

        let peer = PeerBrowser.peer(
            serviceName: "Leonardo's MacBook",
            txt: [
                "deviceName": "Leonardo's MacBook",
                "deviceId": identityId.uuidString.lowercased(),
                "v": "2",
            ],
            identityId: identityId
        )

        #expect(peer == nil)
    }

    private let phone = Peer(id: UUID(), name: "Phone", host: "Phone", port: 0)

    @Test("a device stays for a grace period after its listing disappears, however long it was listed")
    func keepsVanishedDeviceDuringGracePeriod() {
        let browser = PeerBrowser(identityId: UUID(), gracePeriod: 10)
        let listedAt = Date()
        browser.update(listed: [phone], now: listedAt)
        let vanishedAt = listedAt.addingTimeInterval(3_600)

        browser.update(listed: [], now: vanishedAt)
        #expect(browser.peers == [phone])
        browser.update(listed: [], now: vanishedAt.addingTimeInterval(9))
        #expect(browser.peers == [phone])
        browser.update(listed: [], now: vanishedAt.addingTimeInterval(11))
        #expect(browser.peers.isEmpty)
    }

    @Test("a device that stays away disappears without another change of the listings")
    func dropsVanishedDeviceByItself() async throws {
        let browser = PeerBrowser(identityId: UUID(), gracePeriod: 0.05)
        browser.update(listed: [phone])
        browser.update(listed: [])
        #expect(browser.peers == [phone])
        try await eventually { browser.peers.isEmpty }
    }

    @Test("a device that is listed again stays, with what the new listing says")
    func keepsDeviceThatComesBack() {
        let browser = PeerBrowser(identityId: UUID(), gracePeriod: 10)
        let start = Date()
        let renamed = Peer(id: phone.id, name: "Pixel 9", host: "Pixel 9", port: 0)
        browser.update(listed: [phone], now: start)
        browser.update(listed: [], now: start)
        browser.update(listed: [renamed], now: start.addingTimeInterval(1))
        #expect(browser.peers == [renamed])
        browser.update(listed: [renamed], now: start.addingTimeInterval(60))
        #expect(browser.peers == [renamed])
    }

    @Test("only a denied local network permission counts as no access")
    func recognisesDeniedPermission() {
        #expect(PeerBrowser.isAccessDenied(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        #expect(!PeerBrowser.isAccessDenied(.dns(DNSServiceErrorType(kDNSServiceErr_ServiceNotRunning))))
        #expect(!PeerBrowser.isAccessDenied(.posix(.ENETDOWN)))
    }
}

@Suite("Needs-update resolution")
struct DeviceNeedsUpdateTests {
    @Test("a paired device needs an update when mDNS or a probe reports an older protocol")
    func needsUpdateFromMdnsOrProbe() {
        let id = UUID()
        let old = Peer(id: id, name: "Old", host: "old", port: 0, protocolVersion: 1)
        let current = Peer(id: id, name: "New", host: "new", port: 0)
        #expect(AppModel.deviceNeedsUpdate(id, mdnsPeers: [old], outdatedDeviceIds: []))
        #expect(AppModel.deviceNeedsUpdate(id, mdnsPeers: [], outdatedDeviceIds: [id]))
        #expect(!AppModel.deviceNeedsUpdate(id, mdnsPeers: [current], outdatedDeviceIds: []))
    }
}
