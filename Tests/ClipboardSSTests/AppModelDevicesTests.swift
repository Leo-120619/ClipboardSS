import ClipboardCore
import Combine
import CryptoKit
import Foundation
import Testing
@testable import ClipboardSS

/// Two complete apps, "Mac" and "Phone", on an in-memory network. The same cases are in
/// DeviceManagerTests.cs and app_state_devices_test.dart.
@MainActor
@Suite("Two devices on one network")
struct AppModelDevicesTests {
    private let lan: Lan
    private let mac: TestApp
    private let phone: TestApp

    init() async throws {
        lan = try Lan()
        mac = try await lan.addApp("Mac", at: "10.0.0.1")
        phone = try await lan.addApp("Phone", at: "10.0.0.2")
    }

    /// What a pairing leaves behind on both sides, followed by the check that the app then makes.
    private func pair() async throws {
        let key = SymmetricKey(size: .bits256)
        try await mac.model.addPairedDevice(phone.id, name: "Phone", host: lan.address(of: phone.id), key: key)
        try await phone.model.addPairedDevice(mac.id, name: "Mac", host: lan.address(of: mac.id), key: key)
        mac.model.pairingCoordinator.onDevicePaired?(phone.id)
        phone.model.pairingCoordinator.onDevicePaired?(mac.id)
        try await eventually { mac.device?.status == .connected && phone.device?.status == .connected }
        try await lan.settle()
    }

    /// Pairs like the two users would, each confirming the number they see.
    private func pairByCode(with peer: Peer) async throws {
        let code = phone.model.showPairingCode()
        mac.model.joinWithCode(code, peer: peer)
        let joining = mac.model.pairingCoordinator
        let hosting = phone.model.pairingCoordinator
        try await eventually {
            joining.joinComparison != nil && hosting.hostComparison != nil && !mac.model.joinInProgress
        }
        #expect(joining.joinComparison?.confirmCode == hosting.hostComparison?.confirmCode)
        mac.model.confirmJoin()
        phone.model.confirmHostedPairing()
        try await eventually { !mac.model.joinInProgress }
    }

    /// Copies a text on the Mac. Returns what its user is told, if anything.
    private func copy(_ text: String) async throws -> String? {
        try await mac.send(text, automatic: true).notice
    }

    /// Sends files from the Mac and waits until that is over. Returns the last error shown, if any.
    private func send(_ files: [URL]) async throws -> String? {
        mac.model.lastError = nil
        mac.model.sendFiles(files, to: phone.id)
        try await eventually { mac.model.transfers.allSatisfy { !$0.isActive } }
        return mac.model.lastError
    }

    /// The same for small files made for it.
    private func sendFiles(_ names: String...) async throws -> String? {
        try await send(names.map { try lan.file($0) })
    }

    // MARK: - Connection

    @Test("two devices are shown as connected right after pairing, and since when")
    func connectedAfterPairing() async throws {
        try await pair()
        #expect(mac.device?.connectedSince == lan.clock.now)
        #expect(phone.device?.connectedSince == lan.clock.now)
        #expect(mac.model.justPairedDevice?.name == "Phone")
    }

    @Test("a device that is switched off goes offline after two missed checks")
    func offlineAfterTwoMisses() async throws {
        try await pair()
        let lastSeen = lan.clock.now
        lan.switchedOff = ["10.0.0.2"]
        lan.clock.advance(by: 5)
        await mac.model.refreshDeviceLiveness()
        #expect(mac.device?.status == .connected)

        lan.clock.advance(by: 15)
        await mac.model.refreshDeviceLiveness()
        #expect(mac.device?.status == .offline)
        #expect(mac.device?.connectedSince == nil)
        #expect(mac.device?.times.lastSeenAt == lastSeen)
    }

    @Test("a link that works one way only says which way")
    func oneWayLink() async throws {
        try await pair()
        // The phone stops answering but still reaches the Mac, as behind a firewall.
        lan.switchedOff = ["10.0.0.2"]
        for _ in 0..<2 {
            lan.clock.advance(by: 8)
            await mac.model.refreshDeviceLiveness()
            await phone.model.refreshDeviceLiveness()
        }
        try await eventually { mac.device?.status == .receiveOnly }
        #expect(phone.device?.status == .sendOnly)
    }

