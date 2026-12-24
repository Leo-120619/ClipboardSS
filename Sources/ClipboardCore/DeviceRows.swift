import Foundation

// What the Devices page says, without any view, so that it can be tested.

/// How a text or icon is meant; the view picks the colour.
public enum Tone: Sendable { case muted, good, warning, bad }

/// One paired device at one moment.
public struct DeviceSnapshot: Equatable, Identifiable, Sendable {
    public var device: PairedDevice
    public var status: DeviceStatus
    public var connectedSince: Date?
    public var times: DeviceTimes
    /// Files on their way to or from it.
    public var transfers: [DeviceActivity]

    public init(
        device: PairedDevice,
        status: DeviceStatus,
        connectedSince: Date? = nil,
        times: DeviceTimes = DeviceTimes(),
        transfers: [DeviceActivity] = []
    ) {
        self.device = device
        self.status = status
        self.connectedSince = connectedSince
        self.times = times
        self.transfers = transfers
    }

    public var id: UUID { device.id }
}

/// Everything the Devices page shows, at one moment.
public struct DevicesSnapshot: Equatable, Sendable {
    public var devices: [DeviceSnapshot]
    /// Newest first, including what is still running.
    public var activity: [DeviceActivity]

    public init(devices: [DeviceSnapshot] = [], activity: [DeviceActivity] = []) {
        self.devices = devices
        self.activity = activity
    }
}

/// A paired device: its connection, and what was last exchanged with it.
public struct DeviceRow {
    public let snapshot: DeviceSnapshot
    /// What times such as "5 min. ago" count from.
    public let now: Date

    public init(_ snapshot: DeviceSnapshot, now: Date) {
        self.snapshot = snapshot
        self.now = now
    }

    private var status: DeviceStatus { snapshot.status }
    private var times: DeviceTimes { snapshot.times }
    private func when(_ time: Date) -> String { EventTime.text(time, now: now) }

    public var name: String { snapshot.device.name }
    public var statusLabel: String { status.label }
    public var tone: Tone { status == .connected ? .good : status.isWarning ? .warning : .muted }

    /// Completes `statusLabel`: " since 2:05 PM", " · last seen 5 min. ago".
    public var statusDetail: String {
        if status == .connected, let since = snapshot.connectedSince {
            // A clock time, not "5 min. ago", which would read as over.
            return " since " + (now.timeIntervalSince(since) < 60 * 60 ? EventTime.clock(since) : when(since))
        }
        guard status == .offline else { return "" }
        return times.lastSeenAt.map { " · last seen \(when($0))" } ?? " · not seen yet"
    }

    public var advice: String? { status.advice(name: name) }
    public var lastSent: String? { times.lastSentAt.map { "Sent \(when($0))" } }
    public var lastReceived: String? { times.lastReceivedAt.map { "Received \(when($0))" } }
    public var lastFailure: String? {
        times.lastFailedAt.map { failed in
            ["Last send failed \(when(failed)).", times.lastFailure].compactMap { $0 }.joined(separator: " ")
        }
    }
    public var isUnused: Bool { times.isEmpty && advice == nil }
    public var transfers: [TransferRow] { snapshot.transfers.map(TransferRow.init) }

    public var canResume: Bool { !snapshot.device.connected }
    /// Unpairing is all that helps then, so it is offered instead of the rest.
    public var needsPairing: Bool { status == .needsPairing }
    public var needsUnlock: Bool { status == .locked }
    public var canPause: Bool { snapshot.device.connected && !needsPairing }
    public var canSend: Bool { status == .connected || status == .sendOnly }
    public var showsCheckAgain: Bool { canPause && !canSend && !needsUnlock }
    public var canCheckAgain: Bool { status != .checking }
    public var address: String? { snapshot.device.host.map { "Address: \($0)" } }
}

/// A file on its way, inside its device's card.
public struct TransferRow: Identifiable {
    public let entry: DeviceActivity

    public init(_ entry: DeviceActivity) { self.entry = entry }

    public var id: String { entry.id }
    public var title: String { "\(entry.isSent ? "Sending" : "Receiving") \(entry.title)" }
    public var progress: Double { entry.progress }
    /// The device is still being looked for, or the file read.
    public var isStarting: Bool { percent == 0 }
    public var progressText: String { isStarting ? "Starting…" : "\(percent)%" }
    private var percent: Int { Int(entry.progress * 100) }
}

/// One finished entry of the activity: what, to or from where, when, and what went wrong.
public struct ActivityRow: Identifiable {
    public let entry: DeviceActivity
    public let now: Date

    public init(_ entry: DeviceActivity, now: Date) {
        self.entry = entry
        self.now = now
    }

    public var id: String { entry.id }
    public var title: String { entry.title }
    public var detail: String? { entry.detail }

    /// The name of an SF Symbol.
    public var symbol: String {
        switch entry.status {
        case .failed: return "exclamationmark.circle"
        case .cancelled: return "nosign"
        case .unconfirmed: return "questionmark.circle"
        case .done, .inProgress: return entry.isSent ? "arrow.up" : "arrow.down"
        }
    }

    public var tone: Tone {
        switch entry.status {
        case .failed: return .bad
        case .unconfirmed: return .warning
        case .done, .inProgress, .cancelled: return .muted
        }
    }

    public var summary: String {
        let name = entry.deviceName
        let text: String
        switch (entry.direction, entry.status) {
        case (.sent, .failed): text = "Not sent to \(name)"
        case (.received, .failed): text = "Not received from \(name)"
        case (.sent, .cancelled): text = "Sending to \(name) was cancelled"
        case (.received, .cancelled): text = "Receiving from \(name) was cancelled"
        case (.sent, _): text = "Sent to \(name)"
        case (.received, _): text = "Received from \(name)"
        }
        return entry.byteCount.map { "\(text) · \(EventTime.byteCountText($0))" } ?? text
    }

    public var time: String {
        let text = EventTime.text(entry.time, now: now)
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// What the main window says about the devices.
public struct DevicesSummary: Equatable, Sendable {
    public let text: String
    public let tone: Tone

    public init(text: String, tone: Tone) {
        self.text = text
        self.tone = tone
    }

    public init(_ snapshot: DevicesSnapshot) {
        // Files can be dropped on the main window, so this is where their progress is looked for.
        if let entry = snapshot.activity.first(where: \.isActive) {
            let transfer = TransferRow(entry)
            self.init(text: "\(transfer.title) · \(transfer.progressText)", tone: .good)
            return
        }
        let connected = snapshot.devices.filter { $0.status == .connected }
        let warnings = snapshot.devices.filter(\.status.isWarning)
        if snapshot.devices.isEmpty {
            self.init(text: "No devices yet", tone: .muted)
        } else if connected.count > 1 {
            self.init(text: "\(connected.count) devices connected", tone: .good)
        } else if let only = connected.first {
            self.init(text: "Connected to \(only.device.name)", tone: .good)
        } else if warnings.contains(where: { $0.status == .locked }) {
            self.init(text: "Paired devices are locked", tone: .warning)
        } else if warnings.count == 1 {
            self.init(text: "\(warnings[0].device.name): \(warnings[0].status.label)", tone: .warning)
        } else {
            self.init(text: "No device connected", tone: .muted)
        }
    }
}
