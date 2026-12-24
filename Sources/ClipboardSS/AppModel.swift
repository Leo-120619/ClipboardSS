import AppKit
import ClipboardCore
import Combine
import Security
import SwiftUI
import UniformTypeIdentifiers

/// Outcome of pinging paired devices: who answered a valid pong, and where.
struct LivenessReport: Equatable, Sendable {
    /// Devices that answered a valid pong, keyed to the host that answered.
    var verifiedHosts: [UUID: String] = [:]
    /// Devices that answered 426 and no valid pong.
    var upgradeRequired: Set<UUID> = []
    /// Devices that answered `400 stale` (clock out of sync) and no valid pong.
    var clockSkew: Set<UUID> = []
    /// Devices that answered that they have no pairing with this Mac, and no valid pong.
    var notPaired: Set<UUID> = []

    var onlineIds: Set<UUID> { Set(verifiedHosts.keys) }

    mutating func merge(_ other: LivenessReport) {
        verifiedHosts.merge(other.verifiedHosts) { current, _ in current }
        upgradeRequired.formUnion(other.upgradeRequired)
        upgradeRequired.subtract(verifiedHosts.keys)
        clockSkew.formUnion(other.clockSkew)
        clockSkew.subtract(verifiedHosts.keys)
        notPaired.formUnion(other.notPaired)
        notPaired.subtract(verifiedHosts.keys)
    }
}

/// How the last press of a clip's send button is going, shown on that clip for a moment.
enum ClipSendFeedback: Equatable {
    case sending
    case sent(String)
    case failed(String)
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var clips: [ClipItem]
    @Published var searchText = ""
    @Published var selectedFilter: ClipFilter = .all
    @Published var lastError: String?
    @Published var isCapturingScreenshot = false
    @Published var isSelectingScreenText = false
    @Published var screenshotReview: ScreenshotReview?
    @Published var editingImage: NSImage?
    @Published var editingClipID: UUID?
    @Published var showPreferences = false
    @Published var clipboardShortcut: KeyboardShortcut
    @Published var screenshotShortcut: KeyboardShortcut?
    @Published var screenTextShortcut: KeyboardShortcut?
    @Published private(set) var snippets: [TextSnippet]
    @Published var launchAtLoginEnabled: Bool
    @Published var showCoachMarks: Bool
    @Published var currentCoachMarkIndex = 0
    @Published var showDevices = false {
        didSet {
            // The page showed both; the main window need not repeat them.
            if oldValue, !showDevices {
                lastError = nil
                justPairedDevice = nil
            }
        }
    }
    @Published var joinInProgress = false
    /// Devices found by the last "Scan network" (subnet sweep), offered for pairing next to mDNS peers.
    @Published private(set) var sweptPeers: [Peer] = []
    @Published private(set) var scanInProgress = false
    @Published private(set) var pairedDevices: [PairedDevice] = []
    /// What the Devices page and the main window say about the paired devices and about what was
    /// exchanged with them. Rebuilt by `publishDevices()`.
    @Published private(set) var devicesSnapshot = DevicesSnapshot()
    /// The device that was paired a moment ago; the Devices page says so and clears it.
    @Published var justPairedDevice: PairedDevice?
    /// Which paired devices answer our pings, and which contact us.
    private var links = DeviceLinkTracker()
    /// What was sent and received lately; saved, so that it survives a restart.
    private var activity = DeviceActivityLog()
    private let activityURL: URL
    /// Paired devices that answered a ping with 426 (or, found only by a sweep, advertised an older
    /// `v` on `/v1/id`). A valid pong clears the flag.
    private var outdatedDeviceIds: Set<UUID> = []
    /// Paired devices whose last ping was refused as stale: their clock disagrees with ours.
    private var clockSkewDeviceIds: Set<UUID> = []
    /// Paired devices that answered the last ping by saying they have no pairing with this Mac.
    private var notPairedDeviceIds: Set<UUID> = []
    /// Devices the user is waiting for after "Check again" or "Resume".
    private var checkingDeviceIds: Set<UUID> = []
    /// Devices being pinged back because they contacted us while we could not reach them.
    private var probedDeviceIds: Set<UUID> = []
    /// A device is being looked for, or its answer is still to be taken in.
    var isCheckingDevices: Bool {
        isCheckingAllDevices || !checkingDeviceIds.isEmpty || !probedDeviceIds.isEmpty
    }
    private var isCheckingAllDevices = false
    /// Failed clip sends the user was told about, until one to that device goes through.
    private var reportedClipFailures: [UUID: ClipDeliveryOutcome] = [:]
    private var networkObservers: Set<AnyCancellable> = []
    /// The time, and the ways to reach and find a device; replaced in tests.
    var clock: () -> Date = Date.init
    var pingDevice: @Sendable (PairedDevice, String) async -> PingOutcome
    var findAddress: @Sendable (Peer) async -> String? = { await PeerBrowser.address(ofService: $0.host) }
    var sweepSubnet: @Sendable () async -> [Peer] = { await SubnetSweeper.sweep() }
    @Published var pendingSend: PendingSend? {
        // However the picker closes (button or sheet binding), offer any shares still waiting.
        didSet {
            if pendingSend == nil, oldValue != nil { processPendingShares() }
        }
    }

    let store: ClipStore
    let pairingCoordinator: PairingCoordinator
    let peerBrowser: PeerBrowser
    private let clipSender: ClipSender
    let clipServer: ClipServer
    private let fileSender: FileSender
    private let fileReceiver: FileReceiver
    /// Folder answer shared by the files of one multi-file share.
    private var receiveBatch = ReceiveBatchDestination()
    /// Receive-folder preference and folder picker; replaced in tests.
    var receiveModeProvider: () -> ReceiveSettings.Mode = { ReceiveSettings.mode }
    var chooseReceiveDirectory: () -> URL? = { ReceiveSettings.chooseDirectory() }
    /// True from the moment the user has to be asked for a folder until they answered. The files in
    /// `receivesAwaitingPrompt` wait for that answer.
    private var isAskingForFolder = false
    private var receivesAwaitingPrompt: [(transferId: String, url: URL)] = []
    /// Files being sent or waiting for it, by the id they have in `activity`.
    private var sendTokens: [String: CancellationToken] = [:]
    /// Those handed to `FileSender`, which ends them itself.
    private var sendsInFlight: Set<String> = []
    private var livenessTask: Task<Void, Never>?
    /// Where shared files are staged while they are being sent.
    let shareStagingDirectory: URL
    /// Holds one folder per share-extension drop until its files are handed to the sender.
    let shareOutboxDirectory: URL
    /// Share-extension drops waiting for a reachable, up-to-date device. A drop leaves the
    /// outbox only once its files are handed to `FileSender`.
    private(set) var pendingShares: [ShareInbox.PendingDrop] = []
    /// Staging folder per send, removed when that send finishes.
    private var stagingBySend: [String: URL] = [:]
    /// Files waiting for their turn, per device. Each device gets one send at a time (the
    /// receiver caps concurrent sessions per device, and Dart and Windows send serially too).
    private var sendQueues: [UUID: [QueuedFileSend]] = [:]
    /// Devices with a send in flight; its completion starts the next queued one.
    private var sendingDevices: Set<UUID> = []
    /// Outbox drops whose files sit in a send queue, by share key. A drop leaves the outbox
    /// once its last file is handed to `FileSender`.
    private var sharesInFlight: [String: ShareInFlight] = [:]
    private var hasCompletedLivenessPass = false
    nonisolated static let shareMaxAge: TimeInterval = 24 * 60 * 60
    nonisolated static let shareQueuedMessage =
        "No paired device is reachable. Shared files will be sent when one comes online."
    nonisolated static let devicesLockedMessage = "Paired devices are locked. Unlock them in Devices."
    private static let livenessInterval = Duration.seconds(5)
    nonisolated static let coachMarksCompletedDefaultsKey = "hasCompletedCoachMarks"
    nonisolated static let launchAtLoginDefaultsKey = "launchAtLoginEnabled"
    nonisolated static let coachMarkStepCount = CoachMarkStep.steps.count
    private let writer: ClipboardWriter
    private let screenshotCaptureService: any ScreenshotCapturing
    private let ocrService: any ScreenshotTextRecognizing
    private let screenTextCaptureService: any ScreenTextCapturing
    private let launchAtLogin: LaunchAtLoginControlling
    private let pasteboard: PasteboardClient
    private let clipboardMonitor: ClipboardMonitor?
    /// Why the last shortcut change was refused, shown in Preferences.
    @Published var shortcutMessage: String?
    /// Shortcuts the system refused to register (another app may own them).
    @Published var hotKeyRegistrationFailures: [KeyboardShortcut] = []
    var onClipboardShortcutChanged: ((KeyboardShortcut) -> Void)?
    var onScreenshotShortcutChanged: ((KeyboardShortcut?) -> Void)?
    var onScreenTextShortcutChanged: ((KeyboardShortcut?) -> Void)?
    var onSnippetsChanged: (([TextSnippet]) -> Void)?
    var onSnippetPasteRequested: ((String) -> Void)?
    private let snippetStore: TextSnippetStore
    var onPasteRequested: ((PasteRequest) -> Void)?
    var onPreferencesRequested: (() -> Void)?
    var onCloseRequested: (() -> Void)?
    var onScreenTextSelectionReady: ((ScreenTextCapture) -> Void)?
    var onReceivedFileCompleted: ((URL) -> Void)?
    /// Called once per clip queued for sending to paired devices.
    var onClipBroadcast: ((ClipItem) -> Void)?
    /// Called when the user is needed and the window may be closed: a device must be picked for
    /// shared files or none is reachable, or a pairing waits for the numbers to be compared.
    var onAttentionNeeded: (() -> Void)?

