import Foundation
import CryptoKit

public enum FileSendError: Error, Equatable, LocalizedError {
    case notPaired
    case fileUnreadable
    /// Stopped on this side.
    case cancelled
    /// The peer answered 410: the transfer was stopped there.
    case cancelledByReceiver(deviceName: String)
    /// The peer runs another wire protocol version (advertised, or answered 426).
    case peerNeedsUpdate
    /// The peer answered `400 {"status":"stale"}`: its clock disagrees with ours.
    case clockOutOfSync(deviceName: String)
    /// The peer answered with any other error; `status` is the one in its JSON body.
    case refused(deviceName: String, statusCode: Int, status: String?)

    /// Someone stopped it, here or on the other device; that is no failure.
    public var isCancellation: Bool {
        switch self {
        case .cancelled, .cancelledByReceiver: return true
        default: return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notPaired: return "That device is not paired."
        case .fileUnreadable: return "The file could not be read."
        case .cancelled: return "The transfer was cancelled."
        case let .cancelledByReceiver(deviceName): return "Cancelled on \(deviceName)."
        case .peerNeedsUpdate: return ProtocolMismatch.updateOtherDeviceMessage
        case let .clockOutOfSync(deviceName): return ProtocolMismatch.clockOutOfSyncMessage(deviceNames: [deviceName])
        case let .refused(deviceName, statusCode, status):
            return FileTransferFailure.refusal(statusCode: statusCode, status: status, deviceName: deviceName)
        }
    }
}

/// How a send ended when it did not throw.
public enum FileSendOutcome: Sendable, Equatable {
    /// The receiver confirmed it saved the file.
    case delivered
    /// Every chunk was delivered but `/v1/file/finish` timed out. The receiver may still have
    /// saved the file, so this is not a failure, and no cancel is sent.
    case unconfirmed
}

/// Sends a single file to one paired peer using the chunked protocol. Streams the file in
/// 4 MiB slices via `FileHandle` — never loads the whole file. Two passes: a streaming
/// hash pass, then offer → chunks → finish. Reports monotonic progress and honours
/// cancellation, best-effort issuing `/v1/file/cancel` on any failure after the offer, except
/// a finish timeout (see `FileSendOutcome.unconfirmed`).
public struct FileSender: Sendable {
    private let identity: DeviceIdentity
    public let pairedStore: PairedDeviceStore
    private let transport: PeerTransport

    public init(identity: DeviceIdentity, pairedStore: PairedDeviceStore, transport: PeerTransport) {
        self.identity = identity
        self.pairedStore = pairedStore
        self.transport = transport
    }