    @Test("a device that makes contact from a new address is reachable there at once")
    func contactFromNewAddress() async throws {
        try await pair()
        lan.move(phone, to: "10.0.0.77")
        for _ in 0..<2 {
            lan.clock.advance(by: 8)
            await mac.model.refreshDeviceLiveness()
        }
        #expect(mac.device?.status == .offline)

        await phone.model.refreshDeviceLiveness()
        try await eventually { mac.device?.status == .connected }
        #expect(mac.device?.device.host == "10.0.0.77")
    }

    @Test("a device that appears on the network is looked for at once, where its listing leads")
    func bonjourAddress() async throws {
        try await pair()
        lan.move(phone, to: "10.0.0.77")
        lan.services["Phone"] = "10.0.0.77"
        mac.model.peerBrowser.update(listed: [Peer(id: phone.id, name: "Phone", host: "Phone", port: 0)])
        try await eventually { mac.device?.device.host == "10.0.0.77" }
        #expect(mac.model.isDeviceOnline(phone.id))
    }

    @Test("checking a device by hand also looks for it on the whole network")
    func checkAgain() async throws {
        try await pair()
        lan.move(phone, to: "10.0.0.77")
        lan.clock.advance(by: 20)
        var statuses: [DeviceStatus] = []
        let observer = mac.model.$devicesSnapshot.dropFirst().sink { statuses += $0.devices.map(\.status) }
        await mac.model.checkDevice(phone.id)
        observer.cancel()
        #expect(statuses.first == .checking)
        #expect(mac.device?.device.host == "10.0.0.77")
        #expect(mac.model.isDeviceOnline(phone.id))

        lan.switchedOff = ["10.0.0.77"]
        await mac.model.checkDevice(phone.id)
        #expect(mac.device?.status == .offline)
    }

    @Test("a device on an older version, or with a wrong clock, says so")
    func outdatedOrClockOutOfSync() async throws {
        try await pair()
        lan.answer = { _ in HTTPResponse(statusCode: 426, headers: [:], body: Data()) }
        await mac.model.checkDevice(phone.id)
        #expect(mac.device?.status == .needsUpdate)
        #expect(
            try await sendFiles("a.txt")
                == "Not sent to Phone. Update ClipboardSS on the other device to keep syncing."
        )

        lan.answer = nil
        await mac.model.checkDevice(phone.id)
        #expect(mac.device?.status == .connected)