    init(
        store: ClipStore,
        writer: ClipboardWriter,
        screenshotCaptureService: any ScreenshotCapturing,
        ocrService: any ScreenshotTextRecognizing,
        screenTextCaptureService: any ScreenTextCapturing = ScreenTextCaptureService(),
        launchAtLogin: LaunchAtLoginControlling = LaunchAtLoginController(),
        pasteboard: PasteboardClient,
        snippetStore: TextSnippetStore = TextSnippetStore(),
        pairingCoordinator: PairingCoordinator,
        peerBrowser: PeerBrowser,
        clipSender: ClipSender,
        clipServer: ClipServer,
        fileSender: FileSender,
        fileReceiver: FileReceiver,
        clipboardMonitor: ClipboardMonitor? = nil
    ) {
        self.store = store
        self.clipboardMonitor = clipboardMonitor
        self.writer = writer
        self.screenshotCaptureService = screenshotCaptureService
        self.ocrService = ocrService
        self.screenTextCaptureService = screenTextCaptureService
        self.launchAtLogin = launchAtLogin
        self.pasteboard = pasteboard
        self.snippetStore = snippetStore
        self.snippets = snippetStore.load()
        self.pairingCoordinator = pairingCoordinator
        self.peerBrowser = peerBrowser
        self.clipSender = clipSender
        self.clipServer = clipServer
        self.fileSender = fileSender
        self.fileReceiver = fileReceiver
        self.clips = store.items
        self.shareStagingDirectory = store.storageDirectory.appendingPathComponent("ShareStaging", isDirectory: true)
        self.shareOutboxDirectory = store.storageDirectory.appendingPathComponent("ShareOutbox", isDirectory: true)
        self.activityURL = store.storageDirectory.appendingPathComponent("activity.json")
        let pairedStore = pairingCoordinator.pairedStore
        let localDeviceId = pairingCoordinator.identity.id
        self.pingDevice = { device, host in
            guard let key = try? await pairedStore.getKey(for: device.id) else { return .unverified }
            return await LivenessPing.ping(host: host, deviceId: device.id, localDeviceId: localDeviceId, pairKey: key) {
                try await SubnetSweeper.exchange($0, host: host, timeoutMs: 500)
            }
        }
        self.clipboardShortcut = .savedClipboardShortcut
        self.screenshotShortcut = .savedScreenshotShortcut
        self.screenTextShortcut = .savedScreenTextShortcut
        self.launchAtLoginEnabled = UserDefaults.standard.object(forKey: Self.launchAtLoginDefaultsKey)
            as? Bool ?? true
        let forceCoachMarks = ProcessInfo.processInfo.environment["CLIPBOARDSS_FORCE_COACH_MARKS"] == "1"
        self.showCoachMarks = forceCoachMarks || !UserDefaults.standard.bool(forKey: Self.coachMarksCompletedDefaultsKey)
        applyLaunchAtLoginPreference()
        if let saved = try? Data(contentsOf: activityURL) { activity.restore(from: saved, now: Date()) }
    }

    /// Starts the local clip server and peer discovery, and keeps `pairedDevices` and their
    /// connection state up to date.
    func startNetworking() {
        observeDevices()
        Task {
            // First, so that whatever arrives is known to come from a paired device.
            await refreshPairedDevices()
            clipServer.start()
            peerBrowser.start()
            startLivenessRefresh()
        }
    }

