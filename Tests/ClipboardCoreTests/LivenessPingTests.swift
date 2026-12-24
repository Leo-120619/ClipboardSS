import Foundation
import CryptoKit
import Testing
@testable import ClipboardCore

@Suite("Liveness ping")
struct LivenessPingTests {
    private let local = UUID()
    private let device = UUID()
    private let key = SymmetricKey(size: .bits256)

    /// A device that knows `local` under `key`, answering over an in-memory "wire".
    private func responder(
        id: UUID? = nil,
        key responderKey: SymmetricKey? = nil,
        guard replayGuard: ReplayGuard = ReplayGuard()
    ) async throws -> @Sendable (Data) async throws -> Data {
        let store = try await makePairedStore(peerId: local, key: responderKey ?? key)
        let deviceId = id ?? device
        return { requestData in
            let request = try HTTPCodec.parseRequest(requestData)
            if request.method == "GET", request.path == "/v1/id" {
                return Self.answer(200, #"{"deviceId":"\#(deviceId.uuidString)","deviceName":"Mac","v":2}"#)
            }
            #expect(request.method == "POST")
            #expect(request.path == LivenessPing.path)
            let result = await LivenessPing.respond(
                body: request.body,
                localDeviceId: deviceId,
                pairedStore: store,
                replayGuard: replayGuard
            )
            return HTTPCodec.encodeResponse(HTTPResponse(statusCode: result.statusCode, headers: [:], body: result.body))
        }
    }

    private static func answer(_ statusCode: Int, _ body: String) -> Data {
        HTTPCodec.encodeResponse(HTTPResponse(statusCode: statusCode, headers: [:], body: Data(body.utf8)))
    }

    private func ping(expecting deviceId: UUID? = nil, key pingKey: SymmetricKey? = nil, now: Date = Date(),
                      send: (Data) async throws -> Data) async -> PingOutcome {
        await LivenessPing.ping(
            host: "10.0.0.9",
            deviceId: deviceId ?? device,
            localDeviceId: local,
            pairKey: pingKey ?? key,
            now: now,
            send: send
        )
    }

    @Test("ping and pong purposes appear in the associated data")
    func purposesInAssociatedData() {
        let source = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let recipient = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        #expect(String(decoding: ClipEnvelope.associatedData(purpose: .ping, sourceDeviceId: source, recipientDeviceId: recipient), as: UTF8.self)
            == "ClipboardSS/2|ping|11111111-1111-1111-1111-111111111111|22222222-2222-2222-2222-222222222222")
        #expect(String(decoding: ClipEnvelope.associatedData(purpose: .pong, sourceDeviceId: source, recipientDeviceId: recipient), as: UTF8.self)
            == "ClipboardSS/2|pong|11111111-1111-1111-1111-111111111111|22222222-2222-2222-2222-222222222222")
    }

    @Test("ping and pong envelopes match the pinned vectors")
    func pinnedVectors() throws {
        let pairKey = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))
        let source = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let recipient = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let nonce = try ChaChaPoly.Nonce(data: Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]))
        for (purpose, expected) in [
            (EnvelopePurpose.ping, "127e1dfb0b3bc52649f874034b63d5fa53c0a4886a60a1"),
            (EnvelopePurpose.pong, "127e1dfb0b3bc535d219b680a4ddb08aac15ee49a426c4"),
        ] {
            let envelope = try ClipEnvelope.sealPlaintext(
                Data(#"{"a":1}"#.utf8), purpose: purpose, sourceDeviceId: source,
                recipientDeviceId: recipient, pairKey: pairKey, nonce: nonce
            )
            let bytes = try #require(Data(base64Encoded: envelope.ciphertext))
            #expect(bytes.map { String(format: "%02x", $0) }.joined() == expected)
        }
    }

    @Test("a valid pong from the paired device proves it alive")
    func validPongIsAlive() async throws {
        let send = try await responder()
        #expect(await ping(send: send) == .alive)
    }

    @Test("a device without our pair key is not paired, and never alive")
    func otherKeyIsNotPaired() async throws {
        let otherKey = SymmetricKey(size: .bits256)
        let unpaired = try await responder(key: otherKey)
        #expect(await ping(send: unpaired) == .notPaired)
        // Someone else at the device's old address has no pairing with us either, which says
        // nothing about the device.
        let stranger = try await responder(id: UUID(), key: otherKey)
        #expect(await ping(send: stranger) == .unverified)
        // Refuses, and does not say who it is.
        let silent = Self.answer(401, "")
        #expect(await ping { _ in silent } == .unverified)
    }

    @Test("a host says who it is")
    func identify() async throws {
        func identity(_ statusCode: Int, _ body: String) async -> Peer? {
            let answer = Self.answer(statusCode, body)
            return await LivenessPing.identify(host: "10.0.0.9") { _ in answer }
        }
        let paired = try await responder()
        let known = await LivenessPing.identify(host: "10.0.0.9", send: paired)
        #expect(known == Peer(id: device, name: "Mac", host: "10.0.0.9", port: 51888))
        let nobody = await LivenessPing.identify(host: "10.0.0.9") { _ in throw URLError(.cannotConnectToHost) }
        #expect(nobody == nil)
        #expect(await identity(200, "<html>A printer</html>") == nil)
        #expect(await identity(200, "{}") == nil)
        #expect(await identity(404, "") == nil)
        let old = await identity(200, #"{"deviceId":"\#(device.uuidString)","deviceName":"Old"}"#)
        #expect(old?.needsUpdate == true)
        let unnamed = await identity(200, #"{"deviceId":"\#(device.uuidString)","v":2}"#)
        #expect(unnamed?.name == "10.0.0.9")
    }

    @Test("a 200 that is not a pong, a 426 or a 400 stale is not alive")
    func nonPongResponses() {
        let body = Data(#"{"deviceId":"x","v":2}"#.utf8)
        #expect(LivenessPing.evaluatePong(statusCode: 200, body: body, pingNonce: "AAAAAAAAAAAAAAAB",
                                          deviceId: device, localDeviceId: local, pairKey: key) == .unverified)
        #expect(LivenessPing.evaluatePong(statusCode: 426, body: Data(), pingNonce: "AAAAAAAAAAAAAAAB",
                                          deviceId: device, localDeviceId: local, pairKey: key) == .upgradeRequired)
        #expect(LivenessPing.evaluatePong(statusCode: 401, body: Data(), pingNonce: "AAAAAAAAAAAAAAAB",
                                          deviceId: device, localDeviceId: local, pairKey: key) == .notPaired)
        #expect(LivenessPing.evaluatePong(statusCode: 400, body: Data(#"{"status":"stale"}"#.utf8), pingNonce: "AAAAAAAAAAAAAAAB",
                                          deviceId: device, localDeviceId: local, pairKey: key) == .clockSkew)
        #expect(LivenessPing.evaluatePong(statusCode: 400, body: Data("Bad Request".utf8), pingNonce: "AAAAAAAAAAAAAAAB",
                                          deviceId: device, localDeviceId: local, pairKey: key) == .unverified)
    }

    @Test("a 404 on /v1/ping is a v1 server: upgradeRequired")
    func notFoundIsUpgradeRequired() {
        #expect(LivenessPing.evaluatePong(statusCode: 404, body: Data("Not Found".utf8), pingNonce: "AAAAAAAAAAAAAAAB",
                                          deviceId: device, localDeviceId: local, pairKey: key) == .upgradeRequired)
    }

    @Test("a pong captured for an earlier ping does not answer a new one")
    func replayedPongIsUnverified() async throws {
        let send = try await responder()
        let captured = Captured()
        #expect(await ping { data in
            let response = try await send(data)
            await captured.set(response)
            return response
        } == .alive)
        let old = try #require(await captured.value)
        #expect(await ping { _ in old } == .unverified)
    }

    @Test("a pong from another paired device, or a stale pong, is not alive")
    func wrongSourceOrStalePong() throws {
        let nonce = Data((0..<12).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let other = UUID()
        let fromOther = try JSONEncoder().encode(ClipEnvelope.seal(
            payload: PongPayload(pingNonce: nonce), purpose: .pong, sourceDeviceId: other, recipientDeviceId: local, pairKey: key))
        #expect(LivenessPing.evaluatePong(statusCode: 200, body: fromOther, pingNonce: nonce,
                                          deviceId: device, localDeviceId: local, pairKey: key) == .unverified)

        let stale = try JSONEncoder().encode(ClipEnvelope.seal(
            payload: PongPayload(pingNonce: nonce), purpose: .pong, sourceDeviceId: device, recipientDeviceId: local,
            pairKey: key, sentAt: Date().addingTimeInterval(-301)))
        #expect(LivenessPing.evaluatePong(statusCode: 200, body: stale, pingNonce: nonce,
                                          deviceId: device, localDeviceId: local, pairKey: key) == .unverified)

        let fresh = try JSONEncoder().encode(ClipEnvelope.seal(
            payload: PongPayload(pingNonce: nonce), purpose: .pong, sourceDeviceId: device, recipientDeviceId: local,
            pairKey: key, sentAt: Date().addingTimeInterval(-240)))
        #expect(LivenessPing.evaluatePong(statusCode: 200, body: fresh, pingNonce: nonce,
                                          deviceId: device, localDeviceId: local, pairKey: key) == .alive)
    }

    @Test("the responder answers 426, 401, 400 stale and 409 replayed")
    func responderRejections() async throws {
        let store = try await makePairedStore(peerId: local, key: key)
        let replayGuard = ReplayGuard()
        func respond(_ envelope: ClipEnvelope) async throws -> Int {
            await LivenessPing.respond(body: try JSONEncoder().encode(envelope), localDeviceId: device,
                                       pairedStore: store, replayGuard: replayGuard).statusCode
        }
        let ping = try ClipEnvelope.seal(payload: PingPayload(), purpose: .ping, sourceDeviceId: local, recipientDeviceId: device, pairKey: key)

        let v1 = ClipEnvelope(v: 1, sourceDeviceId: local, nonce: ping.nonce, ciphertext: ping.ciphertext)
        #expect(try await respond(v1) == 426)
        let unpaired = try ClipEnvelope.seal(payload: PingPayload(), purpose: .ping, sourceDeviceId: UUID(), recipientDeviceId: device, pairKey: key)
        #expect(try await respond(unpaired) == 401)
        let clipPurpose = try ClipEnvelope.seal(payload: PingPayload(), purpose: .clip, sourceDeviceId: local, recipientDeviceId: device, pairKey: key)
        #expect(try await respond(clipPurpose) == 401)
        let stale = try ClipEnvelope.seal(payload: PingPayload(), purpose: .ping, sourceDeviceId: local, recipientDeviceId: device,
                                          pairKey: key, sentAt: Date().addingTimeInterval(-301))
        #expect(try await respond(stale) == 400)
        #expect(try await respond(ping) == 200)
        #expect(try await respond(ping) == 409)
    }

    @Test("a device whose keys are locked is not taken for one that was unpaired")
    func lockedKeys() async throws {
        let locked = try PairedDeviceStore(
            storageURL: temporaryDirectory().appendingPathComponent("devices.json"),
            keyStorage: LockedPairKeyStorage()
        )
        let ping = try ClipEnvelope.seal(payload: PingPayload(), purpose: .ping, sourceDeviceId: local, recipientDeviceId: device, pairKey: key)
        let response = await LivenessPing.respond(
            body: try JSONEncoder().encode(ping), localDeviceId: device, pairedStore: locked, replayGuard: ReplayGuard()
        )
        #expect(response == .locked)
        #expect(LivenessPing.evaluatePong(statusCode: response.statusCode, body: response.body, pingNonce: ping.nonce,
                                          deviceId: device, localDeviceId: local, pairKey: key) == .unverified)
    }
}

private actor Captured {
    var value: Data?
    func set(_ data: Data) { value = data }
}
