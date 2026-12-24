import AppKit
import ClipboardCore
import CryptoKit
import SwiftUI
import Testing
@testable import ClipboardSS

/// Draws the Devices page in every state it can be in. What it says is tested in DeviceRowsTests;
/// this shows that it can be drawn. To look at the pictures:
/// `DEVICES_PICTURES=/tmp/devices swift test --filter DevicesViewRenderTests`
@MainActor
@Suite("Devices page rendering")
struct DevicesViewRenderTests {
    @Test("every state can be drawn, in light and dark", arguments: DevicesPageState.allCases, [false, true])
    func draws(state: DevicesPageState, isDark: Bool) async throws {
        let image = try await picture(of: state.makeScene(), isDark: isDark)
        #expect(Self.colourCount(image) > 4)

        guard let folder = ProcessInfo.processInfo.environment["DEVICES_PICTURES"] else { return }
        let url = URL(fileURLWithPath: folder).appendingPathComponent("\(state)-\(isDark ? "dark" : "light").png")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try image.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// The view as it looks in a window, at two pixels per point.
    private func picture(of scene: PageScene, isDark: Bool) async throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let hosting = NSHostingView(rootView: scene.view.background(Color(nsColor: .windowBackgroundColor)))
        let size = hosting.fittingSize
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.close() }
        // Until what the page does when it appears is done.
        try await Task.sleep(for: .milliseconds(300))
        if let whileShown = scene.whileShown {
            try await whileShown()
            try await Task.sleep(for: .milliseconds(300))
        }
        hosting.layoutSubtreeIfNeeded()
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        image.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        return image
    }

    private static func colourCount(_ image: NSBitmapImageRep) -> Int {
        var colours: Set<[Int]> = []
        for x in stride(from: 0, to: image.pixelsWide, by: 7) {
            for y in stride(from: 0, to: image.pixelsHigh, by: 7) {
                var pixel = [0, 0, 0, 0]
                image.getPixel(&pixel, atX: x, y: y)
                colours.insert(pixel)
            }
        }
        return colours.count
    }

    @Test("the time a code is still valid is shown in minutes and seconds")
    func timeLeft() {
        let now = Date()
        #expect(AddDeviceView.timeLeft(until: now.addingTimeInterval(180), now: now) == "3:00")
        #expect(AddDeviceView.timeLeft(until: now.addingTimeInterval(64.2), now: now) == "1:05")
        #expect(AddDeviceView.timeLeft(until: now.addingTimeInterval(-1), now: now) == "0:00")
    }
}

/// What is on screen, and what happens while it is.
@MainActor
private struct PageScene {
    let view: AnyView
    var whileShown: (@MainActor () async throws -> Void)?

    init(_ view: some View, whileShown: (@MainActor () async throws -> Void)? = nil) {
        self.view = AnyView(view)
        self.whileShown = whileShown
    }
}

enum DevicesPageState: CaseIterable, Sendable {
    case noDevices, devices, activity, problems, locked, enterCode, showCode, codeEnded, compareNumbers, mainWindow

    @MainActor
    fileprivate func makeScene() async throws -> PageScene {
        // Three hours ago, so that there is something to tell.
        let clock = ManualClock(Date().addingTimeInterval(-3 * 60 * 60))
        let keys = TestPairKeyStorage()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevicesViewRenderTests-\(UUID().uuidString)", isDirectory: true)
        let model = try makeTestAppModel(
            store: ClipStore(storageDirectory: directory),
            pasteboard: NoPasteboard(),
            transport: AcceptingTransport(),
            identity: DeviceIdentity(id: UUID(), name: "MacBook Air"),
            keyStorage: keys,
            now: { clock.now }
        )
        model.showCoachMarks = false
        switch self {
        case .noDevices:
            break
        case .devices:
            let phone = try await exchange(with: model, clock)
            model.handleReceiveEvent(.started(
                transferId: "video", fileName: "Holiday video.mov", fileSize: 734_003_200, sourceDeviceId: phone
            ))
            model.handleReceiveEvent(.progress(transferId: "video", received: 62, total: 175))
        case .activity:
            _ = try await exchange(with: model, clock, showsPC: false)
        case .problems:
            try await problems(in: model)
        case .locked:
            _ = try await exchange(with: model, clock)
            keys.setLocked(true)
            await model.refreshDeviceLiveness()
        case .enterCode:
            let found = [("Pixel 9", "192.168.1.31"), ("Desk PC", "192.168.1.20")]
                .map { Peer(id: UUID(), name: $0.0, host: $0.1, port: 51_888) }
            model.sweepSubnet = { found }
            return PageScene(DevicesView(model: model, isAddingDevice: true))
        case .showCode:
            model.showPairingCode()
            return PageScene(DevicesView(model: model, isAddingDevice: true))
        case .codeEnded:
            model.showPairingCode()
            return PageScene(DevicesView(model: model, isAddingDevice: true)) {
                try await receivePairing(from: "Pixel 9", in: model, isGenuine: false)
            }
        case .compareNumbers:
            try await receivePairing(from: "Pixel 9", in: model)
            return PageScene(DevicesView(model: model, isAddingDevice: true))
        case .mainWindow:
            _ = try await exchange(with: model, clock)
            model.refresh()
            return PageScene(ClipboardRootView(model: model).frame(width: 720, height: 520))
        }
        return PageScene(DevicesView(model: model))
    }