        lan.answer = { _ in HTTPResponse(statusCode: 400, headers: [:], body: Data(#"{"status":"stale"}"#.utf8)) }
        await mac.model.checkDevice(phone.id)
        #expect(mac.device?.status == .clockOutOfSync)
        #expect(try await sendFiles("a.txt") == "Not sent to Phone. Clock out of sync with Phone.")
    }

    @Test("a device that was unpaired on the other side says so")
    func unpairedOnTheOtherSide() async throws {
        try await pair()
        await phone.model.unpairDevice(mac.id)
        for _ in 0..<2 {
            lan.clock.advance(by: 8)
            await mac.model.refreshDeviceLiveness()
        }
        #expect(mac.device?.status == .needsPairing)
        #expect(
            try await sendFiles("a.txt")
                == "Not sent to Phone. Phone is no longer paired with this device. Unpair it here, then pair them again."
        )

        // Another device has the phone's address now. It does not know the Mac either, but it is not the phone.
        lan.move(phone, to: "10.0.0.77")
        lan.switchedOff = ["10.0.0.77"]
        _ = try await lan.addApp("Tablet", at: "10.0.0.2")
        await mac.model.refreshDeviceLiveness()
        #expect(mac.device?.status == .offline)

        lan.switchedOff = []
        try await pair()
    }

    @Test("while the keys are locked nothing is synced, and no device takes that for unpaired")
    func lockedKeys() async throws {
        try await pair()
        mac.keys.setLocked(true)
        for _ in 0..<2 {
            lan.clock.advance(by: 8)
            await mac.model.refreshDeviceLiveness()
            await phone.model.refreshDeviceLiveness()
        }
        #expect(mac.device?.status == .locked)
        #expect(phone.device?.status == .offline)

        let clip = try mac.model.store.addText("hello")
        mac.model.sendToDevices(clip)
        try await eventually { mac.model.clipSendFeedback[clip.id] == .failed(AppModel.devicesLockedMessage) }
        #expect(try await phone.send("reply", automatic: false).deliveries.map(\.outcome) == [.rejected])
        #expect(try await sendFiles("a.txt") == "Not sent to Phone. \(AppModel.devicesLockedMessage)")

        await mac.model.unlockDevices()
        try await eventually { mac.device?.status == .connected && phone.device?.status == .connected }
        #expect(try await copy("again") == nil)
        #expect(phone.pasteboard.text == "again")
    }

    @Test("a request from a device that is not paired here changes nothing")
    func requestFromUnpairedDevice() async throws {
        try await phone.model.addPairedDevice(mac.id, name: "Mac", host: "10.0.0.1")
        await phone.model.checkDevice(mac.id)
        #expect(phone.device?.status == .needsPairing)
        #expect(try await phone.send("x", automatic: false).deliveries.map(\.outcome) == [.refused])
        mac.model.noteAuthenticatedContact(from: phone.id, remoteHost: "10.0.0.2")
        mac.model.noteClipReceived(from: phone.id, type: .text)
        try await lan.settle()
        #expect(mac.model.devicesSnapshot == DevicesSnapshot())
        #expect(mac.model.store.items.isEmpty)
    }

    // MARK: - Clips

    @Test("a clip is listed on both sides, with the device and the time, but never what it says")
    func clipIsListed() async throws {
        try await pair()
        #expect(try await copy("secret text") == nil)
        #expect(phone.pasteboard.text == "secret text")

        let sent = try #require(mac.activity.first)
        #expect(sent.title == "Text" && sent.deviceName == "Phone" && sent.isSent && sent.status == .done)
        #expect(mac.device?.times.lastSentAt == lan.clock.now)
        try await eventually { !phone.activity.isEmpty }
        let received = try #require(phone.activity.first)
        #expect(received.title == "Text" && received.deviceName == "Mac" && !received.isSent && received.status == .done)
        #expect(phone.device?.times.lastReceivedAt == lan.clock.now)
        #expect(try !mac.savedActivity().contains("secret"))
        #expect(try !phone.savedActivity().contains("secret"))
    }

    @Test("a device that is switched off is not reported with every copy")
    func switchedOffDeviceIsReportedOnce() async throws {
        try await pair()
        lan.switchedOff = ["10.0.0.2"]
        // It was there a moment ago, so it is worth knowing that this copy did not arrive.
        #expect(try await copy("one") == "Not sent to Phone. It could not be reached.")
        #expect(mac.activity.first?.status == .failed)
        #expect(mac.device?.times.lastFailedAt == lan.clock.now)
        #expect(try await copy("two") == nil)

        lan.clock.advance(by: 20)
        await mac.model.refreshDeviceLiveness()
        await mac.model.refreshDeviceLiveness()
        #expect(mac.device?.status == .offline)
        let listed = mac.activity.count
        #expect(try await copy("three") == nil)
        #expect(mac.activity.count == listed)

        // After a copy that arrived, a failure is news again.
        lan.switchedOff = []
        await mac.model.refreshDeviceLiveness()
        #expect(try await copy("four") == nil)
        #expect(phone.pasteboard.text == "four")
        lan.switchedOff = ["10.0.0.2"]
        #expect(try await copy("five") != nil)
    }

    @Test("a device that has this one paused refuses, and the sender is told")
    func pausedDeviceRefuses() async throws {
        try await pair()
        await phone.model.setDevicePaused(mac.id, true)
        #expect(phone.device?.status == .paused)
        #expect(
            try await copy("hello")
                == "Not sent to Phone. Sync is paused there, or it is no longer paired with this device."
        )
        #expect(phone.model.store.items.isEmpty)
        // A device paused here is not sent to at all.
        #expect(try await phone.send("back", automatic: false).deliveries.isEmpty)

        await phone.model.setDevicePaused(mac.id, false)
        #expect(phone.device?.status == .connected)
        #expect(try await copy("again") == nil)
        #expect(phone.pasteboard.text == "again")
    }

