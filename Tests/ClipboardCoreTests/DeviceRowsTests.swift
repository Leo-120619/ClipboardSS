import Foundation
import Testing
@testable import ClipboardCore

/// The words are the ones DeviceRowsTests.cs and devices_screen_test.dart expect.
@Suite("Device rows")
struct DeviceRowsTests {
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 14, minute: 30))!
    private let phone = PairedDevice(id: UUID(), name: "Phone", host: "10.0.0.2")

    private func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    private func row(
        _ status: DeviceStatus,
        device: PairedDevice? = nil,
        since: Date? = nil,
        times: DeviceTimes = DeviceTimes(),
        transfers: [DeviceActivity] = []
    ) -> DeviceRow {
        DeviceRow(snapshot(status, device: device, since: since, times: times, transfers: transfers), now: now)
    }

    private func snapshot(
        _ status: DeviceStatus,
        device: PairedDevice? = nil,
        since: Date? = nil,
        times: DeviceTimes = DeviceTimes(),
        transfers: [DeviceActivity] = []
    ) -> DeviceSnapshot {
        DeviceSnapshot(device: device ?? phone, status: status, connectedSince: since, times: times, transfers: transfers)
    }

    private func file(_ status: DeviceActivity.Status, sent: Bool = true, name: String = "report.pdf", detail: String? = nil) -> DeviceActivity {
        DeviceActivity(
            id: name, deviceId: phone.id, deviceName: "Phone", direction: sent ? .sent : .received, kind: .file,
            startedAt: ago(3), fileName: name, byteCount: 4_200_000,
            finishedAt: status == .inProgress ? nil : ago(2), status: status, detail: detail
        )
    }

    @Test("a connected device says since when, and what was exchanged")
    func connected() {
        let connected = row(.connected, since: ago(20), times: DeviceTimes(
            lastSeenAt: now, lastSentAt: ago(5), lastReceivedAt: ago(60 * 26)
        ))
        #expect(connected.statusLabel == "Connected")
        #expect(connected.statusDetail == " since \(EventTime.clock(ago(20)))")
        #expect(connected.tone == .good)
        #expect(connected.lastSent == "Sent 5 min. ago")
        #expect(connected.lastReceived == "Received yesterday, \(EventTime.clock(ago(60 * 26)))")
        #expect(connected.advice == nil)
        #expect(connected.lastFailure == nil)
        #expect(connected.canSend)
        #expect(connected.canPause)
        #expect(!connected.showsCheckAgain)
        #expect(!connected.canResume)
        #expect(!connected.isUnused)
        #expect(connected.address == "Address: 10.0.0.2")

        let yesterday = ago(60 * 26)
        #expect(row(.connected, since: yesterday).statusDetail == " since yesterday, \(EventTime.clock(yesterday))")
        let friday = ago(60 * 72)
        #expect(row(.connected, since: friday).statusDetail == " since \(EventTime.monthDay(friday)), \(EventTime.clock(friday))")
        #expect(row(.connected).isUnused)
    }

    @Test("a device that is away says when it was last seen")
    func away() {
        let offline = row(.offline, times: DeviceTimes(lastSeenAt: ago(7)))
        #expect(offline.statusLabel == "Offline")
        #expect(offline.statusDetail == " · last seen 7 min. ago")
        #expect(offline.tone == .muted)
        #expect(offline.showsCheckAgain)
        #expect(offline.canCheckAgain)
        #expect(!offline.canSend)
        #expect(row(.offline).statusDetail == " · not seen yet")

        #expect(row(.checking).statusLabel == "Checking…")
        #expect(row(.checking).statusDetail == "")
        #expect(!row(.checking).canCheckAgain)
    }

    @Test("a one-way link is a warning that says what to do")
    func oneWay() {
        let sendOnly = row(.sendOnly)
        #expect(sendOnly.tone == .warning)
        #expect(sendOnly.advice == "You can send to Phone, but it has not checked in here. Open ClipboardSS on Phone.")
        #expect(sendOnly.canSend)
        #expect(!sendOnly.isUnused)
        #expect(!row(.receiveOnly).canSend)
    }

    @Test("a device that needs pairing offers to unpair, and nothing else")
    func needsPairing() {
        let refused = row(.needsPairing)
        #expect(refused.statusLabel == "Needs pairing")
        #expect(refused.tone == .warning)
        #expect(refused.advice == "Phone is no longer paired with this device. Unpair it here, then pair them again.")
        #expect(refused.needsPairing)
        #expect(!refused.canPause && !refused.canSend && !refused.showsCheckAgain && !refused.canResume)
        #expect(!row(.offline).needsPairing)
        #expect(row(.offline).canPause)
    }

    @Test("locked devices offer to unlock")
    func locked() {
        let locked = row(.locked)
        #expect(locked.statusLabel == "Locked")
        #expect(locked.tone == .warning)
        #expect(locked.needsUnlock)
        #expect(!locked.canSend && !locked.showsCheckAgain)
        #expect(!row(.offline).needsUnlock)
    }

    @Test("a failed send says when and why")
    func failedSend() {
        let failed = DeviceTimes(lastFailedAt: ago(0.5), lastFailure: "It could not be reached.")
        #expect(row(.offline, times: failed).lastFailure == "Last send failed just now. It could not be reached.")
        #expect(row(.offline, times: DeviceTimes(lastFailedAt: ago(0.5))).lastFailure == "Last send failed just now.")
    }

    @Test("a paused device offers to resume")
    func paused() {
        let paused = row(.paused, device: PairedDevice(id: phone.id, name: "Phone", host: "10.0.0.2", connected: false))
        #expect(paused.advice == "Nothing is sent or received until you resume.")
        #expect(paused.canResume)
        #expect(!paused.canPause && !paused.canSend && !paused.showsCheckAgain)
    }

    @Test("transfers show their progress in the card")
    func transfers() {
        var receiving = file(.inProgress, sent: false, name: "photo.jpg")
        receiving.progress = 0.429
        let rows = row(.connected, transfers: [file(.inProgress), receiving]).transfers
        #expect(rows.map(\.title) == ["Sending report.pdf", "Receiving photo.jpg"])
        #expect(rows.map(\.progressText) == ["Starting…", "42%"])
        #expect(rows.map(\.isStarting) == [true, false])
    }

    @Test("finished entries say what happened", arguments: [
        (.done, true, "Sent to Phone · 4.2 MB", "arrow.up", .muted),
        (.done, false, "Received from Phone · 4.2 MB", "arrow.down", .muted),
        (.unconfirmed, true, "Sent to Phone · 4.2 MB", "questionmark.circle", .warning),
        (.failed, true, "Not sent to Phone · 4.2 MB", "exclamationmark.circle", .bad),
        (.failed, false, "Not received from Phone · 4.2 MB", "exclamationmark.circle", .bad),
        (.cancelled, true, "Sending to Phone was cancelled · 4.2 MB", "nosign", .muted),
        (.cancelled, false, "Receiving from Phone was cancelled · 4.2 MB", "nosign", .muted),
    ] as [(DeviceActivity.Status, Bool, String, String, Tone)])
    func finished(status: DeviceActivity.Status, sent: Bool, summary: String, symbol: String, tone: Tone) {
        let row = ActivityRow(file(status, sent: sent, detail: "Why"), now: now)
        #expect(row.summary == summary)
        #expect(row.symbol == symbol)
        #expect(row.tone == tone)
        #expect(row.time == "2 min. ago")
        #expect(row.detail == "Why")
    }

    @Test("a clip is listed without a size")
    func clip() {
        let row = ActivityRow(DeviceActivity(
            id: "1", deviceId: phone.id, deviceName: "Phone", direction: .sent, kind: .text,
            startedAt: now, finishedAt: now, status: .done
        ), now: now)
        #expect(row.title == "Text")
        #expect(row.summary == "Sent to Phone")
        #expect(row.time == "Just now")
    }

    @Test("the main window says how the devices are doing")
    func summary() {
        func said(_ devices: DeviceSnapshot...) -> DevicesSummary { DevicesSummary(DevicesSnapshot(devices: devices)) }
        let mac = snapshot(.connected, device: PairedDevice(id: UUID(), name: "Mac"))
        var oneWayMac = mac
        oneWayMac.status = .sendOnly

        #expect(said() == DevicesSummary(text: "No devices yet", tone: .muted))
        #expect(said(snapshot(.offline)) == DevicesSummary(text: "No device connected", tone: .muted))
        #expect(said(snapshot(.needsUpdate)) == DevicesSummary(text: "Phone: Needs update", tone: .warning))
        #expect(said(snapshot(.needsUpdate), oneWayMac) == DevicesSummary(text: "No device connected", tone: .muted))
        #expect(said(snapshot(.locked), snapshot(.locked)) == DevicesSummary(text: "Paired devices are locked", tone: .warning))
        #expect(said(snapshot(.needsUpdate), mac) == DevicesSummary(text: "Connected to Mac", tone: .good))
        #expect(said(snapshot(.connected), mac) == DevicesSummary(text: "2 devices connected", tone: .good))

        let busy = DevicesSnapshot(devices: [mac], activity: [file(.done), file(.inProgress, name: "a.zip")])
        #expect(DevicesSummary(busy) == DevicesSummary(text: "Sending a.zip · Starting…", tone: .good))
    }
}