    /// A phone that is connected, and a PC that went away an hour after it sent something.
    @MainActor
    private func exchange(with model: AppModel, _ clock: ManualClock, showsPC: Bool = true) async throws -> UUID {
        let (phone, pc) = (UUID(), UUID())
        try await model.addPairedDevice(phone, name: "Pixel 9", host: "192.168.1.31")
        model.pingDevice = { _, _ in .alive }
        if showsPC {
            try await model.addPairedDevice(pc, name: "Desk PC", host: "192.168.1.20")
            await model.checkDevice(pc)
            model.noteClipReceived(from: pc, type: .image)
            clock.advance(by: 60 * 60)
            model.pingDevice = { device, _ in device.id == phone ? .alive : .unverified }
            await model.checkDevice(pc)
        }
        await model.checkDevice(phone)
        clock.advance(by: 50 * 60)
        _ = await model.send(try model.store.addText("Meet at 7, table for four"), automatic: false)
        receive("Boarding pass.pdf", 245_760, from: phone, in: model)
        clock.advance(by: 20 * 60)
        model.handleReceiveEvent(.started(
            transferId: "damaged", fileName: "Scan 0042.tiff", fileSize: 9_437_184, sourceDeviceId: phone
        ))
        model.handleReceiveEvent(.failed(transferId: "damaged", reason: .damaged))
        clock.advance(by: clock.now.distance(to: Date()) - 4 * 60)
        model.noteClipReceived(from: phone, type: .text)
        clock.advance(by: 4 * 60)
        model.noteAuthenticatedContact(from: phone, remoteHost: "192.168.1.31")
        await model.refreshDeviceLiveness()
        return phone
    }

    @MainActor
    private func receive(_ name: String, _ size: Int64, from device: UUID, in model: AppModel) {
        model.handleReceiveEvent(.started(transferId: name, fileName: name, fileSize: size, sourceDeviceId: device))
        model.handleReceiveEvent(.completed(transferId: name, url: URL(fileURLWithPath: "/tmp/\(name)")))
    }

    @MainActor
    private func problems(in model: AppModel) async throws {
        let (outdated, firewalled, unpaired, paused) = (UUID(), UUID(), UUID(), UUID())
        try await model.addPairedDevice(outdated, name: "Old laptop")
        try await model.addPairedDevice(firewalled, name: "Desk PC")
        try await model.addPairedDevice(unpaired, name: "Pixel 9")
        try await model.addPairedDevice(paused, name: "Tablet")
        await model.setDevicePaused(paused, true)
        model.pingDevice = { device, _ in
            switch device.id {
            case outdated: .upgradeRequired
            case unpaired: .notPaired
            default: .unverified
            }
        }
        for id in [outdated, firewalled, unpaired] { await model.checkDevice(id) }
        model.noteAuthenticatedContact(from: firewalled, remoteHost: "192.168.1.20")
        model.lastError = "Not sent to Desk PC. It could not be reached."
    }

    /// The other device entered the code this Mac shows. Both show a number now, or the code is spent
    /// because the device did not keep to what it announced.
    @MainActor
    private func receivePairing(from name: String, in model: AppModel, isGenuine: Bool = true) async throws {
        let coordinator = model.pairingCoordinator
        model.showPairingCode()
        let (session, salt, id) = (PairingSession(), PairingSession.randomSalt(), UUID())
        let commitment = PairingSession.commitment(publicKey: session.ephemeralPublicKey, salt: salt)
        _ = try await coordinator.handlePairStartRequest(
            initiatorId: id, initiatorName: name, commitmentBase64: commitment.base64EncodedString(), remoteHost: "192.168.1.31"
        )
        _ = coordinator.handlePairRevealRequest(
            initiatorId: id,
            initiatorPubKeyBase64: session.ephemeralPublicKey.base64EncodedString(),
            saltBase64: (isGenuine ? salt : PairingSession.randomSalt()).base64EncodedString()
        )
    }
}

/// Takes every clip.
private struct AcceptingTransport: PeerTransport {
    func send(_ data: Data, to peer: Peer, timeout: TimeInterval) async throws -> Data {
        HTTPCodec.encodeResponse(HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"status":"ok"}"#.utf8)))
    }
}
