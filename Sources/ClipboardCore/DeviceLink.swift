import Foundation

/// How one clip send to one device ended.
public enum ClipDeliveryOutcome: Int, CaseIterable, Sendable {
    case delivered
    /// 401: the other device has this one paused, or no longer paired.
    case refused
    case needsUpdate
    case clockOutOfSync
    /// It answered, but could not take the clip: too large, unreadable, or an error there.
    case rejected
    case unreachable

    /// Why a clip did not arrive; nil when it did.
    public var failureMessage: String? {
        switch self {
        case .delivered: return nil
        case .refused: return "Sync is paused there, or it is no longer paired with this device."
        case .needsUpdate: return "ClipboardSS needs an update there."
        case .clockOutOfSync: return "The clocks are out of sync."
        case .rejected: return "It could not be saved there."
        case .unreachable: return "It could not be reached."
        }
    }
}

/// What the Devices page says about one paired device.
public enum DeviceStatus: CaseIterable, Sendable {
    case paused
    /// The keys of the paired devices have to be unlocked first.
    case locked
    case needsUpdate
    case clockOutOfSync
    /// We reach it and it reaches us.
    case connected
    /// We reach it, but it has not checked in with us.
    case sendOnly
    /// It reaches us, but we cannot reach it.
    case receiveOnly
    case checking
    /// It answers, but was unpaired there.
    case needsPairing
    case offline

    /// - Parameters:
    ///   - reachable: It answers our pings.
    ///   - heard: It contacted us within `DeviceLinkTracker.inboundFreshness`.
    ///   - checking: There is no final answer yet.
    ///   - notPaired: It refused our last ping. Anyone could say so, so it only explains an
    ///     offline device.
    public static func resolve(
        paused: Bool,
        locked: Bool,
        needsUpdate: Bool,
        clockOutOfSync: Bool,
        reachable: Bool,
        heard: Bool,
        checking: Bool,
        notPaired: Bool
    ) -> DeviceStatus {
        if paused { return .paused }
        if locked { return .locked }
        if needsUpdate { return .needsUpdate }
        if clockOutOfSync { return .clockOutOfSync }
        if reachable && heard { return .connected }
        if checking { return .checking }
        if reachable { return .sendOnly }
        if heard { return .receiveOnly }
        return notPaired ? .needsPairing : .offline
    }

    public var label: String {
        switch self {
        case .paused: return "Paused"
        case .locked: return "Locked"
        case .needsUpdate: return "Needs update"
        case .clockOutOfSync: return "Clock out of sync"
        case .connected: return "Connected"
        case .sendOnly: return "Send only"
        case .receiveOnly: return "Receive only"
        case .checking: return "Checking…"
        case .needsPairing: return "Needs pairing"
        case .offline: return "Offline"
        }
    }

    /// Whether the user can do something about it.
    public var isWarning: Bool {
        switch self {
        case .locked, .needsUpdate, .clockOutOfSync, .needsPairing, .sendOnly, .receiveOnly: return true
        case .paused, .connected, .checking, .offline: return false
        }
    }

    /// What it means and what to do; nil when the label says it all.
    public func advice(name: String) -> String? {
        switch self {
        case .paused: return "Nothing is sent or received until you resume."
        case .locked: return "Unlock paired devices to sync."
        case .needsUpdate: return "Update ClipboardSS on \(name) to sync with it."
        case .clockOutOfSync: return "Set the date and time to automatic on both devices."
        case .sendOnly:
            return "You can send to \(name), but it has not checked in here. Open ClipboardSS on \(name)."
        case .receiveOnly:
            return "\(name) can send here, but this device cannot reach it. Check for a firewall or VPN on \(name)."
        case .needsPairing:
            return "\(name) is no longer paired with this device. Unpair it here, then pair them again."
        case .connected, .checking, .offline: return nil
        }
    }
}

/// Follows both directions of the link to each paired device: which ones answer our pings, which
/// ones contact us, and since when both work. In-memory only.
public struct DeviceLinkTracker: Sendable {
    /// A device counts as reaching us while its last authenticated request is this recent
    /// (three missed 5 s pings).
    public static let inboundFreshness: TimeInterval = 15
    /// How long the address a device last contacted us from is worth pinging.
    public static let inboundHostLifetime: TimeInterval = 60
    /// Checks in a row a device must miss before it stops counting as reachable: one lost
    /// packet must not make it look offline.
    public static let missesBeforeUnreachable = 2

    private struct Outbound {
        /// The check this comes from.
        var check: Int
        var reachableSince: Date?
        var misses = 0
        /// When the first of these misses was noted.
        var missingSince: Date?
    }

    private var lastContact: [UUID: Date] = [:]
    private var lastHost: [UUID: (host: String, at: Date)] = [:]
    private var outbound: [UUID: Outbound] = [:]
    private var bothSince: [UUID: Date] = [:]
    private var heard: Set<UUID> = []
    private var checks = 0

    public init() {}

    /// The address a request came from, in a form worth pinging back: IPv4-mapped IPv6 is
    /// unwrapped, and link-local IPv6 (useless without its interface scope) and loopback are dropped.
    public static func nominableHost(_ remoteHost: String) -> String? {
        var host = remoteHost.trimmingCharacters(in: .whitespaces)
        if host.lowercased().hasPrefix("::ffff:") { host = String(host.dropFirst(7)) }
        guard !host.isEmpty, !host.lowercased().hasPrefix("fe80"), host != "::1", !host.hasPrefix("127.") else {
            return nil
        }
        return host
    }

