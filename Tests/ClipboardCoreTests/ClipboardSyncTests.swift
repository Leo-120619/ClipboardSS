import Foundation
import Testing
import CryptoKit
@testable import ClipboardCore

@Suite("Clipboard sync")
struct ClipboardSyncTests {
    @Test("Hash parity test vectors")
    func hashParity() {
        let textHash = ContentHasher.textHash("Hello, world!")
        #expect(textHash == "f2860ecbb844a4c152aed2007055a3d41911dcb0fb7a64b996525d5b62a722e1")
        
        let imageHash = ContentHasher.imageHash(Data([1, 2, 3]))
        #expect(imageHash == "1b91e2105a1a014f55e1038235f53eae70458235d3f37da8672b563a21c04929")
    }
    
    @Test("Pairing session")
    func pairingSession() throws {
        let initiator = PairingSession()
        let target = PairingSession()
        
        let iId = UUID()
        let tId = UUID()
        
        let (iKey, iCode) = try initiator.completePairing(remotePublicKey: target.ephemeralPublicKey, isInitiator: true, code: "000000")
        let (tKey, tCode) = try target.completePairing(remotePublicKey: initiator.ephemeralPublicKey, isInitiator: false, code: "000000")
        
        #expect(iKey == tKey)
        #expect(iCode == tCode)
        #expect(iCode.count == 6)
        
        let proof = PairingSession.generateConfirmationProof(pairKey: iKey, initiatorId: iId, targetId: tId)
        #expect(PairingSession.verifyConfirmationProof(proof: proof, pairKey: tKey, initiatorId: iId, targetId: tId))
    }

    @Test("Code-bound pairKey differs by code and matches across peers")
    func codeBoundPairing() throws {
        let initiator = PairingSession()
        let target = PairingSession()
        let (keyA, _) = try initiator.completePairing(
            remotePublicKey: target.ephemeralPublicKey,
            isInitiator: true,
            code: "048213"
        )
        let (keyB, _) = try target.completePairing(
            remotePublicKey: initiator.ephemeralPublicKey,
            isInitiator: false,
            code: "048213"
        )
        #expect(keyA == keyB)

        let (keyWrong, _) = try target.completePairing(
            remotePublicKey: initiator.ephemeralPublicKey,
            isInitiator: false,
            code: "999999"
        )
        #expect(keyWrong != keyA)
    }

