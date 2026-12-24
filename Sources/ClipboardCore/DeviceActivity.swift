import Foundation

/// One clip or file sent to, or received from, one paired device. Records what happened and when,
/// never the content of a clip.
public struct DeviceActivity: Codable, Equatable, Identifiable, Sendable {
    public enum Direction: String, Codable, Sendable { case sent, received }
    public enum Kind: String, Codable, Sendable { case text, image, file }
    public enum Status: String, Codable, Sendable {
        case inProgress
        case done
        /// Sent, but the receiver did not confirm in time; it may still have saved the file.
        case unconfirmed
        case failed
        case cancelled
    }

    public static let unconfirmedMessage =
        "The other device did not confirm in time. Check whether the file arrived there."

    public let id: String
    public let deviceId: UUID
    public let deviceName: String
    public let direction: Direction
    public let kind: Kind
    public let startedAt: Date
    /// nil for clips.
    public var fileName: String?
    public var byteCount: Int64?
    /// nil while a file is still being sent or received.
    public var finishedAt: Date?
    public var status: Status
    /// 0 to 1. Not saved: what is still running does not survive a restart.
    public var progress: Double = 0
    /// Why it did not go through, in words for the user.
    public var detail: String?
    /// Where a received file was saved.
    public var savedURL: URL?

    private enum CodingKeys: String, CodingKey {
        case id, deviceId, deviceName, direction, kind, startedAt, fileName, byteCount, finishedAt, status, detail, savedURL
    }

    public init(
        id: String,
        deviceId: UUID,
        deviceName: String,
        direction: Direction,
        kind: Kind,
        startedAt: Date,
        fileName: String? = nil,
        byteCount: Int64? = nil,
        finishedAt: Date? = nil,
        status: Status = .inProgress,
        detail: String? = nil
    ) {
        self.id = id
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.direction = direction
        self.kind = kind
        self.startedAt = startedAt
        self.fileName = fileName
        self.byteCount = byteCount
        self.finishedAt = finishedAt
        self.status = status
        self.detail = detail
    }

    public var isActive: Bool { status == .inProgress }
    public var isSent: Bool { direction == .sent }
    /// When it ended, or started if it is still running.
    public var time: Date { finishedAt ?? startedAt }
    /// "Text", "Image" or the file's name.
    public var title: String {
        switch kind {
        case .text: return "Text"
        case .image: return "Image"
        case .file: return fileName ?? "File"
        }
    }
}

/// When one paired device was last heard from, and last sent to or received from.
public struct DeviceTimes: Codable, Equatable, Sendable {
    public var lastSeenAt: Date?
    public var lastSentAt: Date?
    public var lastReceivedAt: Date?
    /// When and why the last send failed; nil once a later one goes through.
    public var lastFailedAt: Date?
    public var lastFailure: String?

    public init(
        lastSeenAt: Date? = nil,
        lastSentAt: Date? = nil,
        lastReceivedAt: Date? = nil,
        lastFailedAt: Date? = nil,
        lastFailure: String? = nil
    ) {
        self.lastSeenAt = lastSeenAt
        self.lastSentAt = lastSentAt
        self.lastReceivedAt = lastReceivedAt
        self.lastFailedAt = lastFailedAt
        self.lastFailure = lastFailure
    }

    /// Nothing was sent or received, not even in vain.
    public var isEmpty: Bool { lastSentAt == nil && lastReceivedAt == nil && lastFailedAt == nil }
}

/// What was sent and received lately, newest first, plus the last times per device. Kept short:
/// `maxEntries` entries for `retention`, like clips.
public struct DeviceActivityLog: Sendable {
    public static let maxEntries = 50
    public static let retention: TimeInterval = 7 * 24 * 60 * 60

    public private(set) var entries: [DeviceActivity] = []
    private var timesById: [UUID: DeviceTimes] = [:]

    public init() {}

