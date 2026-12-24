import Foundation
import Testing
@testable import ClipboardCore

/// The status and tracker cases are the same in DeviceLinkTests.cs and device_link_test.dart.
@Suite("Device link")
struct DeviceLinkTests {
    private let id = UUID(uuidString: "6dfa617f-028a-41af-a8af-b4f371e62fff")!

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_797_757_200 + seconds) }

    private func status(
        paused: Bool = false, locked: Bool = false, needsUpdate: Bool = false, clockOutOfSync: Bool = false,
        reachable: Bool = false, heard: Bool = false, checking: Bool = false, notPaired: Bool = false
    ) -> DeviceStatus {
        .resolve(
            paused: paused, locked: locked, needsUpdate: needsUpdate, clockOutOfSync: clockOutOfSync,
            reachable: reachable, heard: heard, checking: checking, notPaired: notPaired
        )
    }

    private func check(_ tracker: inout DeviceLinkTracker, at seconds: TimeInterval, answered: Bool, definite: Bool = false) {
        let check = tracker.beginCheck()
        tracker.noteCheck(id, check: check, answered: answered, now: at(seconds), definite: definite)
    }

    @Test("is connected only when both directions work")
    func connectedNeedsBothDirections() {
        #expect(status(reachable: true, heard: true) == .connected)
        #expect(status(reachable: true) == .sendOnly)
        #expect(status(heard: true) == .receiveOnly)
        #expect(status() == .offline)
    }

    @Test("says it is checking instead of guessing")
    func checkingInsteadOfGuessing() {
        #expect(status(checking: true) == .checking)
        #expect(status(reachable: true, checking: true) == .checking)
        #expect(status(heard: true, checking: true) == .checking)
        #expect(status(reachable: true, heard: true, checking: true) == .connected)
    }

    @Test("names what stops syncing before the state of the link")
    func blockersComeFirst() {
        #expect(status(paused: true, locked: true, needsUpdate: true, reachable: true, heard: true) == .paused)
        #expect(status(locked: true, needsUpdate: true, checking: true) == .locked)
        #expect(status(needsUpdate: true, clockOutOfSync: true) == .needsUpdate)
        #expect(status(clockOutOfSync: true, heard: true) == .clockOutOfSync)
    }

    @Test("a refusal only explains why a device is offline")
    func refusalOnlyExplainsOffline() {
        #expect(status(notPaired: true) == .needsPairing)
        #expect(status(paused: true, notPaired: true) == .paused)
        #expect(status(checking: true, notPaired: true) == .checking)
        // Anyone can send a refusal; what the device itself sent with our key says otherwise.
        #expect(status(heard: true, notPaired: true) == .receiveOnly)
        #expect(status(reachable: true, notPaired: true) == .sendOnly)
    }

    @Test("explains every state the user can do something about")
    func warningsHaveAdvice() {
        for status in DeviceStatus.allCases where status.isWarning {
            #expect(status.advice(name: "Mac") != nil, "\(status)")
        }
        #expect(DeviceStatus.needsUpdate.advice(name: "Mac")?.contains("on Mac") == true)
    }

    @Test("link-local and loopback sources are not nominated; IPv4-mapped ones are unwrapped")
    func nominableHosts() {
        #expect(DeviceLinkTracker.nominableHost("192.168.0.9") == "192.168.0.9")
        #expect(DeviceLinkTracker.nominableHost("::ffff:192.168.0.9") == "192.168.0.9")
        #expect(DeviceLinkTracker.nominableHost("fe80::1c2f") == nil)
        #expect(DeviceLinkTracker.nominableHost("127.0.0.1") == nil)
        #expect(DeviceLinkTracker.nominableHost("") == nil)
    }

    @Test("a contact is heard for 15 seconds and its address nominated for 60")
    func contactExpires() {
        var tracker = DeviceLinkTracker()
        tracker.noteContact(from: id, remoteHost: "10.0.0.44", now: at(0))
        tracker.refresh(now: at(15))
        #expect(tracker.isHeard(id))

        tracker.refresh(now: at(16))
        #expect(!tracker.isHeard(id))
        #expect(tracker.recentHosts(now: at(60)) == [id: "10.0.0.44"])
        #expect(tracker.recentHosts(now: at(61)).isEmpty)
    }

    @Test("a contact without a usable address keeps the last good one")
    func unusableAddressKeepsLastGoodOne() {
        var tracker = DeviceLinkTracker()
        tracker.noteContact(from: id, remoteHost: "10.0.0.44", now: at(0))
        tracker.noteContact(from: id, remoteHost: "fe80::1c2f", now: at(5))
        #expect(tracker.recentHosts(now: at(5)) == [id: "10.0.0.44"])
    }

    @Test("one missed check does not make a device unreachable, two do")
    func twoMissesMakeUnreachable() {
        var tracker = DeviceLinkTracker()
        check(&tracker, at: 0, answered: true)
        check(&tracker, at: 5, answered: false)
        #expect(tracker.isReachable(id))
        check(&tracker, at: 10, answered: true)
        check(&tracker, at: 15, answered: false)
        #expect(tracker.isReachable(id))
        check(&tracker, at: 20, answered: false)
        #expect(!tracker.isReachable(id))
    }

    @Test("a device that left is not said to still reach this one")
    func deviceThatLeftIsNotHeard() {
        var tracker = DeviceLinkTracker()
        check(&tracker, at: 0, answered: true)
        tracker.noteContact(from: id, remoteHost: "10.0.0.44", now: at(4))
        check(&tracker, at: 5, answered: false)
        tracker.refresh(now: at(5))
        #expect(tracker.isHeard(id), "one lost packet")
        check(&tracker, at: 10, answered: false)
        tracker.refresh(now: at(10))
        #expect(!tracker.isHeard(id))

        // It does reach this one: something is in the way in the other direction.
        tracker.noteContact(from: id, remoteHost: "10.0.0.44", now: at(11))
        tracker.refresh(now: at(11))
        #expect(tracker.isHeard(id))
        check(&tracker, at: 15, answered: false)
        tracker.refresh(now: at(15))
        #expect(tracker.isHeard(id))
    }

    @Test("a definite miss counts at once")
    func definiteMiss() {
        var tracker = DeviceLinkTracker()
        check(&tracker, at: 0, answered: true)
        check(&tracker, at: 5, answered: false, definite: true)
        #expect(!tracker.isReachable(id))
    }

    @Test("a slow check cannot undo a newer one")
    func slowCheckIsIgnored() {
        var tracker = DeviceLinkTracker()
        let slow = tracker.beginCheck()
        check(&tracker, at: 1, answered: true)
        tracker.noteCheck(id, check: slow, answered: false, now: at(2), definite: true)
        #expect(tracker.isReachable(id))
    }

    @Test("a slow check that finds the device counts")
    func slowCheckFindsIt() {
        var tracker = DeviceLinkTracker()
        let slow = tracker.beginCheck()
        let next = tracker.beginCheck()
        check(&tracker, at: 1, answered: false, definite: true)
        tracker.noteCheck(id, check: slow, answered: true, now: at(2))
        #expect(tracker.isReachable(id))
        tracker.noteCheck(id, check: next, answered: false, now: at(3), definite: true)
        #expect(tracker.isReachable(id))
    }

    @Test("knows since when both directions work")
    func connectedSince() {
        var tracker = DeviceLinkTracker()
        check(&tracker, at: 0, answered: true)
        tracker.refresh(now: at(0))
        #expect(tracker.connectedSince(id) == nil)

        tracker.noteContact(from: id, remoteHost: "10.0.0.44", now: at(3))
        tracker.refresh(now: at(3))
        check(&tracker, at: 5, answered: true)
        tracker.refresh(now: at(5))
        #expect(tracker.connectedSince(id) == at(3))

        tracker.refresh(now: at(30))
        #expect(tracker.connectedSince(id) == nil)
    }

    @Test("gives a device time to check in before calling it one-way")
    func settling() {
        var tracker = DeviceLinkTracker()
        #expect(tracker.isSettling(id, now: at(0)))
        check(&tracker, at: 0, answered: true)
        #expect(tracker.isSettling(id, now: at(14)))
        #expect(!tracker.isSettling(id, now: at(15)))
        check(&tracker, at: 16, answered: false, definite: true)
        #expect(!tracker.isSettling(id, now: at(16)))
    }

    @Test("a device that is paired again is checked afresh")
    func forgetCheck() {
        var tracker = DeviceLinkTracker()
        check(&tracker, at: 0, answered: true)
        tracker.forgetCheck(id)
        #expect(!tracker.isReachable(id))
        #expect(tracker.isSettling(id, now: at(20)))
    }

    @Test("forgets unpaired devices")
    func retain() {
        var tracker = DeviceLinkTracker()
        tracker.noteContact(from: id, remoteHost: "10.0.0.44", now: at(0))
        check(&tracker, at: 0, answered: true)
        tracker.refresh(now: at(0))
        tracker.retain([])
        #expect(!tracker.isHeard(id))
        #expect(tracker.reachableIds.isEmpty)
        #expect(tracker.recentHosts(now: at(0)).isEmpty)
        #expect(tracker.connectedSince(id) == nil)
    }
}