    @Test("Pairing v2 matches the pinned vector in docs/wire-protocol.md")
    func pairingV2MatchesPinnedVector() throws {
        let initiator = try PairingSession(privateKey: Data(hex: "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
        let target = try PairingSession(privateKey: Data(hex: "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"))
        let salt = Data(0..<16)
        #expect(initiator.ephemeralPublicKey.hexString == "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
        #expect(target.ephemeralPublicKey.hexString == "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")

        let commitment = PairingSession.commitment(publicKey: initiator.ephemeralPublicKey, salt: salt)
        #expect(commitment.hexString == "c288f1b99596594082bc7d2c3684e2baef0516454e44b3cd6d7bcbd8845f4c55")
        #expect(PairingSession.commitmentMatches(commitment, publicKey: initiator.ephemeralPublicKey, salt: salt))
        #expect(!PairingSession.commitmentMatches(commitment, publicKey: target.ephemeralPublicKey, salt: salt))

        let (iKey, iCode) = try initiator.completePairing(remotePublicKey: target.ephemeralPublicKey, isInitiator: true, code: "123456")
        let (tKey, tCode) = try target.completePairing(remotePublicKey: initiator.ephemeralPublicKey, isInitiator: false, code: "123456")
        #expect(iKey.withUnsafeBytes { Data($0) }.hexString == "8088860b8ecd246dbb52966bba419592f44ab2da96dec0d03725257384cdb83f")
        #expect(tKey == iKey)
        #expect(iCode == "885454")
        #expect(tCode == "885454")

        let proof = PairingSession.generateConfirmationProof(
            pairKey: iKey,
            initiatorId: UUID(uuidString: "550E8400-E29B-41D4-A716-446655440000")!,
            targetId: UUID(uuidString: "4D967C79-47DC-4E1F-A3BD-D3160B082DA7")!
        )
        #expect(proof.hexString == "b4bb2c3b5b26e686aba290b1e6469b756684cb6f131b355f106905140204c23b")
    }

    @Test("Confirmation proof uses lowercase canonical UUID strings")
    func confirmationProofUsesLowercaseCanonicalUUIDStrings() throws {
        let pairKey = SymmetricKey(data: Data(repeating: 0x2A, count: 32))
        let initiatorId = try #require(UUID(uuidString: "550e8400-e29b-41d4-a716-446655440000"))
        let targetId = try #require(UUID(uuidString: "4d967c79-47dc-4e1f-a3bd-d3160b082da7"))

        let proof = PairingSession.generateConfirmationProof(
            pairKey: pairKey,
            initiatorId: initiatorId,
            targetId: targetId
        )

        let expectedMessage = "confirm550e8400-e29b-41d4-a716-4466554400004d967c79-47dc-4e1f-a3bd-d3160b082da7"
        let expected = Data(HMAC<SHA256>.authenticationCode(for: Data(expectedMessage.utf8), using: pairKey))
        #expect(proof == expected)
    }
    
    @Test("Clip envelope round-trip")
    func clipEnvelope() throws {
        let payload = ClipPayload(id: UUID(), type: .text, createdAt: Date(), text: "secret message", previewText: "secret", contentHash: "hash123", sourceDeviceName: "Mac")
        let key = SymmetricKey(size: .bits256)
        
        let recipient = UUID()
        let envelope = try ClipEnvelope.seal(payload: payload, purpose: .clip, sourceDeviceId: UUID(), recipientDeviceId: recipient, pairKey: key)
        
        let opened = try envelope.open(ClipPayload.self, purpose: .clip, recipientDeviceId: recipient, pairKey: key)
        #expect(opened.text == "secret message")
        
        let wrongKey = SymmetricKey(size: .bits256)
        #expect(throws: EnvelopeError.decryptionFailed) {
            try envelope.open(ClipPayload.self, purpose: .clip, recipientDeviceId: recipient, pairKey: wrongKey)
        }
    }
    
    @Test("HTTP Codec parse request")
    func httpCodec() throws {
        let reqString = "POST /v1/clip HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello"
        let data = Data(reqString.utf8)
        let request = try HTTPCodec.parseRequest(data)
        
        #expect(request.method == "POST")
        #expect(request.path == "/v1/clip")
        #expect(request.headers["content-length"] == "5")
        #expect(String(data: request.body, encoding: .utf8) == "hello")
    }

    private func textPayload(_ text: String) -> ClipPayload {
        ClipPayload(
            id: UUID(), type: .text, createdAt: Date(), text: text,
            previewText: text, contentHash: "ignored", sourceDeviceName: "Phone"
        )
    }

    @Test("a clip that the next one overtook is listed, but does not replace it on the clipboard")
    @MainActor
    func overtakenClip() throws {
        let pasteboard = FakePasteboard()
        let store = try ClipStore(storageDirectory: try syncTemporaryDirectory())
        let receiver = ClipReceiver(store: store, pasteboard: pasteboard)
        let phone = UUID()
        let copiedAt = Date()

        _ = try receiver.receive(textPayload("copied second"), from: phone, sentAt: copiedAt.addingTimeInterval(2))
        _ = try receiver.receive(textPayload("copied first"), from: phone, sentAt: copiedAt)
        #expect(pasteboard.lastText == "copied second")
        #expect(store.items.map(\.text) == ["copied first", "copied second"])

        // Another device has an order, and a clock, of its own.
        _ = try receiver.receive(textPayload("from the PC"), from: UUID(), sentAt: copiedAt.addingTimeInterval(1))
        #expect(pasteboard.lastText == "from the PC")
        // The phone's clock was set back: that is no delay on the way.
        _ = try receiver.receive(textPayload("after the change"), from: phone, sentAt: copiedAt.addingTimeInterval(-60))
        #expect(pasteboard.lastText == "after the change")
    }

    @Test("a received clip that takes the place of an older one is no duplicate")
    @MainActor
    func clipReceiverAtTheCap() throws {
        let store = try ClipStore(storageDirectory: try syncTemporaryDirectory(), maxUnpinnedClips: 1)
        let receiver = ClipReceiver(store: store, pasteboard: FakePasteboard())
        func receive(_ text: String) throws -> ReceiveResult {
            try receiver.receive(textPayload(text), from: UUID(), sentAt: Date())
        }
        #expect(try receive("one") != .duplicate)
        #expect(try receive("two") != .duplicate)
        #expect(try receive("two") == .duplicate)
    }

    @Test("ClipReceiver text payload")
    @MainActor
    func clipReceiverText() throws {
        let pasteboard = FakePasteboard()
        let store = try ClipStore(storageDirectory: try syncTemporaryDirectory())
        let receiver = ClipReceiver(store: store, pasteboard: pasteboard)
        
        let payload = ClipPayload(id: UUID(), type: .text, createdAt: Date(), text: "hello net", previewText: "hello net", contentHash: "hashnet", sourceDeviceName: "Phone")
        let result = try receiver.receive(payload, from: UUID(), sentAt: Date())
        
        if case .added(let clip) = result {
            #expect(clip.text == "hello net")
        } else {
            Issue.record("Expected added")
        }
        
        let items = store.items
        #expect(items.count == 1)
        #expect(items[0].text == "hello net")
        #expect(pasteboard.lastText == "hello net")
    }

    @Test("ClipReceiver rejects an undecodable image without storing it or touching the pasteboard")
    @MainActor
    func receiveUndecodableImageIsRejectedAndNotStored() async throws {
        let pasteboard = FakePasteboard()
        let storage = try syncTemporaryDirectory()
        let store = try ClipStore(storageDirectory: storage)
        let receiver = ClipReceiver(store: store, pasteboard: pasteboard)
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
        bytes += (0..<32).map { _ in UInt8.random(in: 0...255) }
        let payload = ClipPayload(
            id: UUID(), type: .image, createdAt: Date(), text: nil,
            imageBase64: Data(bytes).base64EncodedString(), imageExtension: "png",
            previewText: "Image", contentHash: "ignored", sourceDeviceName: "Phone"
        )

        #expect(throws: (any Error).self) { try receiver.receive(payload, from: UUID(), sentAt: Date()) }

        #expect(store.items.isEmpty)
        let images = try FileManager.default.contentsOfDirectory(atPath: storage.appendingPathComponent("Images").path)
        #expect(images.isEmpty)
        #expect(pasteboard.clearCount == 0)
        #expect(pasteboard.lastImageData == nil)
    }

    @Test("ClipReceiver stores a decodable image and writes it to the pasteboard")
    @MainActor
    func receiveValidImageIsStored() async throws {
        let pasteboard = FakePasteboard()
        let store = try ClipStore(storageDirectory: try syncTemporaryDirectory())
        let receiver = ClipReceiver(store: store, pasteboard: pasteboard)
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
        let payload = ClipPayload(
            id: UUID(), type: .image, createdAt: Date(), text: nil,
            imageBase64: png.base64EncodedString(), imageExtension: "PNG",
            previewText: "Image", contentHash: "ignored", sourceDeviceName: "Phone"
        )

        let result = try receiver.receive(payload, from: UUID(), sentAt: Date())

        guard case .added(let clip) = result else {
            Issue.record("Expected added")
            return
        }
        #expect(clip.imagePath?.hasSuffix(".png") == true)
        #expect(pasteboard.lastImageData == png)
    }

    @Test("ClipReceiver marks its pasteboard write as seen, so the monitor does not capture it")
    @MainActor
    func receivedClipIsNotCapturedAsLocalCopy() throws {
        let pasteboard = FakePasteboard()
        let store = try ClipStore(storageDirectory: try syncTemporaryDirectory())
        let monitor = ClipboardMonitor(pasteboard: pasteboard, store: store)
        let receiver = ClipReceiver(store: store, pasteboard: pasteboard, monitor: monitor)
        let payload = ClipPayload(id: UUID(), type: .text, createdAt: Date(), text: "from phone", previewText: "from phone", contentHash: "ignored", sourceDeviceName: "Phone")

        _ = try receiver.receive(payload, from: UUID(), sentAt: Date())
        #expect(pasteboard.changeCount == 1)
        #expect(try monitor.poll() == nil)

        pasteboard.changeCount += 1
        pasteboard.snapshot = ClipboardSnapshot(text: "typed", imageData: nil)
        #expect(try monitor.poll()?.text == "typed")
    }

    @Test("ClipSender broadcast")
    func clipSenderBroadcast() async throws {
        let pairedStore = try PairedDeviceStore(storageURL: try syncTemporaryDirectory().appendingPathComponent("keys.json"), keyStorage: FakePairKeyStorage())
        let transport = FakePeerTransport()
        let myId = UUID()
        let sender = ClipSender(identity: DeviceIdentity(id: myId, name: "Mac"), pairedStore: pairedStore, transport: transport, storageDirectory: try syncTemporaryDirectory())
        
        let peerId = UUID()
        let key = SymmetricKey(size: .bits256)
        try await pairedStore.addDevice(PairedDevice(id: peerId, name: "Phone"), key: key)
        
        let clip = ClipItem(type: .text, createdAt: Date(), text: "broadcast", previewText: "broadcast", contentHash: "123")
        let peer = Peer(id: peerId, name: "Phone", host: "10.0.0.1", port: 8080)
        
        let deliveries = try await sender.broadcast(clip: clip, to: [peer])

        #expect(transport.sentRequests.count == 1)
        #expect(transport.sentRequests[0].1.id == peerId)
        #expect(deliveries == [ClipDelivery(deviceId: peerId, deviceName: "Phone", outcome: .delivered)])

        let selfPeer = Peer(id: myId, name: "Mac", host: "10.0.0.2", port: 8080)
        #expect(try await sender.broadcast(clip: clip, to: [selfPeer, peer]) == deliveries)
        #expect(transport.sentRequests.count == 2)
    }

    @Test("ClipSender seals for the recipient and skips peers that need an update")
    func clipSenderSealsForRecipientAndSkipsOutdatedPeers() async throws {
        let pairedStore = try PairedDeviceStore(storageURL: try syncTemporaryDirectory().appendingPathComponent("keys.json"), keyStorage: FakePairKeyStorage())
        let transport = FakePeerTransport()
        let myId = UUID()
        let sender = ClipSender(identity: DeviceIdentity(id: myId, name: "Mac"), pairedStore: pairedStore, transport: transport, storageDirectory: try syncTemporaryDirectory())

        let currentId = UUID()
        let outdatedId = UUID()
        let key = SymmetricKey(size: .bits256)
        try await pairedStore.addDevice(PairedDevice(id: currentId, name: "Phone"), key: key)
        try await pairedStore.addDevice(PairedDevice(id: outdatedId, name: "Old"), key: key)

        let clip = ClipItem(type: .text, createdAt: Date(), text: "hi", previewText: "hi", contentHash: "123")
        let deliveries = try await sender.broadcast(clip: clip, to: [
            Peer(id: currentId, name: "Phone", host: "10.0.0.1", port: 8080),
            Peer(id: outdatedId, name: "Old", host: "10.0.0.2", port: 8080, protocolVersion: 1),
        ])

        #expect(transport.sentRequests.count == 1)
        #expect(transport.sentRequests[0].1.id == currentId)
        #expect(deliveries.map(\.deviceName) == ["Phone", "Old"])
        #expect(deliveries.map(\.outcome) == [.delivered, .needsUpdate])

        let request = try HTTPCodec.parseRequest(transport.sentRequests[0].0)
        let envelope = try JSONDecoder().decode(ClipEnvelope.self, from: request.body)
        #expect(envelope.v == 2)
        let opened = try envelope.open(ClipPayload.self, purpose: .clip, recipientDeviceId: currentId, pairKey: key)
        #expect(opened.text == "hi")
    }

    @Test("ClipSender tells apart why a clip did not arrive", arguments: [
        (426, #"{"status":"upgradeRequired","minVersion":2}"#, .needsUpdate),
        (401, "Unauthorized", .refused),
        (400, #"{"status":"stale"}"#, .clockOutOfSync),
        (400, "Bad Request", .rejected),
        (500, "Nope", .rejected),
        (nil, "", .unreachable),
    ] as [(Int?, String, ClipDeliveryOutcome)])
    func clipSenderTellsWhy(statusCode: Int?, body: String, outcome: ClipDeliveryOutcome) async throws {
        let pairedStore = try PairedDeviceStore(storageURL: try syncTemporaryDirectory().appendingPathComponent("keys.json"), keyStorage: FakePairKeyStorage())
        let transport = FakePeerTransport()
        if let statusCode {
            transport.responseData = HTTPCodec.encodeResponse(HTTPResponse(statusCode: statusCode, headers: [:], body: Data(body.utf8)))
        } else {
            transport.shouldFail = true
        }
        let sender = ClipSender(identity: DeviceIdentity(id: UUID(), name: "Mac"), pairedStore: pairedStore, transport: transport, storageDirectory: try syncTemporaryDirectory())
        let peerId = UUID()
        try await pairedStore.addDevice(PairedDevice(id: peerId, name: "Phone"), key: SymmetricKey(size: .bits256))

        let clip = ClipItem(type: .text, createdAt: Date(), text: "hi", previewText: "hi", contentHash: "123")
        let deliveries = try await sender.broadcast(clip: clip, to: [Peer(id: peerId, name: "Phone", host: "10.0.0.1", port: 8080)])
        #expect(deliveries == [ClipDelivery(deviceId: peerId, deviceName: "Phone", outcome: outcome)])
    }

    @Test("a clip that no device would take in is not sent")
    func clipTooLarge() async throws {
        let pairedStore = try PairedDeviceStore(storageURL: try syncTemporaryDirectory().appendingPathComponent("keys.json"), keyStorage: FakePairKeyStorage())
        let transport = FakePeerTransport()
        let sender = ClipSender(identity: DeviceIdentity(id: UUID(), name: "Mac"), pairedStore: pairedStore, transport: transport, storageDirectory: try syncTemporaryDirectory())
        let peerId = UUID()
        try await pairedStore.addDevice(PairedDevice(id: peerId, name: "Phone"), key: SymmetricKey(size: .bits256))

        let text = String(repeating: "a", count: HTTPCodec.maxBodySize * 3 / 4)
        let clip = ClipItem(type: .text, createdAt: Date(), text: text, previewText: "a", contentHash: "123")
        let deliveries = try await sender.broadcast(clip: clip, to: [Peer(id: peerId, name: "Phone", host: "10.0.0.1", port: 8080)])
        #expect(ClipDelivery.message(deliveries) == "Not sent to Phone. The clip is too large. Send it as a file instead.")
        #expect(transport.sentRequests.isEmpty)
    }

    @Test("the user is told where a clip went, and where not and why")
    func deliveryMessage() {
        func message(_ outcomes: KeyValuePairs<String, ClipDeliveryOutcome>) -> String {
            ClipDelivery.message(outcomes.map { ClipDelivery(deviceId: UUID(), deviceName: $0.key, outcome: $0.value) })
        }
        #expect(message(["Phone": .delivered]) == "Sent to Phone.")
        #expect(message(["Phone": .delivered, "Desk PC": .delivered, "Tablet": .delivered]) == "Sent to Phone, Desk PC and Tablet.")
        #expect(message(["Phone": .unreachable]) == "Not sent to Phone. It could not be reached.")
        #expect(
            message(["Phone": .unreachable, "Desk PC": .delivered])
                == "Sent to Desk PC. Not sent to Phone. It could not be reached."
        )
    }

    @Test("ClipSender stamps sentAt into every clip it seals")
    func clipSenderStampsSentAt() async throws {
        let pairedStore = try PairedDeviceStore(storageURL: try syncTemporaryDirectory().appendingPathComponent("keys.json"), keyStorage: FakePairKeyStorage())
        let transport = FakePeerTransport()
        let sender = ClipSender(identity: DeviceIdentity(id: UUID(), name: "Mac"), pairedStore: pairedStore, transport: transport, storageDirectory: try syncTemporaryDirectory())
        let peerId = UUID()
        let key = SymmetricKey(size: .bits256)
        try await pairedStore.addDevice(PairedDevice(id: peerId, name: "Phone"), key: key)

        let clip = ClipItem(type: .text, createdAt: Date(timeIntervalSince1970: 0), text: "hi", previewText: "hi", contentHash: "123")
        _ = try await sender.broadcast(clip: clip, to: [Peer(id: peerId, name: "Phone", host: "10.0.0.1", port: 8080)])
        let request = try HTTPCodec.parseRequest(transport.sentRequests[0].0)
        let envelope = try JSONDecoder().decode(ClipEnvelope.self, from: request.body)
        let opened = try envelope.openStamped(ClipPayload.self, purpose: .clip, recipientDeviceId: peerId, pairKey: key)
        #expect(abs(opened.sentAt.timeIntervalSinceNow) < 5)
    }
}

private final class FakePasteboard: PasteboardClient, @unchecked Sendable {
    var changeCount = 0
    var snapshot = ClipboardSnapshot(text: nil, imageData: nil)
    var clearCount = 0
    var lastText: String?
    var lastImageData: Data?

    func currentChangeCount() -> Int {
        changeCount
    }

    func readSnapshot() -> ClipboardSnapshot {
        snapshot
    }

    func clearContents() {
        clearCount += 1
        changeCount += 1
        lastText = nil
        lastImageData = nil
        snapshot = ClipboardSnapshot(text: nil, imageData: nil)
    }

    func writeText(_ text: String) {
        lastText = text
        snapshot.text = text
    }

    func writeImageData(_ data: Data) {
        lastImageData = data
        snapshot.imageData = data
    }
}

private final class FakePairKeyStorage: PairKeyStorage, @unchecked Sendable {
    var keys: [UUID: SymmetricKey] = [:]
    
    func storeKey(_ key: SymmetricKey, for deviceId: UUID) throws {
        keys[deviceId] = key
    }
    
    func getKey(for deviceId: UUID) throws -> SymmetricKey? {
        keys[deviceId]
    }
    
    func deleteKey(for deviceId: UUID) throws {
        keys[deviceId] = nil
    }
}

private final class FakePeerTransport: PeerTransport, @unchecked Sendable {
    var sentRequests: [(Data, Peer)] = []
    var shouldFail: Bool = false
    var responseData = HTTPCodec.encodeResponse(
        HTTPResponse(statusCode: 200, headers: [:], body: Data("OK".utf8))
    )
    
    func send(_ data: Data, to peer: Peer, timeout: TimeInterval) async throws -> Data {
        if shouldFail { throw URLError(.cannotConnectToHost) }
        sentRequests.append((data, peer))
        return responseData
    }
}

private func syncTemporaryDirectory() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }

    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
