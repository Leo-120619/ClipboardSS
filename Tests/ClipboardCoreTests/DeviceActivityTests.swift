import Foundation
import Testing
@testable import ClipboardCore

/// The same cases are in DeviceActivityTests.cs and device_activity_test.dart.
@Suite("Device activity")
struct DeviceActivityTests {
    private let mac = UUID(uuidString: "6dfa617f-028a-41af-a8af-b4f371e62fff")!
    private let phone = UUID(uuidString: "550e8400-e29b-41d4-a716-446655440000")!
    private let start = Date(timeIntervalSince1970: 1_797_757_200)

    private func at(minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func entry(
        _ id: String,
        device: UUID? = nil,
        direction: DeviceActivity.Direction = .sent,
        kind: DeviceActivity.Kind = .text,
        status: DeviceActivity.Status = .done,
        at date: Date? = nil,
        detail: String? = nil,
        fileName: String? = nil
    ) -> DeviceActivity {
        DeviceActivity(
            id: id, deviceId: device ?? mac, deviceName: "Mac", direction: direction, kind: kind,
            startedAt: date ?? start, fileName: fileName,
            finishedAt: status == .inProgress ? nil : date ?? start, status: status, detail: detail
        )
    }

    @Test("lists the newest first and keeps the last 50 for 7 days")
    func keepsTheLast50For7Days() {
        var log = DeviceActivityLog()
        log.add(entry("running", status: .inProgress))
        for minute in 0..<60 { log.add(entry("\(minute)", at: at(minutes: Double(minute)))) }
        #expect(log.entries.first?.id == "59")
        #expect(log.entries.count == DeviceActivityLog.maxEntries)
        // A transfer that is still running is never dropped.
        #expect(log.find("running") != nil)

        log.prune(now: start.addingTimeInterval(DeviceActivityLog.retention + 58 * 60))
        #expect(log.entries.map(\.id) == ["59", "58", "running"])
    }

    @Test("a finished entry cannot be reopened by late progress")
    func finishedEntryStaysFinished() {
        var log = DeviceActivityLog()
        log.add(entry("a", status: .inProgress))
        let running = log.update("a") { $0.progress = 0.5 }
        #expect(running)
        #expect(log.active.map(\.progress) == [0.5])
        log.update("a") { $0.status = .cancelled }
        let finished = log.update("a") { $0.progress = 0.6 }
        #expect(!finished)
        #expect(log.entries.map(\.status) == [.cancelled])
        #expect(log.active.isEmpty)
    }

    @Test("knows when each device was last sent to and received from")
    func lastTimes() {
        var log = DeviceActivityLog()
        log.add(entry("1", at: at(minutes: 1)))
        log.add(entry("2", direction: .received, at: at(minutes: 2)))
        log.add(entry("3", status: .failed, at: at(minutes: 3), detail: "Why."))
        log.add(entry("4", device: phone, at: at(minutes: 4)))
        log.add(entry("5", status: .cancelled, at: at(minutes: 5)))
        #expect(log.times(for: mac) == DeviceTimes(
            lastSeenAt: at(minutes: 2), lastSentAt: at(minutes: 1), lastReceivedAt: at(minutes: 2),
            lastFailedAt: at(minutes: 3), lastFailure: "Why."
        ))
        #expect(log.times(for: phone).lastSentAt == at(minutes: 4))

        // A send that goes through settles the earlier failure.
        log.add(entry("6", at: at(minutes: 6)))
        #expect(log.times(for: mac) == DeviceTimes(
            lastSeenAt: at(minutes: 6), lastSentAt: at(minutes: 6), lastReceivedAt: at(minutes: 2)
        ))
    }

    /// "Offline · last seen 12:20" next to "Sent 2:10" would make no sense.
    @Test("a device that took or sent something was seen then")
    func exchangeCountsAsSeen() {
        var log = DeviceActivityLog()
        log.noteSeen(mac, at: at(minutes: 1))
        log.add(entry("sent", at: at(minutes: 5)))
        #expect(log.times(for: mac).lastSeenAt == at(minutes: 5))
        log.add(entry("received", direction: .received, at: at(minutes: 6)))
        #expect(log.times(for: mac).lastSeenAt == at(minutes: 6))
        // Nobody answered these.
        log.add(entry("failed", status: .failed, at: at(minutes: 7)))
        log.add(entry("unconfirmed", kind: .file, status: .unconfirmed, at: at(minutes: 8)))
        #expect(log.times(for: mac).lastSeenAt == at(minutes: 6))
        // One that ended before the device was last seen changes nothing.
        log.noteSeen(mac, at: at(minutes: 10))
        log.add(entry("earlier", at: at(minutes: 9)))
        #expect(log.times(for: mac).lastSeenAt == at(minutes: 10))
    }

    @Test("clearing the list keeps the times and what is still running")
    func clearing() {
        var log = DeviceActivityLog()
        log.add(entry("done"))
        log.add(entry("running", status: .inProgress))
        log.clearFinished()
        #expect(log.entries.map(\.id) == ["running"])
        #expect(log.times(for: mac).lastSentAt == start)
    }

    @Test("survives a restart without what was still running")
    func restart() throws {
        var log = DeviceActivityLog()
        log.add(entry("file", kind: .file, status: .failed, detail: "Why.", fileName: "a.pdf"))
        log.add(entry("running", status: .inProgress))
        log.noteSeen(phone, at: start)

        var restored = DeviceActivityLog()
        let saved = try log.encoded()
        restored.restore(from: saved, now: start)
        #expect(restored.entries.map(\.id) == ["file"])
        #expect(restored.entries.first?.title == "a.pdf")
        #expect(restored.entries.first?.detail == "Why.")
        #expect(restored.entries.first?.time == start)
        #expect(restored.times(for: mac).lastFailure == "Why.")
        #expect(restored.times(for: phone).lastSeenAt == start)
    }

    @Test("skips saved entries it cannot read")
    func unreadableEntries() throws {
        var log = DeviceActivityLog()
        log.add(entry("good"))
        let saved = try log.encoded()
        var json = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let entries = try #require(json["entries"] as? [Any])
        json["entries"] = [["id": "bad", "status": "unheard of"] as Any] + entries
        json["devices"] = [mac.uuidString: 7]

        var restored = DeviceActivityLog()
        let changed = try JSONSerialization.data(withJSONObject: json)
        restored.restore(from: changed, now: start)
        #expect(restored.entries.map(\.id) == ["good"])
        for nonsense in ["nonsense", "null", ""] {
            restored.restore(from: Data(nonsense.utf8), now: start)
            #expect(restored.entries.isEmpty)
        }
    }

    @Test("forgets unpaired devices")
    func retain() {
        var log = DeviceActivityLog()
        log.add(entry("1"))
        log.add(entry("2", device: phone))
        log.retain([phone])
        #expect(log.entries.map(\.id) == ["2"])
        #expect(log.times(for: mac).isEmpty)
    }

    @Test("a running entry can be withdrawn as if it had never been started")
    func withdraw() {
        var log = DeviceActivityLog()
        log.add(entry("done"))
        log.add(entry("running", status: .inProgress))
        log.withdraw("running")
        log.withdraw("done")
        #expect(log.entries.map(\.id) == ["done"])
    }
}