    /// Takes in what other devices do: they pair, check in, send clips, and come and go.
    func observeDevices() {
        pairingCoordinator.onDevicePaired = { [weak self] id in
            Task { @MainActor in await self?.notePaired(id) }
        }
        pairingCoordinator.onHostedPairingNotSaved = { [weak self] in
            self?.lastError = "The pairing could not be saved on this Mac. Show a new code and try again."
        }
        clipServer.onAuthenticatedContact = { [weak self] deviceId, remoteHost in
            Task { @MainActor in self?.noteAuthenticatedContact(from: deviceId, remoteHost: remoteHost) }
        }
        clipServer.onClipReceived = { [weak self] deviceId, type in
            Task { @MainActor in self?.noteClipReceived(from: deviceId, type: type) }
        }
        // A device that appears on the network is checked at once, not up to 5 seconds later.
        peerBrowser.$peers.dropFirst().removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in await self?.refreshDeviceLiveness() }
        }.store(in: &networkObservers)
        // The other device sends its number while the user is busy there, and this window may be closed.
        pairingCoordinator.$hostComparison.map { $0 != nil }.removeDuplicates().filter { $0 }.sink { [weak self] _ in
            self?.showDevices = true
            self?.onAttentionNeeded?()
        }.store(in: &networkObservers)
    }

    // MARK: - Devices

    /// The keys of the paired devices cannot be read until the user unlocks them.
    var devicesAreLocked: Bool { pairingCoordinator.pairedStore.needsUnlock }

    private func pairedDevice(_ id: UUID) -> PairedDevice? { pairedDevices.first { $0.id == id } }

    func refreshPairedDevices() async {
        pairedDevices = await pairingCoordinator.pairedStore.devices
        let ids = Set(pairedDevices.map(\.id))
        links.retain(ids)
        activity.retain(ids)
        outdatedDeviceIds.formIntersection(ids)
        clockSkewDeviceIds.formIntersection(ids)
        notPairedDeviceIds.formIntersection(ids)
        reportedClipFailures = reportedClipFailures.filter { ids.contains($0.key) }
        if let device = justPairedDevice, !ids.contains(device.id) { justPairedDevice = nil }
        publishDevices()
    }

    /// Brings `devicesSnapshot` up to date. Called after every change to what it shows, and with every
    /// regular check, because statuses also change by time alone.
    private func publishDevices() {
        let now = clock()
        links.refresh(now: now)
        let locked = devicesAreLocked
        let transfers = Dictionary(grouping: activity.active, by: \.deviceId)
        let devices = pairedDevices.map { device in
            let status = deviceStatus(device, locked: locked, now: now)
            var times = activity.times(for: device.id)
            // Only shown for an offline device; for any other it would mean a redraw with every ping.
            if status != .offline { times.lastSeenAt = nil }
            return DeviceSnapshot(
                device: device,
                status: status,
                connectedSince: links.connectedSince(device.id),
                times: times,
                transfers: transfers[device.id] ?? []
            )
        }
        let snapshot = DevicesSnapshot(devices: devices, activity: activity.entries)
        if snapshot != devicesSnapshot { devicesSnapshot = snapshot }
    }

    private func deviceStatus(_ device: PairedDevice, locked: Bool, now: Date) -> DeviceStatus {
        DeviceStatus.resolve(
            paused: !device.connected,
            locked: locked,
            needsUpdate: deviceNeedsUpdate(device.id),
            clockOutOfSync: clockSkewDeviceIds.contains(device.id),
            reachable: links.isReachable(device.id),
            heard: links.isHeard(device.id),
            checking: checkingDeviceIds.contains(device.id) || links.isSettling(device.id, now: now),
            notPaired: notPairedDeviceIds.contains(device.id)
        )
    }

    /// Checks the paired devices on its own cadence. Kept off the app's 0.75 s clipboard poll:
    /// network requests are far too expensive to run at that rate.
    private func startLivenessRefresh() {
        livenessTask?.cancel()
        livenessTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshDeviceLiveness()
                try? await Task.sleep(for: Self.livenessInterval)
            }
        }
    }

    /// Pings every paired device, all at once. Skipped while such a check is still running.
    func refreshDeviceLiveness() async {
        guard !isCheckingAllDevices else { return }
        isCheckingAllDevices = true
        defer { isCheckingAllDevices = false }
        let devices = pairedDevices
        let check = links.beginCheck()
        let report = await Self.computeLiveness(
            devices: devices,
            mdnsPeers: peerBrowser.peers,
            recentHosts: links.recentHosts(now: clock()),
            findAddress: findAddress,
            ping: pingDevice
        )
        await applyLiveness(report, checked: Set(devices.map(\.id)), check: check)
    }

    /// The only place a paired device becomes reachable, has its stored host changed, or is marked
    /// as outdated, and only from ping results: `/v1/id` and mDNS nominate hosts but never prove
    /// identity.
    /// - Parameters:
    ///   - checked: the devices `report` is about; nil means all of them.
    ///   - check: the number `links` gave this check when it began; nil for one that begins now.
    ///   - definite: a device that did not answer is unreachable at once, without a second try.
    func applyLiveness(
        _ report: LivenessReport,
        checked: Set<UUID>? = nil,
        check: Int? = nil,
        definite: Bool = false
    ) async {
        let check = check ?? links.beginCheck()
        let updates = Self.hostUpdates(devices: pairedDevices, report: report)
        for (id, host) in updates {
            do {
                try await pairingCoordinator.pairedStore.updateHost(id, host: host)
            } catch {
                lastError = "Could not save the device's address: \(error.localizedDescription)"
            }
        }
        if !updates.isEmpty { await refreshPairedDevices() }

        let now = clock()
        let before = links.reachableIds
        for id in pairedDevices.map(\.id) where checked?.contains(id) ?? true {
            let answered = report.verifiedHosts[id] != nil
            links.noteCheck(id, check: check, answered: answered, now: now, definite: definite)
            if answered { activity.noteSeen(id, at: now) }
            if links.isReachable(id) {
                outdatedDeviceIds.remove(id)
                clockSkewDeviceIds.remove(id)
                notPairedDeviceIds.remove(id)
                continue
            }
            if report.upgradeRequired.contains(id) { outdatedDeviceIds.insert(id) }
            clockSkewDeviceIds.set(id, report.clockSkew.contains(id))
            notPairedDeviceIds.set(id, report.notPaired.contains(id))
        }
        let after = links.reachableIds
        // So that "last seen" survives a restart.
        if !before.isSubset(of: after) { saveActivity() }
        publishDevices()

        // A device that can be reached again may be what queued shares are waiting for.
        if !after.isSubset(of: before) { processPendingShares() }
        // Once every device was checked, shares that still cannot go anywhere are reported.
        if !hasCompletedLivenessPass, pairedDevices.allSatisfy({ links.isChecked($0.id) }) {
            hasCompletedLivenessPass = true
            processPendingShares(reportUnreachable: true)
        }
    }

    /// Looks for one device now: "Check again", resuming it, or right after pairing.
    func checkDevice(_ id: UUID) async {
        guard let device = pairedDevice(id), device.connected, checkingDeviceIds.insert(id).inserted else { return }
        publishDevices()
        _ = await locate(device)
        checkingDeviceIds.remove(id)
        publishDevices()
    }

    /// Pings the device wherever it may be; failing that, sweeps the subnet for hosts claiming its id
    /// on `/v1/id` and pings those. Returns where it answered.
    private func locate(_ device: PairedDevice) async -> Peer? {
        let id = device.id
        let ping = pingDevice
        let check = links.beginCheck()
        var report = await Self.check(
            device,
            mdnsPeers: peerBrowser.peers,
            recentHost: links.recentHosts(now: clock())[id],
            findAddress: findAddress,
            ping: ping
        )
        // Without its key no device can prove itself, so there is nothing to look for.
        if report.verifiedHosts[id] == nil, !devicesAreLocked {
            let claimed = await sweepSubnet().filter { $0.id == id }
            // Also at an address tried before: it has just answered there, so only that ping was lost.
            report.merge(await Self.verify(device, hosts: claimed.map(\.host), ping: ping))
            // A v1 peer cannot answer a ping; its advertised version is the only signal.
            if report.verifiedHosts[id] == nil, claimed.contains(where: \.needsUpdate) {
                report.upgradeRequired.insert(id)
            }
        }
        await applyLiveness(report, checked: [id], check: check, definite: true)
        return report.verifiedHosts[id].map { Peer(id: id, name: device.name, host: $0, port: 51888) }
    }

    /// A paired device just proved itself to this Mac (a ping, a clip or a file request) from
    /// `remoteHost`. If we cannot reach it right now, ping it back at once: its address may have
    /// changed since the one we stored.
    func noteAuthenticatedContact(from deviceId: UUID, remoteHost: String) {
        let now = clock()
        // First: right after pairing it may be faster than our own list of devices.
        links.noteContact(from: deviceId, remoteHost: remoteHost, now: now)
        guard let device = pairedDevice(deviceId) else { return }
        activity.noteSeen(deviceId, at: now)
        publishDevices()

        guard !links.isReachable(deviceId), probedDeviceIds.insert(deviceId).inserted else { return }
        let check = links.beginCheck()
        let hosts = Self.candidateHosts(
            for: device,
            mdnsPeers: peerBrowser.peers,
            recentHost: links.recentHosts(now: now)[deviceId]
        )
        let ping = pingDevice
        Task {
            let report = await Self.verify(device, hosts: hosts, ping: ping)
            probedDeviceIds.remove(deviceId)
            // Only a pong changes anything; a miss leaves the regular check in charge.
            if report.verifiedHosts[deviceId] != nil {
                await applyLiveness(report, checked: [deviceId], check: check)
            }
        }
    }

    func noteClipReceived(from deviceId: UUID, type: ClipType) {
        guard let device = pairedDevice(deviceId) else { return }
        noteClip(type, device.id, device.name, .received, startedAt: clock(), status: .done)
        activityChanged()
    }

    private func noteClip(
        _ type: ClipType,
        _ deviceId: UUID,
        _ deviceName: String,
        _ direction: DeviceActivity.Direction,
        startedAt: Date,
        status: DeviceActivity.Status,
        detail: String? = nil
    ) {
        activity.add(DeviceActivity(
            id: UUID().uuidString.lowercased(),
            deviceId: deviceId,
            deviceName: deviceName,
            direction: direction,
            kind: type == .image ? .image : .text,
            startedAt: startedAt,
            finishedAt: clock(),
            status: status,
            detail: detail
        ))
    }

    private func activityChanged() {
        saveActivity()
        publishDevices()
    }

    /// Failing to save is not reported: it is only history.
    func saveActivity() {
        try? activity.encoded().write(to: activityURL, options: .atomic)
    }

    func clearActivity() {
        activity.clearFinished()
        activityChanged()
    }

    private func notePaired(_ id: UUID) async {
        links.forgetCheck(id)
        outdatedDeviceIds.remove(id)
        clockSkewDeviceIds.remove(id)
        notPairedDeviceIds.remove(id)
        reportedClipFailures[id] = nil
        await refreshPairedDevices()
        justPairedDevice = pairedDevice(id)
        await checkDevice(id)
    }

    func isDeviceOnline(_ id: UUID) -> Bool {
        links.isReachable(id)
    }

    /// True when the device advertises an older wire protocol: it is listed, but nothing is sent to it.
    func deviceNeedsUpdate(_ id: UUID) -> Bool {
        Self.deviceNeedsUpdate(
            id,
            mdnsPeers: peerBrowser.peers,
            outdatedDeviceIds: outdatedDeviceIds,
            verifiedOnlineIds: links.reachableIds
        )
    }

    /// An unauthenticated mDNS `v < 2` counts only for devices that have not proved v2 with
    /// a valid pong (`verifiedOnlineIds`), so a LAN impostor cannot block a live device.
    nonisolated static func deviceNeedsUpdate(
        _ id: UUID,
        mdnsPeers: [Peer],
        outdatedDeviceIds: Set<UUID>,
        verifiedOnlineIds: Set<UUID> = []
    ) -> Bool {
        outdatedDeviceIds.contains(id)
            || (!verifiedOnlineIds.contains(id) && mdnsPeers.contains { $0.id == id && $0.needsUpdate })
    }

    /// True when the device's last ping was refused as stale (clocks out of sync).
    func deviceClockSkewed(_ id: UUID) -> Bool {
        clockSkewDeviceIds.contains(id)
    }

    /// Why nothing can be sent to a device right now, and what to do about it.
    func unreachableMessage(for id: UUID) -> String {
        guard let device = pairedDevice(id) else { return "That device is no longer paired." }
        if !device.connected { return "\(device.name) is paused. Resume it to send." }
        if devicesAreLocked { return Self.devicesLockedMessage }
        if deviceNeedsUpdate(id) { return ProtocolMismatch.updateOtherDeviceMessage }
        if deviceClockSkewed(id) { return ProtocolMismatch.clockOutOfSyncMessage(deviceNames: [device.name]) }
        if notPairedDeviceIds.contains(id), let advice = DeviceStatus.needsPairing.advice(name: device.name) {
            return advice
        }
        return "Could not reach \(device.name). Open ClipboardSS on it, on the same Wi-Fi."
    }

    /// Pausing ends the device's transfers; resuming looks for it at once.
    func setDevicePaused(_ id: UUID, _ paused: Bool) async {
        do {
            try await pairingCoordinator.pairedStore.setConnected(id, !paused)
        } catch {
            lastError = error.localizedDescription
        }
        await refreshPairedDevices()
        if paused {
            await endTransfers(with: id)
        } else {
            await checkDevice(id)
        }
    }

    func unpairDevice(_ id: UUID) async {
        await endTransfers(with: id)
        do {
            try await pairingCoordinator.pairedStore.removeDevice(id: id)
            // Shares the user picked it for go with it; they were not meant for any other device.
            pendingShares.filter { $0.deviceId == id }.forEach(ShareInbox.remove)
            pendingShares.removeAll { $0.deviceId == id }
        } catch {
            lastError = error.localizedDescription
        }
        await refreshPairedDevices()
        // Its history goes with it.
        saveActivity()
    }

    /// Asks for Touch ID or the password, so that the paired devices' keys can be read.
    func unlockDevices() async {
        let store = pairingCoordinator.pairedStore
        do {
            // Blocks until the prompt is answered, so not on the main thread.
            try await Task.detached(priority: .userInitiated) { try store.unlock() }.value
        } catch PairKeychainError.status(errSecUserCanceled) {
            // Still locked, as the user wanted.
        } catch {
            lastError = error.localizedDescription
        }
        // Their failed checks only meant that the keys were locked.
        if !devicesAreLocked { pairedDevices.forEach { links.forgetCheck($0.id) } }
        publishDevices()
        await refreshDeviceLiveness()
    }

    nonisolated static func resolveVerifiedPeer(
        device: PairedDevice,
        online: Bool,
        mdnsPeers: [Peer],
        outdatedDeviceIds: Set<UUID> = []
    ) -> Peer? {
        guard device.connected, online else { return nil }
        // Never the mDNS-claimed address: only a pong moves the stored host.
        guard let host = device.host, !host.isEmpty else { return nil }
        return storedHostPeer(device, host: host, outdatedDeviceIds: outdatedDeviceIds)
    }

    /// A peer at the device's stored host (the last host that answered a valid pong),
    /// carrying an older protocol version when it is in `outdatedDeviceIds`.
    nonisolated static func storedHostPeer(_ device: PairedDevice, host: String, outdatedDeviceIds: Set<UUID>) -> Peer {
        Peer(
            id: device.id,
            name: device.name,
            host: host,
            port: 51888,
            protocolVersion: outdatedDeviceIds.contains(device.id) ? 1 : ClipEnvelope.currentVersion
        )
    }

    func requestDevices() {
        showDevices = true
    }

    var filteredClips: [ClipItem] {
        store.clips(matching: searchText, filter: selectedFilter)
    }

    var latestClip: ClipItem? {
        clips.first
    }

    var historyClips: [ClipItem] {
        historyClips(from: filteredClips)
    }

    /// `filtered` without the latest clip, which the view shows in its own section.
    func historyClips(from filtered: [ClipItem]) -> [ClipItem] {
        Array(filtered.dropFirst(filtered.first?.id == latestClip?.id ? 1 : 0))
    }

    /// Republishes the store's clips. Never broadcasts: deleting, expiring or
    /// re-ordering clips is not a new copy.
    func refresh() {
        let items = store.items
        guard items != clips else { return }
        clips = items
    }

    // MARK: - Sending clips

    /// Sends `clip` to every paired device that can be sent to, and records how each send ended as
    /// soon as it has.
    /// - Parameter onNews: called with what the user has to be told so far, whenever that grows.
    /// - Returns: The results, and what the user has to be told: failures that are news, or why the
    ///   clip could not be sent at all.
    func send(
        _ clip: ClipItem,
        automatic: Bool,
        onNews: @MainActor (String) -> Void = { _ in }
    ) async -> (deliveries: [ClipDelivery], notice: String?) {
        let targets = Self.composeSendTargets(
            mdnsPeers: peerBrowser.peers,
            pairedDevices: pairedDevices,
            outdatedDeviceIds: outdatedDeviceIds,
            verifiedOnlineIds: links.reachableIds
        )
        let startedAt = clock()
        var news: [ClipDelivery] = []
        do {
            let deliveries = try await clipSender.broadcast(clip: clip, to: targets) { delivery in
                guard noteDelivery(delivery, of: clip.type, startedAt: startedAt, automatic: automatic) else { return }
                news.append(delivery)
                onNews(ClipDelivery.message(news))
            }
            return (deliveries, news.isEmpty ? nil : ClipDelivery.message(news))
        } catch {
            return ([], error.localizedDescription)
        }
    }

    /// Records how sending a clip to one device ended.
    /// - Returns: Whether it is a failure that the user has not been told about yet.
    private func noteDelivery(_ delivery: ClipDelivery, of type: ClipType, startedAt: Date, automatic: Bool) -> Bool {
        let id = delivery.deviceId
        // Unpaired meanwhile: nothing is remembered about it any more.
        guard pairedDevice(id) != nil else { return false }
        links.refresh(now: clock())
        let failure = delivery.outcome.failureMessage
        var isNews = false
        if failure == nil {
            reportedClipFailures[id] = nil
        } else {
            // A device that is simply switched off is no news with every copy.
            if automatic, delivery.outcome == .unreachable, !links.isReachable(id), !links.isHeard(id) { return false }
            isNews = reportedClipFailures.updateValue(delivery.outcome, forKey: id) != delivery.outcome
        }
        noteClip(
            type,
            id,
            delivery.deviceName,
            .sent,
            startedAt: startedAt,
            status: failure == nil ? .done : .failed,
            detail: failure
        )
        activityChanged()
        return isNews
    }

    /// Sends a clip that was just captured locally (a genuine copy or a new
    /// screenshot) to paired devices.
    func broadcastCaptured(_ clip: ClipItem) {
        onClipBroadcast?(clip)
        Task {
            let result = await send(clip, automatic: true) { lastError = $0 }
            // Failures were reported as they came. Without any result the clip could not be sent at all.
            if result.deliveries.isEmpty, let notice = result.notice { lastError = notice }
        }
    }

    /// How the last press of each clip's send button is going.
    @Published private(set) var clipSendFeedback: [UUID: ClipSendFeedback] = [:]

    /// Sends an existing clip to the paired devices on request (the clip card's send button).
    func sendToDevices(_ clip: ClipItem) {
        guard clipSendFeedback[clip.id] != .sending else { return }
        clipSendFeedback[clip.id] = .sending
        Task {
            let feedback = await sendOnRequest(clip)
            clipSendFeedback[clip.id] = feedback
            if case let .failed(message) = feedback { lastError = message }
            try? await Task.sleep(for: .seconds(3))
            if clipSendFeedback[clip.id] == feedback { clipSendFeedback[clip.id] = nil }
        }
    }

    private func sendOnRequest(_ clip: ClipItem) async -> ClipSendFeedback {
        let (deliveries, notice) = await send(clip, automatic: false)
        guard !deliveries.isEmpty else {
            if let notice { return .failed(notice) }
            return .failed(pairedDevices.first(where: \.connected).map { unreachableMessage(for: $0.id) }
                ?? "There is no device to send to. Add or resume one in Devices.")
        }
        let message = ClipDelivery.message(deliveries)
        return deliveries.allSatisfy { $0.outcome == .delivered } ? .sent(message) : .failed(message)
    }

    // MARK: - Pairing

    @discardableResult
    func showPairingCode() -> String {
        pairingCoordinator.startHosting()
    }

    func stopHostingCode() {
        pairingCoordinator.stopHosting()
    }

    /// Devices the user can pick to pair with: those found by mDNS or the last sweep that are not
    /// paired yet and speak this protocol version.
    var pairingCandidates: [Peer] {
        let pairedIds = Set(pairedDevices.map(\.id))
        return Self.composeJoinCandidates(mdnsPeers: peerBrowser.peers, sweptPeers: sweptPeers)
            .filter { !pairedIds.contains($0.id) && !$0.needsUpdate }
    }

    /// Sweeps the local subnet for devices mDNS missed, so the user can pick one to pair with.
    func scanForDevices() {
        guard !scanInProgress else { return }
        scanInProgress = true
        Task {
            defer { scanInProgress = false }
            sweptPeers = await sweepSubnet()
        }
    }

    /// Starts pairing with the one device the user selected. On success both screens show a
    /// number; the user then calls `confirmJoin()` or `cancelJoin()`.
    func joinWithCode(_ code: String, peer: Peer) {
        guard code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            lastError = "Enter a 6-digit pairing code."
            return
        }

        joinInProgress = true
        lastError = nil

        Task {
            defer { joinInProgress = false }
            do {
                try await pairingCoordinator.startPairing(with: peer, code: code)
            } catch PairingError.cancelled {
                // The user cancelled here; nothing to report.
            } catch {
                lastError = Self.joinErrorMessage(error)
            }
        }
    }

    /// The user confirmed the numbers match on this device.
    func confirmJoin() {
        joinInProgress = true
        lastError = nil
        Task {
            defer { joinInProgress = false }
            do {
                try await pairingCoordinator.confirmPairing()
            } catch PairingError.cancelled {
                // The user cancelled here; nothing to report.
            } catch {
                lastError = Self.joinErrorMessage(error)
            }
        }
    }

    func cancelJoin() {
        pairingCoordinator.cancelPairing()
    }

    func confirmHostedPairing() {
        pairingCoordinator.confirmHostedPairing()
    }

    func cancelHostedPairing() {
        pairingCoordinator.cancelHostedPairing()
    }

    static func joinErrorMessage(_ error: Error) -> String {
        switch error {
        case PairingError.alreadyPaired: alreadyPairedMessage
        case PairingError.wrongDevice: "A different device answered. Scan again, then choose the device from the list."
        case PairingError.timedOut: "The other device did not confirm in time. Show a new code and try again."
        case PairingError.rejected: "The other device did not accept. Check the code, or show a new one, and try again."
        case PairingError.notSaved: "The pairing could not be saved on this Mac. Unpair it on the other device, then try again."
        default: "Could not reach that device. Make sure it is showing a code on the same Wi-Fi."
        }
    }

    /// The devices a clip is sent to: every paired one that is not paused, at its stored
    /// (ping-verified) host and never at an mDNS-claimed one.
    nonisolated static func composeSendTargets(
        mdnsPeers: [Peer],
        pairedDevices: [PairedDevice],
        outdatedDeviceIds: Set<UUID> = [],
        verifiedOnlineIds: Set<UUID> = []
    ) -> [Peer] {
        // An older mDNS `v` keeps a device from being sent to, unless a valid pong proved v2.
        let mdnsOutdated = Set(mdnsPeers.filter(\.needsUpdate).map(\.id)).subtracting(verifiedOnlineIds)
        let outdated = outdatedDeviceIds.union(mdnsOutdated)
        return pairedDevices.compactMap { device in
            guard device.connected, let host = device.host, !host.isEmpty else { return nil }
            return storedHostPeer(device, host: host, outdatedDeviceIds: outdated)
        }
    }

    /// Hosts to ping for a device: the address it last contacted us from (`recentHost`), its
    /// current mDNS address(es), then the stored one. A Bonjour listing without an address is
    /// left out; `check` looks that up when these fail.
    nonisolated static func candidateHosts(for device: PairedDevice, mdnsPeers: [Peer], recentHost: String? = nil) -> [String] {
        var hosts: [String] = []
        if let recentHost, !recentHost.isEmpty { hosts.append(recentHost) }
        let listed = mdnsPeers.filter { $0.id == device.id && !$0.isUnresolved }
        for host in listed.map(\.host) where !hosts.contains(host) {
            hosts.append(host)
        }
        if let host = device.host, !host.isEmpty, !hosts.contains(host) {
            hosts.append(host)
        }
        return hosts
    }

    /// Pings `hosts` in order and stops at the first valid pong.
    nonisolated static func verify(
        _ device: PairedDevice,
        hosts: [String],
        ping: @Sendable (PairedDevice, String) async -> PingOutcome
    ) async -> LivenessReport {
        var report = LivenessReport()
        for host in hosts {
            switch await ping(device, host) {
            case .alive:
                return LivenessReport(verifiedHosts: [device.id: host])
            case .upgradeRequired:
                report.upgradeRequired.insert(device.id)
            case .clockSkew:
                report.clockSkew.insert(device.id)
            case .notPaired:
                report.notPaired.insert(device.id)
            case .unverified:
                continue
            }
        }
        return report
    }

    /// Pings a device at every address it is known by, then at the one behind its Bonjour listing.
    nonisolated static func check(
        _ device: PairedDevice,
        mdnsPeers: [Peer],
        recentHost: String?,
        findAddress: @Sendable (Peer) async -> String?,
        ping: @Sendable (PairedDevice, String) async -> PingOutcome
    ) async -> LivenessReport {
        let hosts = candidateHosts(for: device, mdnsPeers: mdnsPeers, recentHost: recentHost)
        var report = await verify(device, hosts: hosts, ping: ping)
        if report.verifiedHosts.isEmpty,
           let listing = mdnsPeers.first(where: { $0.id == device.id && $0.isUnresolved }),
           let address = await findAddress(listing), !hosts.contains(address) {
            report.merge(await verify(device, hosts: [address], ping: ping))
        }
        return report
    }

    /// Resolves which paired devices are reachable right now, and where. mDNS and the
    /// stored address only nominate hosts; a device is online only at a host that answered
    /// a valid pong (see `LivenessPing`). Independent of `PairedDevice.connected`, which
    /// is a local pause switch rather than a statement about reachability.
    nonisolated static func computeLiveness(
        devices: [PairedDevice],
        mdnsPeers: [Peer],
        recentHosts: [UUID: String] = [:],
        findAddress: @escaping @Sendable (Peer) async -> String? = { _ in nil },
        ping: @escaping @Sendable (PairedDevice, String) async -> PingOutcome
    ) async -> LivenessReport {
        await withTaskGroup(of: LivenessReport.self) { group in
            for device in devices {
                let recentHost = recentHosts[device.id]
                group.addTask {
                    await check(device, mdnsPeers: mdnsPeers, recentHost: recentHost, findAddress: findAddress, ping: ping)
                }
            }
            var report = LivenessReport()
            for await partial in group { report.merge(partial) }
            return report
        }
    }

    /// Stored-host changes a report calls for: devices whose pong came from a host other
    /// than the one stored.
    nonisolated static func hostUpdates(devices: [PairedDevice], report: LivenessReport) -> [UUID: String] {
        var updates: [UUID: String] = [:]
        for device in devices {
            if let host = report.verifiedHosts[device.id], host != device.host {
                updates[device.id] = host
            }
        }
        return updates
    }

    nonisolated static func composeJoinCandidates(mdnsPeers: [Peer], sweptPeers: [Peer]) -> [Peer] {
        var seen: Set<UUID> = []
        var result: [Peer] = []
        for peer in mdnsPeers + sweptPeers {
            guard seen.insert(peer.id).inserted else { continue }
            result.append(peer)
        }
        return result
    }

    // MARK: - File transfer

    /// The paired device at its verified address; nil while it is paused or out of reach.
    func resolvePeer(for deviceId: UUID) -> Peer? {
        guard let device = pairedDevice(deviceId) else { return nil }
        return Self.resolveVerifiedPeer(
            device: device,
            online: isDeviceOnline(deviceId),
            mdnsPeers: peerBrowser.peers,
            outdatedDeviceIds: outdatedDeviceIds
        )
    }

    /// Sends files to a paired device, one after another and in order. A folder is zipped first and
    /// sent as `<name>.zip`.
    func sendFiles(_ urls: [URL], to deviceId: UUID) {
        guard let device = pairedDevice(deviceId), device.connected else {
            lastError = unreachableMessage(for: deviceId)
            return
        }
        for url in urls { enqueueFileSend(url: url, to: device) }
    }

    /// Builds an outbox drop from items the share extension handed over (copying files and
    /// zipping folders off the main thread), then queues it like any other share.
    func importSharedItems(_ items: [ShareHandoff.Item]) {
        let outbox = shareOutboxDirectory
        Task {
            let imported = await Task.detached { (try? ShareInbox.importItems(items, into: outbox)) != nil }.value
            guard imported else {
                lastError = "Couldn't read the shared item."
                onAttentionNeeded?()
                return
            }
            enqueueShares(ShareInbox.pendingDrops(in: outbox))
        }
    }

    /// One file waiting its turn in a device's send queue. A share file (`shareKey` set) is
    /// still in the outbox and is staged only when its turn comes.
    private struct QueuedFileSend {
        /// Names the file in the activity, and the transfer on both devices.
        let id: String
        let url: URL
        let shareKey: String?
    }

    /// An outbox drop with files queued, and how many of them are not yet handed off.
    private struct ShareInFlight {
        /// The drop as its manifest now reads: only the files still waiting in the queue.
        var drop: ShareInbox.PendingDrop
        var remaining: Int
    }

    /// Lists a file at once, because finding the device and reading the file take a while, and
    /// queues it for the device.
    private func enqueueFileSend(url: URL, to device: PairedDevice, shareKey: String? = nil) {
        let id = UUID().uuidString.lowercased()
        let isFolder = FolderArchiver.isDirectory(url)
        sendTokens[id] = CancellationToken()
        activity.add(DeviceActivity(
            id: id,
            deviceId: device.id,
            deviceName: device.name,
            direction: .sent,
            kind: .file,
            startedAt: clock(),
            fileName: SafeName.file(url.lastPathComponent + (isFolder ? ".zip" : "")),
            byteCount: isFolder ? nil : Self.fileSize(url)
        ))
        sendQueues[device.id, default: []].append(QueuedFileSend(id: id, url: url, shareKey: shareKey))
        publishDevices()
        pumpSendQueue(device.id)
    }

    private static func fileSize(_ url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    /// Starts the device's next queued send unless one is already in flight.
    private func pumpSendQueue(_ deviceId: UUID) {
        while !sendingDevices.contains(deviceId), let job = sendQueues[deviceId]?.first {
            sendQueues[deviceId]?.removeFirst()
            startQueuedSend(job, to: deviceId)
        }
    }

    /// Starts one queued send, unless it cannot be read or its device is away.
    private func startQueuedSend(_ job: QueuedFileSend, to deviceId: UUID) {
        guard let token = sendTokens[job.id], let device = pairedDevice(deviceId) else {
            endSend(job.id, .cancelled)
            leaveShare(job)
            return
        }
        guard let key = job.shareKey else {
            run(deviceId) { await self.sendPlainFile(job, to: device, token: token) }
            return
        }
        guard !deviceNeedsUpdate(deviceId), let peer = resolvePeer(for: deviceId) else {
            // The unsent files go back to the outbox, so the drop is not lost.
            lastError = unreachableMessage(for: deviceId)
            returnShareToOutbox(key, of: deviceId, with: job)
            return
        }
        // Drop the file from the manifest before moving it: a crash in between must not
        // leave a manifest naming a missing file, which would reject the whole drop.
        retainUnsentShareFiles(key, leaving: job.url)
        let staged = stageSharedFile(job.url)
        shareFileHandedOff(key)
        guard let staged else {
            failSend(job.id, to: device.name, reason: FileSendError.fileUnreadable.localizedDescription)
            return
        }
        stagingBySend[job.id] = staged.deletingLastPathComponent()
        run(deviceId) { await self.transfer(staged, id: job.id, to: peer, token: token) }
    }

    /// Runs one send at a time per device, then starts the next.
    private func run(_ deviceId: UUID, _ send: @escaping @MainActor () async -> Void) {
        sendingDevices.insert(deviceId)
        Task {
            await send()
            sendingDevices.remove(deviceId)
            pumpSendQueue(deviceId)
        }
    }

    /// Finds the device, zips a folder, then sends.
    private func sendPlainFile(_ job: QueuedFileSend, to device: PairedDevice, token: CancellationToken) async {
        guard let peer = await locate(device) else {
            let reason = unreachableMessage(for: device.id)
            // The other files waiting for it would each search the network again.
            let waiting = (sendQueues[device.id] ?? []).filter { $0.shareKey == nil }
            sendQueues[device.id]?.removeAll { $0.shareKey == nil }
            for send in [job] + waiting { failSend(send.id, to: device.name, reason: reason) }
            return
        }
        var url = job.url
        if FolderArchiver.isDirectory(url), !token.isCancelled {
            let folder = url
            let staging = shareStagingDirectory.appendingPathComponent(job.id, isDirectory: true)
            stagingBySend[job.id] = staging
            let archiver = FolderArchiver()
            token.onCancel { archiver.cancel() }
            let archive = await Task.detached { try? archiver.zip(folder, into: staging) }.value
            if let archive {
                let size = Self.fileSize(archive)
                if activity.update(job.id, { $0.byteCount = size }) { publishDevices() }
                url = archive
            } else if !token.isCancelled {
                failSend(job.id, to: device.name, reason: "The folder could not be read.")
                return
            }
        }
        guard !token.isCancelled else {
            endSend(job.id, .cancelled)
            return
        }
        await transfer(url, id: job.id, to: peer, token: token)
    }

    private func transfer(_ url: URL, id: String, to peer: Peer, token: CancellationToken) async {
        sendsInFlight.insert(id)
        do {
            let outcome = try await fileSender.sendFile(
                at: url,
                to: peer,
                mimeType: Self.mimeType(for: url),
                transferId: id,
                progress: { [weak self] progress in
                    Task { @MainActor in self?.showProgress(id, progress) }
                },
                isCancelled: { token.isCancelled }
            )
            switch outcome {
            case .delivered: endSend(id, .done)
            case .unconfirmed: endSend(id, .unconfirmed, detail: DeviceActivity.unconfirmedMessage)
            }
        } catch let error as FileSendError where error.isCancellation {
            endSend(id, .cancelled, detail: error == .cancelled ? nil : error.localizedDescription)
        } catch where token.isCancelled {
            // Once cancelled here, it does not matter what else went wrong.
            endSend(id, .cancelled)
        } catch {
            failSend(id, to: peer.name, reason: FileTransferFailure.sending(error, deviceName: peer.name))
        }
    }

    private func failSend(_ id: String, to deviceName: String, reason: String) {
        if endSend(id, .failed, detail: reason) { lastError = "Not sent to \(deviceName). \(reason)" }
    }

    /// The send itself is over: its token, its copy of the file and its entry, all in one step.
    /// - Returns: Whether its entry was still running. It is not when the user had cancelled it.
    @discardableResult
    private func endSend(_ id: String, _ status: DeviceActivity.Status, detail: String? = nil) -> Bool {
        sendTokens[id] = nil
        sendsInFlight.remove(id)
        if let staging = stagingBySend.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: staging)
        }
        return finishEntry(id, status, detail: detail)
    }

    /// Ends a running entry of the activity; false when there was none.
    @discardableResult
    private func finishEntry(_ id: String, _ status: DeviceActivity.Status, detail: String? = nil, savedURL: URL? = nil) -> Bool {
        let finishedAt = clock()
        let wasRunning = activity.update(id) { entry in
            entry.status = status
            entry.finishedAt = finishedAt
            entry.detail = detail
            entry.savedURL = savedURL
        }
        if wasRunning { activityChanged() }
        return wasRunning
    }

    private func showProgress(_ id: String, _ progress: Double) {
        if activity.update(id, { $0.progress = max($0.progress, progress) }) { publishDevices() }
    }

    /// Puts what is left of an outbox drop back among the waiting ones, as if it had not been queued.
    private func returnShareToOutbox(_ key: String, of deviceId: UUID, with job: QueuedFileSend? = nil) {
        guard let inFlight = sharesInFlight.removeValue(forKey: key) else { return }
        let jobs = [job].compactMap { $0 } + (sendQueues[deviceId] ?? []).filter { $0.shareKey == key }
        sendQueues[deviceId]?.removeAll { $0.shareKey == key }
        for job in jobs {
            sendTokens[job.id] = nil
            activity.withdraw(job.id)
        }

        var drop = inFlight.drop
        if jobs.count != drop.fileURLs.count {
            drop.fileURLs = jobs.map(\.url)
            ShareInbox.save(drop)
        }
        pendingShares.append(drop)
        publishDevices()
    }

    /// A queued file will not be sent: takes it off its outbox drop, if it came from one.
    private func leaveShare(_ job: QueuedFileSend) {
        guard let key = job.shareKey else { return }
        retainUnsentShareFiles(key, leaving: job.url)
        shareFileHandedOff(key)
    }

    /// A file of a queued drop left the queue (staged or cancelled): rewrites the drop's
    /// manifest to list only its files still waiting, so a relaunch re-sends just those. After
    /// the last file the folder is removed by `shareFileHandedOff`, so no empty manifest is written.
    private func retainUnsentShareFiles(_ key: String, leaving url: URL) {
        guard var inFlight = sharesInFlight[key] else { return }
        let unsent = inFlight.drop.fileURLs.filter { $0 != url }
        guard !unsent.isEmpty, unsent.count != inFlight.drop.fileURLs.count else { return }
        inFlight.drop.fileURLs = unsent
        ShareInbox.save(inFlight.drop)
        sharesInFlight[key] = inFlight
    }

    /// One file of a queued drop left the queue; the drop leaves the outbox after its last.
    private func shareFileHandedOff(_ key: String) {
        guard var inFlight = sharesInFlight[key] else { return }
        inFlight.remaining -= 1
        if inFlight.remaining > 0 {
            sharesInFlight[key] = inFlight
        } else {
            sharesInFlight[key] = nil
            ShareInbox.remove(inFlight.drop)
        }
    }

    /// Stops a file in either direction: a waiting one now, one on its way at its next chunk.
    func cancelTransfer(id: String) {
        guard let entry = activity.find(id), entry.isActive else { return }
        guard entry.isSent else {
            Task {
                // The receiver decides: the file may have been completed at this very moment.
                await fileReceiver.stopReceiving(transferId: id)
                finishEntry(id, .cancelled)
            }
            return
        }
        if let index = sendQueues[entry.deviceId]?.firstIndex(where: { $0.id == id }),
           let job = sendQueues[entry.deviceId]?.remove(at: index) {
            endSend(id, .cancelled)
            leaveShare(job)
            return
        }
        sendTokens[id]?.cancel()
        // While the device is still being looked for, that can take seconds.
        if !sendsInFlight.contains(id) { finishEntry(id, .cancelled) }
    }

    /// A device was paused or is being unpaired: stops its files in both directions. Shared files
    /// that have not left yet go back to the outbox.
    private func endTransfers(with deviceId: UUID) async {
        let shares = Set((sendQueues[deviceId] ?? []).compactMap(\.shareKey))
        for key in shares { returnShareToOutbox(key, of: deviceId) }
        for entry in activity.active where entry.deviceId == deviceId && entry.isSent {
            cancelTransfer(id: entry.id)
        }
        await fileReceiver.stopReceiving(from: deviceId)
    }

    /// Routes dropped files and folders: straight to the only paired or reachable device, or to the
    /// one the user picks when several are reachable.
    func handleDroppedFiles(_ files: [URL]) {
        guard !files.isEmpty else { return }

        // The only paired device is looked for again, even if it was out of reach a moment ago.
        let targets = pairedDevices.count == 1 ? pairedDevices : reachablePairedDevices
        switch targets.count {
        case 1:
            sendFiles(files, to: targets[0].id)
        case 0 where pairedDevices.isEmpty:
            lastError = "Add a device in Devices first, then drop the file again."
        case 0 where devicesAreLocked:
            lastError = Self.devicesLockedMessage
        case 0:
            lastError = "None of your devices could be reached. Open ClipboardSS on one, then drop the file again."
        default:
            pendingSend = PendingSend(files: files)
        }
    }

    func completePendingSend(to deviceId: UUID) {
        guard let pending = pendingSend else { return }
        if pending.isShare {
            let shown = Set(pending.shareDrops)
            // Noted in the drops first: if the device cannot take them now they wait for it, even through a
            // restart, and never go to another one.
            for index in pendingShares.indices where shown.contains(Self.shareKey(pendingShares[index])) {
                pendingShares[index].deviceId = deviceId
                ShareInbox.save(pendingShares[index])
            }
            sendPendingShares(to: deviceId, only: shown)
        } else {
            sendFiles(pending.files, to: deviceId)
        }
        pendingSend = nil
    }

    /// Dismisses the device picker. Cancelling a share discards the drops it showed: the user
    /// chose not to send them. Drops that arrived while it was open are offered next.
    func cancelPendingSend() {
        if let pending = pendingSend, pending.isShare {
            let shown = Set(pending.shareDrops)
            let discarded = pendingShares.filter { shown.contains(Self.shareKey($0)) }
            discarded.forEach(ShareInbox.remove)
            pendingShares.removeAll { shown.contains(Self.shareKey($0)) }
        }
        pendingSend = nil
    }

    /// Identity of an outbox drop: its folder name, unique within the one outbox. Full paths
    /// are unreliable keys because listings may spell `/var` as `/private/var`.
    nonisolated static func shareKey(_ directory: URL) -> String {
        directory.lastPathComponent
    }

    private nonisolated static func shareKey(_ drop: ShareInbox.PendingDrop) -> String {
        shareKey(drop.directory)
    }

    /// Queues complete drops from the share extension. Drops already queued are ignored, so
    /// callers can pass the whole outbox on every poll.
    func enqueueShares(_ drops: [ShareInbox.PendingDrop], now: Date = Date()) {
        let known = Set(pendingShares.map(Self.shareKey)).union(sharesInFlight.keys)
        let fresh = drops.filter { !known.contains(Self.shareKey($0)) }
        guard !fresh.isEmpty else { return }
        pendingShares.append(contentsOf: fresh)
        processPendingShares(now: now, reportUnreachable: hasCompletedLivenessPass)
    }

    /// Sends queued shares when exactly one reachable, up-to-date device exists, asks which
    /// device when several do, and otherwise leaves them queued. Drops the user picked a device
    /// for go only to that device.
    func processPendingShares(now: Date = Date(), reportUnreachable: Bool = false) {
        discardExpiredShares(now: now)
        guard !pendingShares.isEmpty, pendingSend == nil else { return }

        let reachable = pairedDevices.filter { resolvePeer(for: $0.id) != nil }
        let targets = reachable.filter { !deviceNeedsUpdate($0.id) }
        let targetIds = Set(targets.map(\.id))

        for deviceId in Set(pendingShares.compactMap(\.deviceId)).intersection(targetIds) {
            sendPendingShares(to: deviceId, only: Set(pendingShares.filter { $0.deviceId == deviceId }.map(Self.shareKey)))
        }
        let free = pendingShares.filter { $0.deviceId == nil }
        guard !free.isEmpty else {
            if reportUnreachable, let picked = pendingShares.first?.deviceId {
                lastError = unreachableMessage(for: picked)
                onAttentionNeeded?()
            }
            return
        }

        switch targets.count {
        case 0:
            guard reportUnreachable else { return }
            lastError = noShareTargetMessage(reachable: reachable)
            onAttentionNeeded?()
        case 1:
            sendPendingShares(to: targets[0].id, only: Set(free.map(Self.shareKey)))
        default:
            pendingSend = PendingSend(
                files: free.flatMap(\.fileURLs),
                shareDrops: free.map(Self.shareKey)
            )
            onAttentionNeeded?()
        }
    }

    /// Why queued shares cannot go anywhere: an outdated device, a paired device whose clock
    /// is out of sync, or nothing reachable at all.
    private func noShareTargetMessage(reachable: [PairedDevice]) -> String {
        if devicesAreLocked { return Self.devicesLockedMessage }
        let paired = pairedDevices.filter(\.connected)
        if !reachable.isEmpty || paired.contains(where: { deviceNeedsUpdate($0.id) }) {
            return ProtocolMismatch.updateOtherDeviceMessage
        }
        if let skewed = paired.first(where: { deviceClockSkewed($0.id) }) {
            return unreachableMessage(for: skewed.id)
        }
        return Self.shareQueuedMessage
    }

    private func discardExpiredShares(now: Date) {
        let expired = pendingShares.filter { now.timeIntervalSince($0.createdAt) > Self.shareMaxAge }
        guard !expired.isEmpty else { return }
        expired.forEach(ShareInbox.remove)
        let expiredDirs = Set(expired.map(Self.shareKey))
        pendingShares.removeAll { expiredDirs.contains(Self.shareKey($0)) }
    }

    /// Queues the shares in `keys` on the device's send queue; each file is staged when its turn
    /// comes, and each outbox drop is removed only after its last file is handed to `FileSender`.
    /// They stay where they are while the device is unreachable or outdated.
    private func sendPendingShares(to deviceId: UUID, only keys: Set<String>) {
        guard let device = pairedDevice(deviceId), resolvePeer(for: deviceId) != nil, !deviceNeedsUpdate(deviceId) else {
            lastError = unreachableMessage(for: deviceId)
            return
        }
        let shares = pendingShares.filter { keys.contains(Self.shareKey($0)) }
        pendingShares.removeAll { keys.contains(Self.shareKey($0)) }
        for share in shares {
            let key = Self.shareKey(share)
            sharesInFlight[key] = ShareInFlight(drop: share, remaining: share.fileURLs.count)
            for source in share.fileURLs {
                enqueueFileSend(url: source, to: device, shareKey: key)
            }
        }
    }

    /// Moves (or copies) a shared file into its own `ShareStaging/<uuid>/` folder.
    private func stageSharedFile(_ source: URL) -> URL? {
        // Re-checked at use: the file may have been swapped for a symlink since it was listed.
        guard ShareInbox.isRegularFile(source) else { return nil }
        let destDir = shareStagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dest = destDir.appendingPathComponent(source.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            do {
                try FileManager.default.moveItem(at: source, to: dest)
            } catch {
                try FileManager.default.copyItem(at: source, to: dest)
            }
            return dest
        } catch {
            try? FileManager.default.removeItem(at: destDir)
            return nil
        }
    }

    var reachablePairedDevices: [PairedDevice] {
        pairedDevices.filter { resolvePeer(for: $0.id) != nil }
    }

    /// Applies an event emitted by the `FileReceiver` (already hopped to the main actor).
    func handleReceiveEvent(_ event: FileTransferReceiveEvent) {
        switch event {
        case let .started(transferId, fileName, fileSize, sourceDeviceId):
            // A repeated offer does not start it again.
            guard let device = pairedDevice(sourceDeviceId), activity.find(transferId)?.isActive != true else { return }
            activity.add(DeviceActivity(
                id: transferId,
                deviceId: device.id,
                deviceName: device.name,
                direction: .received,
                kind: .file,
                startedAt: clock(),
                fileName: fileName,
                byteCount: fileSize
            ))
            publishDevices()
        case let .progress(transferId, received, total):
            if total > 0 { showProgress(transferId, Double(received) / Double(total)) }
        case let .completed(transferId, url):
            if finishEntry(transferId, .done, savedURL: url) { postProcessReceivedFile(transferId, at: url) }
        case let .failed(transferId, reason):
            finishEntry(transferId, .failed, detail: reason.message)
        case let .cancelled(transferId):
            finishEntry(transferId, .cancelled)
        }
    }

    func revealInFinder(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            lastError = "The file is no longer there."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Applies the receive-folder preference to a finished file, then notifies. If the user has to be
    /// asked for the folder first, the file waits for the answer, with all that finish meanwhile.
    private func postProcessReceivedFile(_ transferId: String, at url: URL) {
        if !isAskingForFolder {
            // The files of one share get one answer.
            let known: ReceiveBatchDestination.Decision? = receiveModeProvider() == .defaultFolder
                ? .declined
                : receiveBatch.decision(now: Date())
            if let known {
                finishReceive([(transferId, url)], known)
                return
            }
            isAskingForFolder = true
            Self.showDialog { [weak self] in self?.askForFolder() }
        }
        receivesAwaitingPrompt.append((transferId, url))
    }

    /// Puts the files where the user wants them, then notifies. One after another, because two of them may
    /// end up with the same name.
    private func finishReceive(_ files: [(transferId: String, url: URL)], _ decision: ReceiveBatchDestination.Decision) {
        switch decision {
        case let .folder(folder):
            Task {
                for file in files {
                    onReceivedFileCompleted?(await moveReceivedFile(file.transferId, from: file.url, to: folder))
                }
            }
        case .declined:
            for file in files { onReceivedFileCompleted?(file.url) }
        }
    }

    /// Asks where the waiting files go, and puts them there.
    private func askForFolder() {
        let answer: ReceiveBatchDestination.Decision = switch receiveModeProvider() {
        case .unset: askForReceivePreference()
        case .askEveryTime: chooseFolder()
        case .defaultFolder: .declined
        }
        // Timed from when the dialog closes, not from when it opened.
        receiveBatch.record(answer, now: Date())
        isAskingForFolder = false
        let waiting = receivesAwaitingPrompt
        receivesAwaitingPrompt = []
        finishReceive(waiting, answer)
    }

    private func chooseFolder() -> ReceiveBatchDestination.Decision {
        chooseReceiveDirectory().map { .folder($0) } ?? .declined
    }

    /// Runs `dialog`, which returns only when the user has answered, from the run loop, and not on top of
    /// another dialog. A job of the main queue, such as a task on the main actor, must not do that: until
    /// it returns no other job runs, so nothing could be copied, received or paired meanwhile.
    private static func showDialog(_ dialog: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { dialog() } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func askForReceivePreference() -> ReceiveBatchDestination.Decision {
        let alert = NSAlert()
        alert.messageText = "Where should received files be saved?"
        alert.informativeText = "They are currently saved to \(ReceiveSettings.resolvedDirectory().path)."
        alert.addButton(withTitle: "Keep saving here")
        alert.addButton(withTitle: "Choose a folder…")
        alert.addButton(withTitle: "Ask every time")
        switch alert.runModal() {
        case .alertSecondButtonReturn:
            let answer = chooseFolder()
            if case let .folder(folder) = answer {
                ReceiveSettings.path = folder.path
                ReceiveSettings.mode = .defaultFolder
            }
            return answer
        case .alertThirdButtonReturn:
            ReceiveSettings.mode = .askEveryTime
            return chooseFolder()
        default:
            ReceiveSettings.mode = .defaultFolder
            return .declined
        }
    }

    /// Moves a received file into `folder`, renaming it if the name is already taken there.
    /// Returns where it is now.
    private func moveReceivedFile(_ transferId: String, from source: URL, to folder: URL) async -> URL {
        guard source.deletingLastPathComponent().standardizedFileURL != folder.standardizedFileURL else { return source }
        do {
            // To another drive, a large file takes a while.
            let destination = try await Task.detached {
                let destination = FileReceiver.uniqueDestination(directory: folder, fileName: source.lastPathComponent)
                try FileManager.default.moveItem(at: source, to: destination)
                return destination
            }.value
            activity.setSavedURL(transferId, destination)
            activityChanged()
            return destination
        } catch {
            lastError = error.localizedDescription
            return source
        }
    }

    /// Periodically reaps idle receiver sessions; wired to the app's poll timer.
    func collectTransferGarbage() {
        Task { await fileReceiver.garbageCollect() }
    }

    static func mimeType(for url: URL) -> String {
        if let type = UTType(filenameExtension: url.pathExtension), let mime = type.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    static let alreadyPairedMessage = "Remove the existing pairing on the other device first"

    func cleanupExpiredClips() throws {
        try store.cleanupExpiredClips()
    }

    func copy(_ clip: ClipItem) {
        do {
            try writer.copy(clip)
            clipboardMonitor?.ignoreCurrentChange()
            refresh()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func paste(_ clip: ClipItem, mode: PasteRequest) {
        do {
            try writer.copy(clip)
            clipboardMonitor?.ignoreCurrentChange()
            refresh()
            onPasteRequested?(mode)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func handleClipSingleClick(_ clip: ClipItem) {
        paste(clip, mode: .keepClipboardOpenAfterPaste)
    }

    func handleClipDoubleClick(_ clip: ClipItem) {
        paste(clip, mode: .closeClipboardAfterPaste)
    }

    func copyText(_ text: String) {
        pasteboard.clearContents()
        pasteboard.writeText(text)
    }

    func togglePinned(_ clip: ClipItem) {
        do {
            try store.setPinned(clip.id, !clip.isPinned)
            refresh()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func delete(_ clip: ClipItem) {
        do {
            try store.delete(clip.id)
            refresh()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func captureScreenshot() {
        guard !isCapturingScreenshot else { return }
        isCapturingScreenshot = true
        lastError = nil

        Task {
            do {
                let tempURL = try await screenshotCaptureService.captureRegion()
                let imageData = try Self.consumeTemporaryFile(at: tempURL)
                let clip = try store.addImageData(imageData, fileExtension: "png", previewText: "Screenshot")
                broadcastCaptured(clip)
                refresh()
                // OCR and the review read the stored copy; the temp PNG is already gone.
                let imageURL = clip.resolvedImageURL(baseDirectory: store.storageDirectory)
                let blocks = try await ocrService.recognizeText(in: imageURL)
                screenshotReview = ScreenshotReview(imageURL: imageURL, selection: OCRSelectionState(blocks: blocks))
            } catch {
                lastError = error.localizedDescription
            }

            isCapturingScreenshot = false
        }
    }

    /// Reads a capture's temporary file and deletes it, whether or not the read succeeds.
    private static func consumeTemporaryFile(at url: URL) throws -> Data {
        defer { try? FileManager.default.removeItem(at: url) }
        return try Data(contentsOf: url)
    }

    func startScreenTextSelection() {
        guard !isSelectingScreenText else { return }
        isSelectingScreenText = true
        lastError = nil

        Task {
            do {
                let capture = try await screenTextCaptureService.captureAllDisplays()
                onScreenTextSelectionReady?(capture)
            } catch {
                lastError = error.localizedDescription
            }

            isSelectingScreenText = false
        }
    }

    func setClipboardShortcut(_ shortcut: KeyboardShortcut) {
        guard acceptShortcut(shortcut, for: .clipboard) else { return }
        clipboardShortcut = shortcut
        onClipboardShortcutChanged?(shortcut)
    }

    func setScreenshotShortcut(_ shortcut: KeyboardShortcut?) {
        guard acceptShortcut(shortcut, for: .screenshot) else { return }
        screenshotShortcut = shortcut
        onScreenshotShortcutChanged?(shortcut)
    }

    func setScreenTextShortcut(_ shortcut: KeyboardShortcut?) {
        guard acceptShortcut(shortcut, for: .screenText) else { return }
        screenTextShortcut = shortcut
        onScreenTextShortcutChanged?(shortcut)
    }

    private enum BuiltInShortcut { case clipboard, screenshot, screenText }

    /// Checks a new built-in shortcut against Command-V, the other built-ins and the
    /// snippets. Sets `shortcutMessage` to the reason when it is refused.
    private func acceptShortcut(_ shortcut: KeyboardShortcut?, for slot: BuiltInShortcut) -> Bool {
        guard let shortcut else {
            shortcutMessage = nil
            return true
        }
        let name = shortcut.displayName
        let taken: [(BuiltInShortcut, KeyboardShortcut?, String)] = [
            (.clipboard, clipboardShortcut, "opens the clipboard window"),
            (.screenshot, screenshotShortcut, "is the screenshot shortcut"),
            (.screenText, screenTextShortcut, "is the screen text shortcut"),
        ]
        var conflict: String?
        if shortcut.isReservedSystemShortcut {
            conflict = "\(name) is the system Paste shortcut. Choose a different shortcut."
        } else if let other = taken.first(where: { $0.0 != slot && $0.1 == shortcut }) {
            conflict = "\(name) already \(other.2). Choose a different shortcut."
        } else if let snippet = snippets.first(where: { $0.shortcut == shortcut }) {
            let snippetName = snippet.name.isEmpty ? "a snippet" : "the snippet “\(snippet.name)”"
            conflict = "\(name) is already used by \(snippetName). Choose a different shortcut."
        }
        shortcutMessage = conflict
        return conflict == nil
    }

    func addSnippet() {
        snippets.append(TextSnippet())
        saveSnippets()
    }

    func updateSnippet(_ snippet: TextSnippet) {
        guard let index = snippets.firstIndex(where: { $0.id == snippet.id }) else { return }
        var snippet = snippet
        let previousShortcut = snippets[index].shortcut
        if let shortcut = snippet.shortcut, shortcut != previousShortcut,
           let conflict = snippetShortcutConflict(shortcut, excluding: snippet.id) {
            lastError = conflict
            snippet.shortcut = previousShortcut
        }
        snippets[index] = snippet
        saveSnippets()
    }

    /// Explains why `shortcut` cannot be given to the snippet with `id`, or nil
    /// if it is free. Built-in shortcuts and other snippets' shortcuts are taken.
    func snippetShortcutConflict(_ shortcut: KeyboardShortcut, excluding id: UUID) -> String? {
        let name = shortcut.displayName
        if shortcut.isReservedSystemShortcut {
            return "\(name) is the system Paste shortcut. Choose a different shortcut."
        }
        if shortcut == clipboardShortcut {
            return "\(name) already opens the clipboard window. Choose a different shortcut."
        }
        if shortcut == screenshotShortcut {
            return "\(name) is already the screenshot shortcut. Choose a different shortcut."
        }
        if shortcut == screenTextShortcut {
            return "\(name) is already the screen text shortcut. Choose a different shortcut."
        }
        if let other = snippets.first(where: { $0.id != id && $0.shortcut == shortcut }) {
            let otherName = other.name.isEmpty ? "another snippet" : "the snippet “\(other.name)”"
            return "\(name) is already used by \(otherName). Choose a different shortcut."
        }
        return nil
    }

    func deleteSnippet(_ id: UUID) {
        snippets.removeAll { $0.id == id }
        saveSnippets()
    }

    /// Returns false when the paste could not be performed and `lastError`
    /// explains why, so the caller can bring the window forward to show it.
    @discardableResult
    func pasteSnippet(_ id: UUID) -> Bool {
        guard let snippet = snippets.first(where: { $0.id == id }), !snippet.text.isEmpty else { return true }
        guard AppPermission.accessibility.isGranted else {
            lastError = AppPermission.accessibility.deniedMessage
            return false
        }
        onSnippetPasteRequested?(snippet.text)
        return true
    }

    private func saveSnippets() {
        snippetStore.save(snippets)
        onSnippetsChanged?(snippets)
    }

    func setLaunchAtLoginEnabled(_ enabled: Bool) {
        launchAtLoginEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.launchAtLoginDefaultsKey)
        applyLaunchAtLoginPreference()
    }

    func requestPreferences() {
        onPreferencesRequested?()
    }

    func requestClose() {
        onCloseRequested?()
    }

    func advanceCoachMark() {
        guard showCoachMarks else { return }

        if currentCoachMarkIndex < Self.coachMarkStepCount - 1 {
            currentCoachMarkIndex += 1
        } else {
            completeCoachMarks()
        }
    }

    func previousCoachMark() {
        guard showCoachMarks else { return }
        currentCoachMarkIndex = max(currentCoachMarkIndex - 1, 0)
    }

    func completeCoachMarks() {
        currentCoachMarkIndex = 0
        showCoachMarks = false
        UserDefaults.standard.set(true, forKey: Self.coachMarksCompletedDefaultsKey)
    }

    func restartCoachMarks() {
        currentCoachMarkIndex = 0
        showCoachMarks = true
    }

    func editClipboardImage() {
        let snapshot = pasteboard.readSnapshot()
        if let data = snapshot.imageData, let image = NSImage(data: data) {
            startEditingImage(image, clipID: nil)
        } else {
            lastError = "No image found in the clipboard to edit."
        }
    }

    func startEditingImage(_ image: NSImage, clipID: UUID?) {
        self.editingClipID = clipID
        self.editingImage = image
    }

    func saveEditedImage(_ image: NSImage) {
        guard let pngData = image.pngData() else {
            lastError = "Failed to convert edited image to PNG."
            return
        }

        do {
            let clip = try store.addImageData(pngData, fileExtension: "png", previewText: "Edited Image")
            try writer.copy(clip)
            clipboardMonitor?.ignoreCurrentChange()
            broadcastCaptured(clip)
            self.editingImage = nil
            self.editingClipID = nil
            refresh()
        } catch {
            lastError = "Failed to save edited image: \(error.localizedDescription)"
        }
    }

    private func applyLaunchAtLoginPreference() {
        do {
            try launchAtLogin.setEnabled(launchAtLoginEnabled)
        } catch {
            lastError = "Could not update Launch at Login: \(error.localizedDescription)"
        }
    }
}

extension NSImage {
    func pngData() -> Data? {
        guard
            let tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiffRepresentation)
        else {
            return nil
        }
        return bitmap.representation(using: .png, properties: [:])
    }
}

struct ScreenshotReview: Identifiable {
    let id = UUID()
    let imageURL: URL
    var selection: OCRSelectionState
}

enum PasteRequest: Equatable {
    case keepClipboardOpenAfterPaste
    case closeClipboardAfterPaste
}

private extension Set {
    mutating func set(_ member: Element, _ isMember: Bool) {
        if isMember { insert(member) } else { remove(member) }
    }
}