    @Test("a clip's send button says where the clip went, or why not")
    func sendButtonFeedback() async throws {
        let clip = try mac.model.store.addText("hello")
        func feedback() async throws -> ClipSendFeedback? {
            mac.model.lastError = nil
            mac.model.sendToDevices(clip)
            #expect(mac.model.clipSendFeedback[clip.id] == .sending)
            try await eventually { mac.model.clipSendFeedback[clip.id] != .sending }
            return mac.model.clipSendFeedback[clip.id]
        }
        #expect(try await feedback() == .failed("There is no device to send to. Add or resume one in Devices."))

        try await pair()
        #expect(try await feedback() == .sent("Sent to Phone."))
        #expect(mac.model.lastError == nil)

        lan.switchedOff = ["10.0.0.2"]
        #expect(try await feedback() == .failed("Not sent to Phone. It could not be reached."))
        #expect(mac.model.lastError == "Not sent to Phone. It could not be reached.")
    }

    // MARK: - Files

    @Test("a device that checks in while its pairing is still being saved is not overlooked")
    func contactWhilePairing() async throws {
        let key = SymmetricKey(size: .bits256)
        try await phone.model.addPairedDevice(mac.id, name: "Mac", host: "10.0.0.1", key: key)
        // The phone was faster: it has pinged the Mac, and does not do so again at once.
        mac.model.noteAuthenticatedContact(from: phone.id, remoteHost: "10.0.0.2")
        lan.switchedOff = ["10.0.0.1"]
        try await mac.model.addPairedDevice(phone.id, name: "Phone", host: "10.0.0.2", key: key)
        await mac.model.checkDevice(phone.id)
        #expect(mac.device?.status == .connected)
    }

    @Test("a file is listed at once and followed from start to finish on both sides")
    func fileIsFollowed() async throws {
        try await pair()
        let size: Int64 = 5 * 1_024 * 1_024
        let file = try lan.file("report.pdf", bytes: Int(size))
        var saved: [URL] = []
        phone.model.onReceivedFileCompleted = { saved.append($0) }
        lan.onRequest = { request in
            guard request.path == "/v1/file/chunk", request.headers["x-chunk-index"] == "1" else { return }
            // One of the two parts has arrived.
            try await eventually {
                [mac, phone].allSatisfy { (0.4..<1).contains($0.device?.transfers.first?.progress ?? 0) }
            }
        }

        mac.model.sendFiles([file], to: phone.id)
        #expect(mac.device?.transfers.map(\.title) == ["report.pdf"])
        try await eventually { mac.activity.first?.status == .done && phone.activity.first?.status == .done }

        #expect(mac.activity.first?.byteCount == size)
        let received = try #require(phone.activity.first)
        #expect(received.title == "report.pdf" && received.deviceName == "Mac" && !received.isSent)
        #expect(received.byteCount == size)
        let copy = try #require(received.savedURL)
        #expect(saved == [copy])
        #expect(try Data(contentsOf: copy) == Data(contentsOf: file))
        #expect(mac.device?.transfers.isEmpty == true)
        #expect(phone.device?.transfers.isEmpty == true)
    }

    @Test("a folder arrives as a .zip and leaves nothing behind")
    func folderArrivesAsZip() async throws {
        try await pair()
        let folder = lan.directory.appendingPathComponent("Trip photos", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))

        #expect(try await send([folder]) == nil)

        #expect(mac.activity.first?.title == "Trip photos.zip")
        #expect(mac.activity.first?.status == .done)
        #expect(phone.savedFiles == ["Trip photos.zip"])
        let size = try #require(mac.activity.first?.byteCount)
        #expect(size > 0)
        #expect(phone.activity.first?.byteCount == size)
        let staging = mac.model.shareStagingDirectory
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    @Test("files chosen while others are being sent wait for their turn")
    func filesWaitTheirTurn() async throws {
        try await pair()
        let files = try ["a.txt", "b.txt", "c.txt"].map { try lan.file($0) }
        mac.model.sendFiles([files[0], files[1]], to: phone.id)
        mac.model.sendFiles([files[2]], to: phone.id)
        #expect(mac.device?.transfers.count == 3)
        try await eventually { phone.activity.count == 3 && phone.activity.allSatisfy { $0.status == .done } }
        #expect(phone.activity.map(\.title) == ["c.txt", "b.txt", "a.txt"])
    }

    @Test("one file that fails does not stop the others, but is reported")
    func oneFileFails() async throws {
        try await pair()
        let files = [lan.directory.appendingPathComponent("missing.txt"), try lan.file("b.txt")]
        #expect(try await send(files) == "Not sent to Phone. The file could not be read.")
        #expect(mac.activity.map(\.status) == [.done, .failed])
        #expect(phone.savedFiles == ["b.txt"])
    }