    public var active: [DeviceActivity] { entries.filter(\.isActive) }
    public func find(_ id: String) -> DeviceActivity? { entries.first { $0.id == id } }
    public func times(for deviceId: UUID) -> DeviceTimes { timesById[deviceId] ?? DeviceTimes() }

    public mutating func add(_ entry: DeviceActivity) {
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        if !entry.isActive { record(entry) }
        prune(now: entry.startedAt)
    }

    /// Changes a running entry. A finished one stays as it is, so progress that arrives late cannot
    /// reopen it. Returns whether anything changed.
    @discardableResult
    public mutating func update(_ id: String, _ change: (inout DeviceActivity) -> Void) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }), entries[index].isActive else { return false }
        change(&entries[index])
        if !entries[index].isActive { record(entries[index]) }
        return true
    }

    /// Takes a running entry back out, as if it had never been started.
    public mutating func withdraw(_ id: String) {
        entries.removeAll { $0.id == id && $0.isActive }
    }

    /// A received file was moved to where the user wants it.
    public mutating func setSavedURL(_ id: String, _ url: URL) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].savedURL = url
    }

    public mutating func noteSeen(_ deviceId: UUID, at date: Date) {
        timesById[deviceId, default: DeviceTimes()].lastSeenAt = date
    }

    private mutating func record(_ entry: DeviceActivity) {
        var device = times(for: entry.deviceId)
        switch (entry.direction, entry.status) {
        case (.sent, .done), (.sent, .unconfirmed):
            device.lastSentAt = entry.time
            device.lastFailedAt = nil
            device.lastFailure = nil
        case (.sent, .failed):
            device.lastFailedAt = entry.time
            device.lastFailure = entry.detail
        case (.received, .done):
            device.lastReceivedAt = entry.time
        default:
            return
        }
        // It answered, so it was there: "last seen" must not be older than what was exchanged.
        if entry.status == .done { device.lastSeenAt = max(device.lastSeenAt ?? entry.time, entry.time) }
        timesById[entry.deviceId] = device
    }

    /// Drops entries that are too old or too many; running ones always stay.
    public mutating func prune(now: Date) {
        entries.removeAll { !$0.isActive && $0.time < now.addingTimeInterval(-Self.retention) }
        for index in entries.indices.reversed() where entries.count > Self.maxEntries && !entries[index].isActive {
            entries.remove(at: index)
        }
    }

    public mutating func clearFinished() {
        entries.removeAll { !$0.isActive }
    }

    /// Forgets everything about devices that are no longer paired.
    public mutating func retain(_ pairedIds: Set<UUID>) {
        entries.removeAll { !pairedIds.contains($0.deviceId) }
        timesById = timesById.filter { pairedIds.contains($0.key) }
    }

    // MARK: - Saving

    private struct Saved: Encodable {
        let entries: [DeviceActivity]
        let devices: [String: DeviceTimes]
    }

    private struct Restored: Decodable {
        var entries: [Readable<DeviceActivity>]?
        var devices: [String: Readable<DeviceTimes>]?
    }

    /// A value that may be unreadable without making the rest so.
    private struct Readable<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    /// The finished entries and the last times, for `restore`.
    public func encoded() throws -> Data {
        try JSONEncoder().encode(Saved(
            entries: entries.filter { !$0.isActive },
            devices: Dictionary(uniqueKeysWithValues: timesById.map { ($0.key.uuidString, $0.value) })
        ))
    }

    /// Restores a saved log. Anything unreadable is skipped: it is only history.
    public mutating func restore(from data: Data, now: Date) {
        let saved = try? JSONDecoder().decode(Restored.self, from: data)
        entries = (saved?.entries ?? []).compactMap(\.value).filter { !$0.isActive }
        timesById = [:]
        for (key, device) in saved?.devices ?? [:] {
            if let id = UUID(uuidString: key), let value = device.value { timesById[id] = value }
        }
        prune(now: now)
    }
}
