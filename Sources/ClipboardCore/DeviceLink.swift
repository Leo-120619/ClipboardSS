import Foundation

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

/// How one clip send to one device ended.
public enum ClipDeliveryOutcome: Equatable, Sendable {
    case delivered
    /// 401: the other device has this one paused, or no longer paired.
    case refused
    case needsUpdate
    case clockOutOfSync
    case unreachable

    public var failureMessage: String? {
        switch self {
        case .delivered: return nil
        case .refused: return "refused (paused or unpaired on that device)"
        case .needsUpdate: return "that device needs an update"
        case .clockOutOfSync: return "clocks are out of sync"
        case .unreachable: return "could not reach it"
        }
    }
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