    @Test("a file that cannot be sent says why in plain words")
    func refusedFile() async throws {
        try await pair()
        await phone.model.setDevicePaused(mac.id, true)
        #expect(try await sendFiles("a.txt") == "Not sent to Phone. Sync is paused on Phone.")
        #expect(mac.activity.first?.detail == "Sync is paused on Phone.")

        await mac.model.setDevicePaused(phone.id, true)
        #expect(try await sendFiles("a.txt") == "Phone is paused. Resume it to send.")
        await mac.model.unpairDevice(phone.id)
        #expect(try await sendFiles("a.txt") == "That device is no longer paired.")
    }

    @Test("files for a device that cannot be found fail together, after one search")
    func filesForMissingDevice() async throws {
        try await pair()
        lan.switchedOff = ["10.0.0.2"]
        let searches = lan.sweeps
        #expect(
            try await sendFiles("a.txt", "b.txt")
                == "Not sent to Phone. Could not reach Phone. Open ClipboardSS on it, on the same Wi-Fi."
        )
        #expect(mac.activity.map(\.status) == [.failed, .failed])
        #expect(lan.sweeps == searches + 1)
    }

    @Test("one lost check does not fail the files that are being sent")
    func oneLostCheck() async throws {
        try await pair()
        var checks = 0
        lan.onRequest = { request in
            guard request.path == LivenessPing.path else { return }
            checks += 1
            if checks == 1 { throw URLError(.timedOut) }
        }
        #expect(try await sendFiles("a.txt", "b.txt") == nil)
        #expect(mac.activity.map(\.status) == [.done, .done])
        #expect(phone.savedFiles.sorted() == ["a.txt", "b.txt"])
    }

    @Test("receiving a file can be stopped, and the sender is told")
    func receivingCanBeStopped() async throws {
        try await pair()
        lan.onRequest = { request in
            guard request.path == "/v1/file/chunk" else { return }
            try await eventually { !phone.model.transfers.isEmpty }
            phone.model.cancelTransfer(id: try #require(phone.model.transfers.first).id)
            try await eventually { phone.model.transfers.first?.status == .cancelled }
        }
        #expect(try await sendFiles("a.txt") == nil, "someone wanted it, so it is no error")
        #expect(mac.activity.first?.status == .cancelled)
        #expect(mac.activity.first?.detail == "Cancelled on Phone.")
        #expect(phone.activity.map(\.status) == [.cancelled])
        #expect(phone.savedFiles.isEmpty)
    }

    @Test("sending a file can be stopped, even if the connection is lost then", arguments: [false, true])
    func sendingCanBeStopped(losesConnection: Bool) async throws {
        try await pair()
        lan.onRequest = { request in
            guard request.path == "/v1/file/chunk" else { return }
            mac.model.cancelTransfer(id: try #require(mac.model.transfers.first).id)
            if losesConnection { throw URLError(.networkConnectionLost) }
        }
        #expect(try await sendFiles("a.txt") == nil)
        #expect(mac.activity.first?.status == .cancelled)
        #expect(mac.activity.first?.detail == nil)
        try await eventually { phone.activity.map(\.status) == [.cancelled] }
        #expect(phone.savedFiles.isEmpty)
    }

    @Test("a file can be stopped while its device is still being looked for")
    func sendingCanBeStoppedEarly() async throws {
        try await pair()
        lan.onRequest = { request in
            guard request.path == LivenessPing.path else { return }
            mac.model.cancelTransfer(id: try #require(mac.model.transfers.first).id)
            #expect(mac.model.transfers.first?.status == .cancelled)
        }
        #expect(try await sendFiles("a.txt") == nil)
        try await lan.settle()
        #expect(mac.activity.map(\.status) == [.cancelled])
        #expect(phone.activity.isEmpty)
    }

    @Test("a file whose sender disappeared does not stay under way forever")
    func senderDisappears() async throws {
        try await pair()
        lan.onRequest = { request in
            guard request.path.hasPrefix("/v1/file/"), request.path != "/v1/file/offer" else { return }
            throw URLError(.networkConnectionLost)
        }
        #expect(
            try await sendFiles("a.txt")
                == "Not sent to Phone. The connection to Phone was lost. Open ClipboardSS on it, then send the file again."
        )
        try await eventually { phone.device?.transfers.count == 1 }

        lan.clock.advance(by: 61)
        phone.model.collectTransferGarbage()
        try await eventually { phone.activity.first?.status == .failed }
        #expect(phone.activity.first?.detail == "The other device stopped sending.")
    }

    @Test("pausing a device ends what is under way with it", arguments: [true, false])
    func pausingEndsTransfers(pausedBySender: Bool) async throws {
        try await pair()
        lan.onRequest = { request in
            guard request.path == "/v1/file/chunk" else { return }
            if pausedBySender {
                await mac.model.setDevicePaused(phone.id, true)
            } else {
                await phone.model.setDevicePaused(mac.id, true)
            }
        }
        #expect(try await sendFiles("a.txt") == nil)
        #expect(mac.activity.map(\.status) == [.cancelled])
        try await eventually { phone.activity.map(\.status) == [.cancelled] }
        #expect(phone.savedFiles.isEmpty)
    }

    // MARK: - Pairing

    @Test("pairing with a device found over Bonjour stores its address, not the name of its listing")
    func pairingByCode() async throws {
        lan.services["Phone"] = "10.0.0.2"
        let listing = Peer(id: phone.id, name: "Phone", host: "Phone", port: 0)
        mac.model.peerBrowser.update(listed: [listing])
        #expect(mac.model.pairingCandidates == [listing])
        var calls = 0
        phone.model.onAttentionNeeded = { calls += 1 }

        try await pairByCode(with: listing)

        // The number has to be seen, even if the window was closed.
        #expect(calls == 1)
        #expect(phone.model.showDevices)
        #expect(mac.model.lastError == nil)
        try await eventually { mac.device?.status == .connected && phone.device?.status == .connected }
        #expect(mac.device?.device.host == "10.0.0.2")
        #expect(phone.device?.device.host == "10.0.0.1")
        #expect(mac.model.pairingCandidates.isEmpty)
    }

    @Test("a pairing that cannot be saved is reported on both sides")
    func pairingNotSaved() async throws {
        let peer = Peer(id: phone.id, name: "Phone", host: "10.0.0.2", port: 51_888)
        phone.keys.setFull(true)
        try await pairByCode(with: peer)
        #expect(phone.model.lastError == "The pairing could not be saved on this Mac. Show a new code and try again.")
        #expect(mac.model.lastError == AppModel.joinErrorMessage(PairingError.rejected))
        #expect(mac.model.pairedDevices.isEmpty && phone.model.pairedDevices.isEmpty)

        phone.keys.setFull(false)
        mac.keys.setFull(true)
        try await pairByCode(with: peer)
        #expect(
            mac.model.lastError
                == "The pairing could not be saved on this Mac. Unpair it on the other device, then try again."
        )
        #expect(mac.model.pairedDevices.isEmpty)
    }

    @Test("closing the Devices page puts its messages away")
    func closingThePage() async throws {
        try await pair()
        mac.model.showDevices = true
        mac.model.lastError = "Something went wrong."
        mac.model.showDevices = false
        #expect(mac.model.lastError == nil)
        #expect(mac.model.justPairedDevice == nil)
    }

    // MARK: - History

    @Test("unpairing forgets the device and what was exchanged with it")
    func unpairingForgets() async throws {
        try await pair()
        #expect(try await copy("hello") == nil)
        #expect(try mac.savedActivity().contains(phone.id.uuidString))
        await mac.model.unpairDevice(phone.id)
        #expect(mac.model.devicesSnapshot == DevicesSnapshot())
        #expect(try await mac.model.pairingCoordinator.pairedStore.getKey(for: phone.id) == nil)
        #expect(try !mac.savedActivity().contains(phone.id.uuidString))

        // It still checks in, which must not bring it back.
        await phone.model.refreshDeviceLiveness()
        mac.model.noteAuthenticatedContact(from: phone.id, remoteHost: "10.0.0.2")
        mac.model.saveActivity()
        #expect(mac.model.devicesSnapshot == DevicesSnapshot())
        #expect(try !mac.savedActivity().contains(phone.id.uuidString))
    }

    /// A second device next to the phone, which then stops answering without refusing either.
    private func addPCWhilePhoneHangs() async throws -> TestApp {
        try await pair()
        let pc = try await lan.addApp("PC", at: "10.0.0.3")
        let key = SymmetricKey(size: .bits256)
        try await mac.model.addPairedDevice(pc.id, name: "PC", host: "10.0.0.3", key: key)
        try await pc.model.addPairedDevice(mac.id, name: "Mac", host: "10.0.0.1", key: key)
        await mac.model.refreshDeviceLiveness()
        try await lan.settle()
        lan.hanging = ["10.0.0.2"]
        return pc
    }

    @Test("what one device got is listed at once, while another does not answer")
    func resultDoesNotWaitForOtherDevices() async throws {
        let pc = try await addPCWhilePhoneHangs()
        mac.model.broadcastCaptured(try mac.model.store.addText("hello"))
        try await eventually { mac.activity.contains { $0.deviceId == pc.id && $0.status == .done } }
        #expect(!mac.activity.contains { $0.deviceId == phone.id })

        lan.hanging = []
        try await eventually { mac.activity.contains { $0.deviceId == phone.id && $0.status == .done } }
        #expect(mac.activity.count == 2)
    }

    @Test("a failure is reported at once, while another device does not answer")
    func failureDoesNotWaitForOtherDevices() async throws {
        let pc = try await addPCWhilePhoneHangs()
        lan.switchedOff = ["10.0.0.3"]
        mac.model.broadcastCaptured(try mac.model.store.addText("hello"))
        try await eventually { mac.model.lastError == "Not sent to PC. It could not be reached." }
        #expect(mac.activity.map(\.deviceId) == [pc.id])

        lan.switchedOff = ["10.0.0.2", "10.0.0.3"]
        lan.hanging = []
        try await eventually { mac.activity.count == 2 }
        #expect(mac.model.lastError == "Not sent to PC and Phone. It could not be reached.")
    }

    @Test("the list and the last times are still there after a restart")
    func historySurvivesRestart() async throws {
        try await pair()
        #expect(try await copy("hello") == nil)
        lan.switchedOff = ["10.0.0.2"]

        let restarted = try await lan.restart(mac)
        #expect(restarted.device?.status == .checking)
        #expect(restarted.activity == mac.activity)
        await restarted.model.checkDevice(phone.id)
        #expect(restarted.device?.status == .offline)
        #expect(restarted.device?.times.lastSeenAt == lan.clock.now)
        #expect(restarted.device?.times.lastSentAt == lan.clock.now)

        restarted.model.clearActivity()
        #expect(restarted.activity.isEmpty)
        #expect(restarted.device?.times.lastSentAt == lan.clock.now)
    }
}

