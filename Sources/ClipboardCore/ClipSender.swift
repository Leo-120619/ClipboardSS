import Foundation
import CryptoKit

public struct Peer: Equatable, Hashable, Sendable {
    public let id: UUID
    public let name: String
    public let host: String
    public let port: UInt16
    /// Wire protocol version the peer advertised (mDNS TXT `v` or `/v1/id` `v`).
    /// Peers resolved without an advertisement (stored host) are assumed current.
    public let protocolVersion: Int

    public init(id: UUID, name: String, host: String, port: UInt16, protocolVersion: Int = ClipEnvelope.currentVersion) {
        self.id = id
        self.name = SafeName.device(name)
        self.host = host
        self.port = port
        self.protocolVersion = protocolVersion
    }

    /// The peer speaks an older wire protocol: list it, but never send to it.
    public var needsUpdate: Bool { protocolVersion < ClipEnvelope.currentVersion }

    /// `host` only names the Bonjour service it was found by; its address is not known yet.
    public var isUnresolved: Bool { port == 0 }
}

/// User-facing text for a peer that runs an older (or newer) wire protocol.
public enum ProtocolMismatch {
    public static let updateOtherDeviceMessage = "Update ClipboardSS on the other device to keep syncing."

    /// User-facing text for peers that answered `400 {"status":"stale"}`.
    public static func clockOutOfSyncMessage(deviceNames: [String]) -> String {
        "Clock out of sync with \(deviceNames.joined(separator: ", "))."
    }

    /// The JSON `status` of a response body, if it has one.
    static func responseStatus(_ body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["status"] as? String
    }
}

public protocol PeerTransport: Sendable {
    /// Sends one HTTP request and returns the raw response.
    /// - Parameter timeout: limit for this request, in seconds. Requests the peer answers only
    ///   after slow work (a held pairing confirm, a file finish that hashes the file) pass a
    ///   longer one.
    func send(_ data: Data, to peer: Peer, timeout: TimeInterval) async throws -> Data
}

public enum PeerTransportDefaults {
    /// Per-request limit for requests the peer answers straight away.
    public static let requestTimeout: TimeInterval = 10
}

public extension PeerTransport {
    func send(_ data: Data, to peer: Peer) async throws -> Data {
        try await send(data, to: peer, timeout: PeerTransportDefaults.requestTimeout)
    }
}

/// How one clip send to one paired device ended.
public struct ClipDelivery: Equatable, Sendable {
    public let deviceId: UUID
    public let deviceName: String
    public let outcome: ClipDeliveryOutcome

    public init(deviceId: UUID, deviceName: String, outcome: ClipDeliveryOutcome) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.outcome = outcome
    }

    /// What to tell the user: "Sent to A and B. Not sent to C. It could not be reached."
    public static func message(_ deliveries: [ClipDelivery]) -> String {
        Dictionary(grouping: deliveries, by: \.outcome)
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { outcome, group in
                let names = joined(group.map(\.deviceName))
                return outcome.failureMessage.map { "Not sent to \(names). \($0)" } ?? "Sent to \(names)."
            }
            .joined(separator: " ")
    }

    /// "A", "A and B", "A, B and C".
    private static func joined(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return "\(names.dropLast().joined(separator: ", ")) and \(last)"
    }
}

public struct ClipSender: Sendable {
    private let identity: DeviceIdentity
    public let pairedStore: PairedDeviceStore
    private let transport: PeerTransport
    private let storageDirectory: URL

    public init(identity: DeviceIdentity, pairedStore: PairedDeviceStore, transport: PeerTransport, storageDirectory: URL) {
        self.identity = identity
        self.pairedStore = pairedStore
        self.transport = transport
        self.storageDirectory = storageDirectory
    }

    /// Sends `clip` to every paired device among `peers` at once, and says how each send ended.
    /// Throws only when the clip's own image cannot be read.
    /// - Parameter onDelivery: called with each result as soon as it is known. A device that is asleep
    ///   takes until the timeout, and the results of the others must not wait for that.
    public func broadcast(
        clip: ClipItem,
        to peers: [Peer],
        onDelivery: @MainActor (ClipDelivery) -> Void = { _ in }
    ) async throws -> [ClipDelivery] {
        var targets: [(peer: Peer, key: SymmetricKey)] = []
        for peer in peers where peer.id != identity.id {
            if let key = try? await pairedStore.getKey(for: peer.id) { targets.append((peer, key)) }
        }

        var imageBase64: String?
        var imageExtension: String?
        // Peers on an older wire protocol are listed but never sent to.
        if clip.type == .image, let path = clip.imagePath, targets.contains(where: { !$0.peer.needsUpdate }) {
            let fileURL = storageDirectory.appendingPathComponent(path)
            imageBase64 = try Data(contentsOf: fileURL).base64EncodedString()
            imageExtension = fileURL.pathExtension
        }

        let payload = ClipPayload(
            id: clip.id,
            type: clip.type,
            createdAt: clip.createdAt,
            text: clip.text,
            imageBase64: imageBase64,
            imageExtension: imageExtension,
            previewText: clip.previewText,
            contentHash: clip.contentHash,
            sourceDeviceName: identity.name
        )

        let deliveries = await withTaskGroup(of: ClipDelivery.self) { group in
            for (peer, key) in targets {
                group.addTask {
                    let outcome = await send(payload, to: peer, key: key)
                    return ClipDelivery(deviceId: peer.id, deviceName: peer.name, outcome: outcome)
                }
            }
            var deliveries: [UUID: ClipDelivery] = [:]
            for await delivery in group {
                deliveries[delivery.deviceId] = delivery
                await onDelivery(delivery)
            }
            return deliveries
        }
        return targets.compactMap { deliveries[$0.peer.id] }
    }

    private func send(_ payload: ClipPayload, to peer: Peer, key: SymmetricKey) async -> ClipDeliveryOutcome {
        if peer.needsUpdate { return .needsUpdate }
        do {
            let envelope = try ClipEnvelope.seal(
                payload: payload,
                purpose: .clip,
                sourceDeviceId: identity.id,
                recipientDeviceId: peer.id,
                pairKey: key
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let body = try encoder.encode(envelope)
            guard body.count <= HTTPCodec.maxBodySize else { return .tooLarge }
            let request = HTTPRequest(
                method: "POST",
                path: "/v1/clip",
                headers: ["Content-Type": "application/json"],
                body: body
            )
            let data = try await transport.send(
                HTTPCodec.encodeRequest(request, host: "\(peer.host):\(peer.port)"),
                to: peer
            )
            let response = try HTTPCodec.parseResponse(data)
            switch (response.statusCode, ProtocolMismatch.responseStatus(response.body) ?? "") {
            case (200, _): return .delivered
            case (426, _): return .needsUpdate
            case (401, _): return .refused
            case (400, "stale"): return .clockOutOfSync
            default: return .rejected
            }
        } catch {
            return .unreachable
        }
    }
}