    /// Records an authenticated request (an answered ping, or an accepted clip or file). A source
    /// address that is no use to us keeps the last useful one.
    public mutating func noteContact(from id: UUID, remoteHost: String, now: Date) {
        lastContact[id] = now
        if let host = Self.nominableHost(remoteHost) { lastHost[id] = (host, now) }
    }

    /// Addresses devices contacted us from within `inboundHostLifetime`. They only nominate a
    /// host to ping; a pong still has to prove it.
    public func recentHosts(now: Date) -> [UUID: String] {
        lastHost.filter { now.timeIntervalSince($0.value.at) <= Self.inboundHostLifetime }.mapValues { $0.host }
    }

    /// Numbers a check that is about to start, for `noteCheck`.
    public mutating func beginCheck() -> Int {
        checks += 1
        return checks
    }

    /// Records whether a device answered the check numbered `check`. A result older than the one
    /// already known is ignored: checks overlap, and a slow one must not undo a newer one. With
    /// `definite`, one miss is enough.
    public mutating func noteCheck(_ id: UUID, check: Int, answered: Bool, now: Date, definite: Bool = false) {
        let known = outbound[id]
        if let known, known.check > check { return }
        if answered {
            outbound[id] = Outbound(check: check, reachableSince: known?.reachableSince ?? now)
            return
        }
        let misses = (known?.misses ?? 0) + 1
        let stillReachable = !definite && misses < Self.missesBeforeUnreachable
        outbound[id] = Outbound(
            check: check,
            reachableSince: stillReachable ? known?.reachableSince : nil,
            misses: misses,
            missingSince: known?.missingSince ?? now
        )
    }

    public func isReachable(_ id: UUID) -> Bool { outbound[id]?.reachableSince != nil }

    public var reachableIds: Set<UUID> { Set(outbound.filter { $0.value.reachableSince != nil }.keys) }

    /// Whether a device reaches us.
    public func isHeard(_ id: UUID) -> Bool { heard.contains(id) }

    /// While a device is unreachable, only a contact made since it stopped answering says that it
    /// still reaches us. One that left the network checked in just before that.
    private func isHeard(_ id: UUID, lastContact: Date, now: Date) -> Bool {
        guard now.timeIntervalSince(lastContact) <= Self.inboundFreshness else { return false }
        guard let link = outbound[id], link.reachableSince == nil, let missingSince = link.missingSince else { return true }
        return lastContact > missingSince
    }

    /// Whether it is too early to call the link one-way or down: the first check has not ended, or
    /// the device answered it only just now and has had no time to check in itself.
    public func isSettling(_ id: UUID, now: Date) -> Bool {
        guard let link = outbound[id] else { return true }
        guard let since = link.reachableSince else { return false }
        return now.timeIntervalSince(since) < Self.inboundFreshness
    }

    /// When both directions last started working; nil while they do not.
    public func connectedSince(_ id: UUID) -> Date? { bothSince[id] }

    /// Brings the time-based state up to `now`.
    public mutating func refresh(now: Date) {
        heard = Set(lastContact.filter { isHeard($0.key, lastContact: $0.value, now: now) }.keys)
        let both = heard.intersection(reachableIds)
        bothSince = bothSince.filter { both.contains($0.key) }
        for id in both where bothSince[id] == nil { bothSince[id] = now }
    }

    /// Forgets what is known about the way to a device, so that it is checked afresh.
    public mutating func forgetCheck(_ id: UUID) {
        outbound[id] = nil
        bothSince[id] = nil
    }

    /// Forgets devices that are no longer paired.
    public mutating func retain(_ pairedIds: Set<UUID>) {
        lastContact = lastContact.filter { pairedIds.contains($0.key) }
        lastHost = lastHost.filter { pairedIds.contains($0.key) }
        outbound = outbound.filter { pairedIds.contains($0.key) }
        bothSince = bothSince.filter { pairedIds.contains($0.key) }
        heard.formIntersection(pairedIds)
    }
}

/// What the two directions of a paired link look like right now.
public enum DeviceLinkState: Equatable, Sendable {
    /// We reach it (valid pong) and it reaches us (recent authenticated request).
    case twoWay
    /// We reach it, but it has not checked in with us lately.
    case sendOnly
    /// It reaches us, but our pings to it get no valid pong.
    case receiveOnly
    case offline
}

public enum DeviceLink {
    /// A device counts as reaching us while its last authenticated request is this recent
    /// (three missed 5 s pings).
    public static let inboundFreshness: TimeInterval = 15
    /// How long the address a device last contacted us from is worth pinging.
    public static let inboundHostLifetime: TimeInterval = 60

    public static func state(outbound: Bool, inbound: Bool) -> DeviceLinkState {
        switch (outbound, inbound) {
        case (true, true): return .twoWay
        case (true, false): return .sendOnly
        case (false, true): return .receiveOnly
        case (false, false): return .offline
        }
    }

    /// The address a request came from, in a form worth pinging back: IPv4-mapped IPv6 is
    /// unwrapped, and link-local IPv6 (useless without its interface scope) is dropped.
    public static func nominableHost(_ remoteHost: String) -> String? {
        var host = remoteHost.trimmingCharacters(in: .whitespaces)
        if host.lowercased().hasPrefix("::ffff:") { host = String(host.dropFirst(7)) }
        guard !host.isEmpty, !host.lowercased().hasPrefix("fe80"), host != "::1", !host.hasPrefix("127.") else {
            return nil
        }
        return host
    }
}