/// Delivers requests between apps by address, straight to the other app's server.
@MainActor
private final class Lan {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppModelDevicesTests-\(UUID().uuidString)", isDirectory: true)
    let clock = ManualClock()
    /// The apps by their current address.
    private var apps: [String: TestApp] = [:]
    /// Addresses that do not answer; they can still send.
    var switchedOff: Set<String> = []
    /// Addresses that keep a sender waiting, like a phone that is asleep.
    var hanging: Set<String> = []
    /// Bonjour service names, and the addresses behind them.
    var services: [String: String] = [:]
    /// Answers every request instead of the app at its address.
    var answer: ((HTTPRequest) -> HTTPResponse)?
    /// Runs before a request is delivered.
    var onRequest: (@MainActor (HTTPRequest) async throws -> Void)?
    /// How often an app searched the whole network.
    private(set) var sweeps = 0
    private var underWay = 0

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func addApp(_ name: String, at address: String) async throws -> TestApp {
        let app = try await launch(
            DeviceIdentity(id: UUID(), name: name),
            in: directory.appendingPathComponent(name, isDirectory: true),
            keys: TestPairKeyStorage()
        )
        apps[address] = app
        return app
    }

    /// The same app after it was quit and opened again.
    func restart(_ app: TestApp) async throws -> TestApp {
        let restarted = try await launch(app.identity, in: app.directory, keys: app.keys)
        if let current = address(of: app.id) { apps[current] = restarted }
        return restarted
    }