    /// - Parameters:
    ///   - transferId: names the transfer on both devices; lowercase.
    ///   - progress: called with a value in 0...1 after each chunk (monotonic).
    ///   - isCancelled: polled while hashing, before each chunk and before the finish; returning true
    ///     aborts the transfer.
    @discardableResult
    public func sendFile(
        at url: URL,
        to peer: Peer,
        mimeType: String = "application/octet-stream",
        transferId: String = UUID().uuidString.lowercased(),
        progress: (@Sendable (Double) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) async throws -> FileSendOutcome {
        guard let key = try? await pairedStore.getKey(for: peer.id) else {
            throw FileSendError.notPaired
        }
        guard !peer.needsUpdate else {
            throw FileSendError.peerNeedsUpdate
        }

        let chunkSize = FileTransferConstants.chunkSize
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.int64Value else {
            throw FileSendError.fileUnreadable
        }
        let chunkCount = fileSize == 0 ? 0 : Int((fileSize + Int64(chunkSize) - 1) / Int64(chunkSize))

        let fileHash: String
        do {
            fileHash = try ContentHasher.fileHash(contentsOf: url, isCancelled: isCancelled)
        } catch is CancellationError {
            throw FileSendError.cancelled
        } catch {
            throw FileSendError.fileUnreadable
        }

        let fileKey = FileTransferCrypto.deriveFileKey(pairKey: key, transferId: transferId)

        let offer = FileOfferPayload(
            transferId: transferId,
            fileName: url.lastPathComponent,
            fileSize: fileSize,
            mimeType: mimeType,
            fileHash: fileHash,
            chunkSize: chunkSize,
            chunkCount: chunkCount,
            createdAt: Date(),
            sourceDeviceName: identity.name
        )

        // Offer. No cancel needed on failure — nothing is registered on the receiver yet.
        let offerEnvelope = try seal(offer, purpose: .fileOffer, to: peer, key: key)
        try await post("/v1/file/offer", body: encodeJSON(offerEnvelope), contentType: "application/json", headers: [:], to: peer)

        // Chunks.
        do {
            if chunkCount > 0 {
                guard let handle = try? FileHandle(forReadingFrom: url) else {
                    throw FileSendError.fileUnreadable
                }
                defer { try? handle.close() }

                for index in 0..<chunkCount {
                    if isCancelled?() == true { throw FileSendError.cancelled }

                    let slice: Data
                    do { slice = try handle.read(upToCount: chunkSize) ?? Data() } catch { throw FileSendError.fileUnreadable }
                    let sealed = try FileTransferCrypto.sealChunk(slice, fileKey: fileKey, index: UInt64(index))
                    try await post(
                        "/v1/file/chunk",
                        body: sealed,
                        contentType: "application/octet-stream",
                        headers: [
                            FileTransferConstants.transferIdHeader: transferId,
                            FileTransferConstants.chunkIndexHeader: "\(index)"
                        ],
                        to: peer
                    )
                    progress?(Double(index + 1) / Double(chunkCount))
                }
            }

            // Most files are a single chunk, so a cancel often comes while the last one is on its way.
            if isCancelled?() == true { throw FileSendError.cancelled }

            // Finish. The receiver hashes the whole file before it answers.
            let finish = FileFinishPayload(transferId: transferId)
            let finishEnvelope = try seal(finish, purpose: .fileFinish, to: peer, key: key)
            do {
                try await post(
                    "/v1/file/finish",
                    body: encodeJSON(finishEnvelope),
                    contentType: "application/json",
                    headers: [:],
                    to: peer,
                    timeout: FileTransferConstants.finishTimeout(fileSize: fileSize)
                )
            } catch let error as URLError where error.code == .timedOut {
                // The receiver may be finalizing: a cancel could delete a saved file.
                return .unconfirmed
            }
            progress?(1.0)
            return .delivered
        } catch {
            await bestEffortCancel(transferId: transferId, peer: peer, key: key)
            throw error
        }
    }

    // MARK: - Internals

    private func bestEffortCancel(transferId: String, peer: Peer, key: SymmetricKey) async {
        guard let envelope = try? seal(FileCancelPayload(transferId: transferId), purpose: .fileCancel, to: peer, key: key),
              let body = try? encodeJSON(envelope) else { return }
        try? await post("/v1/file/cancel", body: body, contentType: "application/json", headers: [:], to: peer)
    }

    private func seal<T: Encodable>(_ payload: T, purpose: EnvelopePurpose, to peer: Peer, key: SymmetricKey) throws -> ClipEnvelope {
        try ClipEnvelope.seal(
            payload: payload,
            purpose: purpose,
            sourceDeviceId: identity.id,
            recipientDeviceId: peer.id,
            pairKey: key
        )
    }

    private func post(
        _ path: String,
        body: Data,
        contentType: String,
        headers: [String: String],
        to peer: Peer,
        timeout: TimeInterval = PeerTransportDefaults.requestTimeout
    ) async throws {
        var allHeaders = headers
        allHeaders["Content-Type"] = contentType
        let request = HTTPRequest(method: "POST", path: path, headers: allHeaders, body: body)
        let requestData = HTTPCodec.encodeRequest(request, host: "\(peer.host):\(peer.port)")
        let responseData = try await transport.send(requestData, to: peer, timeout: timeout)
        let response = try HTTPCodec.parseResponse(responseData)
        let status = ProtocolMismatch.responseStatus(response.body)
        switch (response.statusCode, status ?? "") {
        case (200, _): return
        case (426, _): throw FileSendError.peerNeedsUpdate
        case (400, "stale"): throw FileSendError.clockOutOfSync(deviceName: peer.name)
        case (410, _): throw FileSendError.cancelledByReceiver(deviceName: peer.name)
        default: throw FileSendError.refused(deviceName: peer.name, statusCode: response.statusCode, status: status)
        }
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }
}
