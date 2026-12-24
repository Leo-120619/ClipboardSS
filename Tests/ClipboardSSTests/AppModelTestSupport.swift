import ClipboardCore
import CryptoKit
import Foundation
import Testing
@testable import ClipboardSS

/// A complete app model that reaches no network and shows no dialog: no device answers its pings,
/// and none is found, unless a test says so.
@MainActor
func makeTestAppModel(
    store: ClipStore,
    pasteboard: PasteboardClient,
    launchAtLogin: LaunchAtLoginControlling = LaunchAtLoginController(),
    screenTextCaptureService: any ScreenTextCapturing = ScreenTextCaptureService(),
    screenshotCaptureService: any ScreenshotCapturing = ScreenshotCaptureService(),
    ocrService: any ScreenshotTextRecognizing = StubTextRecognizer(),
    snippetStore: TextSnippetStore = TextSnippetStore(
        defaults: UserDefaults(suiteName: "AppModelTests-\(UUID().uuidString)") ?? .standard
    ),
    clipboardMonitor: ClipboardMonitor? = nil,
    transport: PeerTransport = TestPeerTransport(),
    identity: DeviceIdentity = DeviceIdentity(id: UUID(), name: "Test Mac"),
    keyStorage: PairKeyStorage = TestPairKeyStorage(),
    now: @escaping @Sendable () -> Date = { Date() }
) throws -> AppModel {
    let pairedStore = try PairedDeviceStore(
        storageURL: store.storageDirectory.appendingPathComponent("paired-devices.json"),
        keyStorage: keyStorage
    )
    let pairingCoordinator = PairingCoordinator(
        identity: identity,
        pairedStore: pairedStore,
        transport: transport
    )
    let clipReceiver = ClipReceiver(store: store, pasteboard: pasteboard, monitor: clipboardMonitor)
    let downloadsDir = store.storageDirectory.appendingPathComponent("Downloads", isDirectory: true)
    let transferEvents = FileTransferEventSink()
    let fileReceiver = FileReceiver(
        pairedStore: pairedStore,
        localDeviceId: identity.id,
        transfersDirectory: store.storageDirectory.appendingPathComponent("Transfers", isDirectory: true),
        destinationProvider: { downloadsDir },
        now: now,
        onEvent: { transferEvents.emit($0) }
    )
    let clipServer = try ClipServer(
        identity: identity,
        receiver: clipReceiver,
        pairingCoordinator: pairingCoordinator,
        fileReceiver: fileReceiver
    )
    let peerBrowser = PeerBrowser(identityId: identity.id)
    let clipSender = ClipSender(
        identity: identity,
        pairedStore: pairedStore,
        transport: transport,
        storageDirectory: store.storageDirectory
    )
    let fileSender = FileSender(
        identity: identity,
        pairedStore: pairedStore,
        transport: transport
    )

    let model = AppModel(
        store: store,
        writer: ClipboardWriter(pasteboard: pasteboard, store: store),
        screenshotCaptureService: screenshotCaptureService,
        ocrService: ocrService,
        screenTextCaptureService: screenTextCaptureService,
        launchAtLogin: launchAtLogin,
        pasteboard: pasteboard,
        snippetStore: snippetStore,
        pairingCoordinator: pairingCoordinator,
        peerBrowser: peerBrowser,
        clipSender: clipSender,
        clipServer: clipServer,
        fileSender: fileSender,
        fileReceiver: fileReceiver,
        clipboardMonitor: clipboardMonitor
    )
    transferEvents.setHandler { [weak model] event in
        Task { @MainActor in model?.handleReceiveEvent(event) }
    }
    model.clock = now
    model.pingDevice = { _, _ in .unverified }
    model.findAddress = { _ in nil }
    model.sweepSubnet = { [] }
    model.receiveModeProvider = { .defaultFolder }
    return model
}

extension AppModel {
    /// Files being sent and received, newest first.
    var transfers: [DeviceActivity] { devicesSnapshot.activity.filter { $0.kind == .file } }

    /// Adds a paired device, without the check that follows a real pairing.
    func addPairedDevice(
        _ id: UUID = UUID(),
        name: String = "Phone",
        host: String? = "192.0.2.1",
        key: SymmetricKey = SymmetricKey(size: .bits256)
    ) async throws {
        try await pairingCoordinator.pairedStore.addDevice(PairedDevice(id: id, name: name, host: host), key: key)
        await refreshPairedDevices()
    }
}

/// Waits for what the app does on its own, such as pinging a device back after a contact.
@MainActor
func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for _ in 0..<2_000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    #expect(condition(), sourceLocation: sourceLocation)
}

/// Keeps keys in memory, and can be locked the way a dismissed Touch ID prompt leaves the keychain.
final class TestPairKeyStorage: PairKeyStorage, @unchecked Sendable {
    struct Locked: Error {}

    private let lock = NSLock()
    private var keys: [UUID: SymmetricKey] = [:]
    private var isLocked = false
    private var isFull = false

    func setLocked(_ locked: Bool) { lock.withLock { isLocked = locked } }
    /// From now on no key can be stored.
    func setFull(_ full: Bool) { lock.withLock { isFull = full } }

    func storeKey(_ key: SymmetricKey, for deviceId: UUID) throws {
        try lock.withLock {
            if isFull { throw CocoaError(.fileWriteOutOfSpace) }
            keys[deviceId] = key
        }
    }

    func getKey(for deviceId: UUID) throws -> SymmetricKey? {
        try lock.withLock {
            if isLocked { throw Locked() }
            return keys[deviceId]
        }
    }

    func deleteKey(for deviceId: UUID) throws { lock.withLock { keys[deviceId] = nil } }

    var needsUnlock: Bool { lock.withLock { isLocked } }
    func unlock() throws { setLocked(false) }
}

/// A time that only moves when a test says so.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date()) { current = start }

    var now: Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current += seconds } }
}

/// Returns no text immediately. The real `OCRService` runs Vision, which can stall for
/// seconds to minutes while the Neural Engine model compiles, so AppModel tests that wait
/// for a capture to finish must not depend on it.
@MainActor
struct StubTextRecognizer: ScreenshotTextRecognizing {
    func recognizeText(in imageURL: URL) async throws -> [OCRTextBlock] { [] }
}

struct TestPeerTransport: PeerTransport {
    func send(_ data: Data, to peer: Peer, timeout: TimeInterval) async throws -> Data {
        Data()
    }
}

/// Always empty, and forgets what is written to it.
final class NoPasteboard: PasteboardClient {
    func currentChangeCount() -> Int { 0 }
    func readSnapshot() -> ClipboardSnapshot { ClipboardSnapshot(text: nil, imageData: nil) }
    func clearContents() {}
    func writeText(_ text: String) {}
    func writeImageData(_ data: Data) {}
}