    func address(of deviceId: UUID) -> String? { apps.first { $0.value.id == deviceId }?.key }

    func move(_ app: TestApp, to address: String) {
        apps = apps.filter { $0.value.id != app.id }
        apps[address] = app
    }

    func file(_ name: String, bytes: Int = 3) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    /// Waits for what the apps do on their own, such as pinging a device back. An answer that was
    /// delivered may still have to be taken in; that must not happen after a test moved the clock.
    func settle() async throws {
        repeat {
            try await Task.sleep(for: .milliseconds(20))
        } while underWay > 0 || apps.values.contains { $0.model.isCheckingDevices }
    }

    func deliver(_ data: Data, from sender: UUID, to host: String) async throws -> Data {
        underWay += 1
        defer { underWay -= 1 }
        await Task.yield()
        let destination = services[host] ?? host
        while hanging.contains(destination) { try await Task.sleep(for: .milliseconds(5)) }
        guard !switchedOff.contains(destination), let app = apps[destination], let source = address(of: sender) else {
            throw URLError(.cannotConnectToHost)
        }
        let request = try HTTPCodec.parseRequest(data)
        try await onRequest?(request)
        if let answer { return HTTPCodec.encodeResponse(answer(request)) }
        return HTTPCodec.encodeResponse(await app.model.clipServer.respond(to: request, from: source))
    }

