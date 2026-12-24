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

public enum SendError: Error {
    case noPairedPeers
    case someFailed([Peer: Error])
}

public struct ClipSendResult: Equatable, Sendable {
    public let visiblePeerCount: Int
    public let pairedPeerCount: Int
    public let successCount: Int
    public let failureCount: Int
    /// Paired peers skipped or refused (426) because they run another protocol version.
    public let needsUpdateCount: Int
    /// Names of peers that refused the clip as stale: their clock disagrees with ours.
    public let clockOutOfSyncPeerNames: [String]
    /// How the send to each paired peer ended, by device id.
    public let outcomes: [UUID: ClipDeliveryOutcome]

    public init(
        visiblePeerCount: Int,
        pairedPeerCount: Int,
        successCount: Int,
        failureCount: Int,
        needsUpdateCount: Int = 0,
        clockOutOfSyncPeerNames: [String] = [],
        outcomes: [UUID: ClipDeliveryOutcome] = [:]
    ) {
        self.visiblePeerCount = visiblePeerCount
        self.pairedPeerCount = pairedPeerCount
        self.successCount = successCount
        self.failureCount = failureCount
        self.needsUpdateCount = needsUpdateCount
        self.clockOutOfSyncPeerNames = clockOutOfSyncPeerNames
        self.outcomes = outcomes
    }

    public var hasVisiblePeers: Bool { visiblePeerCount > 0 }
    public var hasPairedTargets: Bool { pairedPeerCount > 0 }
}

public struct ClipSendHTTPStatusError: Error, Equatable, Sendable {
    public let statusCode: Int
    /// The JSON `status` of the response body, if any.
    public let status: String?

    public init(statusCode: Int, status: String? = nil) {
        self.statusCode = statusCode
        self.status = status
    }

    /// 426: the receiver speaks a different wire protocol version.
    public var isUpgradeRequired: Bool { statusCode == 426 }
    /// 400 stale: the receiver's clock disagrees with ours by more than the window.
    public var isStale: Bool { statusCode == 400 && status == "stale" }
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
    
    public func broadcast(clip: ClipItem, to peers: [Peer]) async throws -> ClipSendResult {
        let targets = peers.filter { $0.id != identity.id }
        if targets.isEmpty {
            return ClipSendResult(visiblePeerCount: 0, pairedPeerCount: 0, successCount: 0, failureCount: 0)
        }
        
        var pairedTargets: [(Peer, SymmetricKey)] = []
        var outdatedCount = 0
        var outcomes: [UUID: ClipDeliveryOutcome] = [:]
        for peer in targets {
            if let key = try? await pairedStore.getKey(for: peer.id) {
                if peer.needsUpdate {
                    outdatedCount += 1
                    outcomes[peer.id] = .needsUpdate
                } else {
                    pairedTargets.append((peer, key))
                }
            }
        }
        
        if pairedTargets.isEmpty {
            return ClipSendResult(visiblePeerCount: targets.count, pairedPeerCount: 0, successCount: 0, failureCount: 0, needsUpdateCount: outdatedCount, outcomes: outcomes)
        }
        
        var imageBase64: String? = nil
        var imageExtension: String? = nil
        
        if clip.type == .image, let path = clip.imagePath {
            let fileURL = storageDirectory.appendingPathComponent(path)
            let data = try Data(contentsOf: fileURL)
            imageBase64 = data.base64EncodedString()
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
        
        return try await withThrowingTaskGroup(of: (Peer, Error?).self) { group in
            for (peer, key) in pairedTargets {
                group.addTask {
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
                        let envelopeData = try encoder.encode(envelope)
                        
                        let request = HTTPRequest(
                            method: "POST",
                            path: "/v1/clip",
                            headers: ["Content-Type": "application/json"],
                            body: envelopeData
                        )
                        let requestData = HTTPCodec.encodeRequest(request, host: "\(peer.host):\(peer.port)")
                        let responseData = try await transport.send(requestData, to: peer)
                        let response = try HTTPCodec.parseResponse(responseData)
                        guard response.statusCode == 200 else {
                            throw ClipSendHTTPStatusError(
                                statusCode: response.statusCode,
                                status: ProtocolMismatch.responseStatus(response.body)
                            )
                        }
                        return (peer, nil)
                    } catch {
                        return (peer, error)
                    }
                }
            }
            
            var failures: [Peer: Error] = [:]
            var refusedCount = 0
            var clockOutOfSync: [String] = []
            for try await (peer, error) in group {
                if let error = error {
                    failures[peer] = error
                    let statusError = error as? ClipSendHTTPStatusError
                    if statusError?.isUpgradeRequired == true {
                        refusedCount += 1
                        outcomes[peer.id] = .needsUpdate
                    } else if statusError?.isStale == true {
                        clockOutOfSync.append(peer.name)
                        outcomes[peer.id] = .clockOutOfSync
                    } else if statusError?.statusCode == 401 {
                        outcomes[peer.id] = .refused
                    } else {
                        outcomes[peer.id] = .unreachable
                    }
                } else {
                    outcomes[peer.id] = .delivered
                }
            }

            return ClipSendResult(
                visiblePeerCount: targets.count,
                pairedPeerCount: pairedTargets.count,
                successCount: pairedTargets.count - failures.count,
                failureCount: failures.count,
                needsUpdateCount: outdatedCount + refusedCount,
                clockOutOfSyncPeerNames: clockOutOfSync.sorted(),
                outcomes: outcomes
            )
        }
    }
}