    private func sweep(for searcher: UUID) -> [Peer] {
        sweeps += 1
        return apps
            .filter { $0.value.id != searcher && !switchedOff.contains($0.key) }
            .map { Peer(id: $0.value.id, name: $0.value.identity.name, host: $0.key, port: 51_888) }
    }

    private func lookUp(_ service: String) -> String? { services[service] }

    private func launch(_ identity: DeviceIdentity, in directory: URL, keys: TestPairKeyStorage) async throws -> TestApp {
        let clock = self.clock
        let id = identity.id
        let pasteboard = TextPasteboard()
        let model = try makeTestAppModel(
            store: ClipStore(storageDirectory: directory),
            pasteboard: pasteboard,
            transport: LanTransport(lan: self, sender: id),
            identity: identity,
            keyStorage: keys,
            now: { clock.now }
        )
        let pairedStore = model.pairingCoordinator.pairedStore
        model.pingDevice = { device, host in
            guard let key = try? await pairedStore.getKey(for: device.id) else { return .unverified }
            return await LivenessPing.ping(host: host, deviceId: device.id, localDeviceId: id, pairKey: key) {
                try await self.deliver($0, from: id, to: host)
            }
        }
        model.findAddress = { await self.lookUp($0.host) }
        model.sweepSubnet = { await self.sweep(for: id) }
        model.observeDevices()
        await model.refreshPairedDevices()
        return TestApp(identity: identity, directory: directory, keys: keys, pasteboard: pasteboard, model: model)
    }
}

/// Carries the clips, files and pairing requests of one app.
private struct LanTransport: PeerTransport {
    let lan: Lan
    let sender: UUID

    func send(_ data: Data, to peer: Peer, timeout: TimeInterval) async throws -> Data {
        try await lan.deliver(data, from: sender, to: peer.host)
    }
}

/// One running app, and what its Devices page shows.
@MainActor
private struct TestApp {
    let identity: DeviceIdentity
    let directory: URL
    let keys: TestPairKeyStorage
    let pasteboard: TextPasteboard
    let model: AppModel

    var id: UUID { identity.id }
    /// The one device it is paired with.
    var device: DeviceSnapshot? { model.devicesSnapshot.devices.first }
    var activity: [DeviceActivity] { model.devicesSnapshot.activity }
    /// Names of the files it received.
    var savedFiles: [String] {
        let downloads = directory.appendingPathComponent("Downloads", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) ?? []
    }

    /// Adds a text to the clips and sends it to the paired devices.
    func send(_ text: String, automatic: Bool) async throws -> (deliveries: [ClipDelivery], notice: String?) {
        let clip = try model.store.addText(text)
        return await model.send(clip, automatic: automatic)
    }

    func savedActivity() throws -> String {
        try String(contentsOf: directory.appendingPathComponent("activity.json"), encoding: .utf8)
    }
}

/// Remembers the last text written.
private final class TextPasteboard: PasteboardClient {
    private(set) var text: String?

    func currentChangeCount() -> Int { 0 }
    func readSnapshot() -> ClipboardSnapshot { ClipboardSnapshot(text: nil, imageData: nil) }
    func clearContents() { text = nil }
    func writeText(_ text: String) { self.text = text }
    func writeImageData(_ data: Data) {}
}
