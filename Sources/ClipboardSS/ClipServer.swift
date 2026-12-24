import CryptoKit
import Foundation
import Network
import ClipboardCore

public final class ClipServer: @unchecked Sendable {
    private let receiver: ClipReceiver
    private let pairingCoordinator: PairingCoordinator
    private let identity: DeviceIdentity
    private let fileReceiver: FileReceiver?
    /// Shared with the `FileReceiver` in production (one guard per process).
    private let replayGuard: ReplayGuard
    private let listenerQueue = DispatchQueue(label: "com.local.ClipboardSS.ClipServer.listener")
    private var listener: NWListener?
    private var retryWorkItem: DispatchWorkItem?
    private var isStarted = false
    private var failureCount = 0
    private let port: NWEndpoint.Port
    private let advertisesService: Bool
    /// How long an accepted connection may take to deliver one complete request.
    private let requestDeadline: TimeInterval
    /// Connections being read or answered; only touched on `listenerQueue`.
    private var openConnections = 0
    /// More than this at once is no device syncing: they are closed unread.
    static let maxConnections = 64
    /// Called for every request a paired device proved itself with (a ping, a clip or a file
    /// request), with the address it came from.
    public var onAuthenticatedContact: (@Sendable (_ deviceId: UUID, _ remoteHost: String) -> Void)?
    /// Called for every clip taken from a paired device.
    public var onClipReceived: (@Sendable (_ deviceId: UUID, _ type: ClipType) -> Void)?

    public init(
        identity: DeviceIdentity,
        receiver: ClipReceiver,
        pairingCoordinator: PairingCoordinator,
        fileReceiver: FileReceiver? = nil,
        replayGuard: ReplayGuard = ReplayGuard(),
        port: NWEndpoint.Port = 51888,
        advertisesService: Bool = true,
        requestDeadline: TimeInterval = 15
    ) throws {
        self.identity = identity
        self.receiver = receiver
        self.pairingCoordinator = pairingCoordinator
        self.fileReceiver = fileReceiver
        self.replayGuard = replayGuard
        self.port = port
        self.advertisesService = advertisesService
        self.requestDeadline = requestDeadline
        self.listener = nil
        self.listener = try makeListener()
    }

    public func start() {
        listenerQueue.async { [weak self] in
            guard let self, !self.isStarted else { return }
            self.isStarted = true
            self.startPreparedListener()
        }
    }

    public func stop() {
        listenerQueue.async { [weak self] in
            guard let self else { return }
            self.isStarted = false
            self.failureCount = 0
            self.retryWorkItem?.cancel()
            self.retryWorkItem = nil
            let current = self.listener
            self.listener = nil
            current?.cancel()
        }
    }

    /// The port the listener is bound to, once it is ready (tests use an ephemeral port).
    var boundPort: NWEndpoint.Port? {
        listenerQueue.sync { listener?.port }
    }

    static func retryDelaySeconds(failureCount: Int) -> Int {
        var delay = 1
        for _ in 1..<max(1, failureCount) {
            delay = min(delay * 2, 30)
        }
        return delay
    }

    private func makeListener() throws -> NWListener {
        let listener = try NWListener(using: .tcp, on: port)
        if advertisesService {
            var txt = NWTXTRecord()
            txt["deviceId"] = identity.id.uuidString
            txt["deviceName"] = Self.bonjourSafeTXTValue(identity.name)
            txt["v"] = "\(ClipEnvelope.currentVersion)"

            listener.service = NWListener.Service(
                name: identity.id.uuidString,
                type: "_clipboardss._tcp",
                domain: "local",
                txtRecord: txt
            )
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            self.handleListenerState(state, for: listener)
        }
        return listener
    }

    private func startPreparedListener() {
        guard isStarted else { return }
        if listener == nil {
            do {
                listener = try makeListener()
            } catch {
                failureCount += 1
                logToFile("ClipServer: Could not recreate listener: \(error)")
                scheduleRestart()
                return
            }
        }

        logToFile("ClipServer: Starting listener on TCP \(port)")
        listener?.start(queue: listenerQueue)
    }

    private func handleListenerState(_ state: NWListener.State, for current: NWListener) {
        guard listener === current else { return }
        switch state {
        case .ready:
            failureCount = 0
            logToFile("ClipServer: Listener ready on TCP \(current.port.map { "\($0)" } ?? "?")")
        case .waiting(let error):
            logToFile("ClipServer: Listener waiting for network: \(error)")
        case .failed(let error):
            logToFile("ClipServer: Listener failed: \(error); scheduling recovery")
            listener = nil
            current.cancel()
            failureCount += 1
            scheduleRestart()
        case .cancelled:
            logToFile("ClipServer: Listener cancelled")
        case .setup:
            break
        @unknown default:
            break
        }
    }

    private func scheduleRestart() {
        guard isStarted, retryWorkItem == nil else { return }
        let delay = Self.retryDelaySeconds(failureCount: failureCount)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWorkItem = nil
            self.startPreparedListener()
        }
        retryWorkItem = workItem
        listenerQueue.asyncAfter(deadline: .now() + .seconds(delay), execute: workItem)
    }
    
    /// Largest chunk requested from the socket per receive call.
    static let receiveChunkSize = 64 * 1024

    /// What has arrived on one connection. Its receives run one after another; only `settle` is
    /// also called from elsewhere.
    final class IncomingRequest: @unchecked Sendable {
        var reader = HTTPRequestReader()
        private let lock = NSLock()
        private var isSettled = false

        /// True only for the first caller: the request is complete, unreadable, or was too slow.
        func settle() -> Bool {
            lock.withLock {
                defer { isSettled = true }
                return !isSettled
            }
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        guard openConnections < Self.maxConnections else {
            logToFile("ClipServer: Too many connections; closing the one from \(connection.endpoint)")
            connection.cancel()
            return
        }
        openConnections += 1
        logToFile("ClipServer: Accepted incoming connection from \(connection.endpoint)")
        // Every connection ends in `.cancelled`: answered, refused, too slow or failed.
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed:
                connection?.cancel()
            case .cancelled:
                connection?.stateUpdateHandler = nil
                self?.connectionEnded()
            default:
                break
            }
        }

        let incoming = IncomingRequest()
        connection.start(queue: .global())
        Self.startDeadline(requestDeadline, for: incoming) {
            logToFile("ClipServer: No complete request within deadline; closing connection")
            connection.cancel()
        }
        receive(incoming, on: connection)
    }

    /// Calls `close` if the request is not complete in time. Holds the request weakly: what has arrived of it (4 MB
    /// for each chunk of a file) would otherwise stay in memory until the deadline, long after it was answered.
    static func startDeadline(
        _ seconds: TimeInterval,
        for incoming: IncomingRequest,
        close: @escaping @Sendable () -> Void
    ) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak incoming] in
            guard let incoming, incoming.settle() else { return }
            close()
        }
    }

    private func connectionEnded() {
        listenerQueue.async { self.openConnections -= 1 }
    }

    private func receive(_ incoming: IncomingRequest, on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveChunkSize) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                if let error { logToFile("ClipServer: Connection receive error: \(error)") }
                _ = incoming.settle()
                connection.cancel()
                return
            }
            do {
                if let request = try incoming.reader.append(data ?? Data()) {
                    // Not settled here: the deadline already closed this connection.
                    guard incoming.settle() else { return }
                    logToFile("ClipServer: Successfully parsed request \(request.method) \(request.path)")
                    self.handleRequest(request, on: connection)
                } else if isComplete {
                    logToFile("ClipServer: Connection closed before full request was received")
                    _ = incoming.settle()
                    connection.cancel()
                } else {
                    self.receive(incoming, on: connection)
                }
            } catch {
                guard incoming.settle() else { return }
                logToFile("ClipServer: Refused a request: \(error)")
                self.sendResponse(Self.response(toUnreadable: error), on: connection)
            }
        }
    }

    private static func response(toUnreadable error: Error) -> HTTPResponse {
        switch error {
        case HTTPCodecError.payloadTooLarge: textResponse(413, "Payload Too Large")
        case HTTPCodecError.headersTooLarge: textResponse(431, "Request Header Fields Too Large")
        default: textResponse(400, "Bad Request")
        }
    }

    private static func textResponse(_ statusCode: Int, _ text: String) -> HTTPResponse {
        HTTPResponse(statusCode: statusCode, headers: [:], body: Data(text.utf8))
    }

    private func handleRequest(_ request: HTTPRequest, on connection: NWConnection) {
        let remoteHost = Self.remoteHost(from: connection.endpoint)
        Task { self.sendResponse(await self.respond(to: request, from: remoteHost), on: connection) }
    }

    /// Answers one request. Everything but `GET /v1/id` is a `POST`.
    func respond(to request: HTTPRequest, from remoteHost: String) async -> HTTPResponse {
        switch (request.method, request.path) {
        case ("GET", "/v1/id"):
            return HTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: Self.identityResponseBody(id: identity.id, name: identity.name)
            )
        case ("POST", LivenessPing.path):
            let result = await LivenessPing.respond(
                body: request.body,
                localDeviceId: identity.id,
                pairedStore: pairingCoordinator.pairedStore,
                replayGuard: replayGuard
            )
            // A pong is only sealed for a ping that opened with the pair key.
            if result.statusCode == 200, let envelope = Self.decodeEnvelope(request.body) {
                onAuthenticatedContact?(envelope.sourceDeviceId, remoteHost)
            }
            return Self.jsonResponse(result)
        case ("POST", "/v1/clip"):
            return await handleClipRequest(body: request.body, remoteHost: remoteHost)
        case ("POST", let path) where path.hasPrefix("/v1/pair/"):
            // Pairing is plaintext JSON. The request deadline only covers receiving the request,
            // so a `/v1/pair/confirm` held up to 60 s for the user still gets its answer.
            return await pairingCoordinator.respond(toPairRequest: request, remoteHost: remoteHost)
        case ("POST", let path) where path.hasPrefix("/v1/file/"):
            return await handleFileRequest(request, remoteHost: remoteHost)
        default:
            logToFile("ClipServer: 404 Not Found \(request.method) \(request.path)")
            return Self.textResponse(404, "Not Found")
        }
    }

    /// `POST /v1/clip`: version → pairing → AEAD open → replay guard → pasteboard/store.
    func handleClipRequest(body: Data, remoteHost: String? = nil) async -> HTTPResponse {
        do {
            let envelope = try JSONDecoder().decode(ClipEnvelope.self, from: body)
            guard envelope.v == ClipEnvelope.currentVersion else {
                logToFile("ClipServer: Clip envelope v\(envelope.v) refused; upgrade required")
                return Self.jsonResponse(.upgradeRequired)
            }

            let storedKey: SymmetricKey?
            do {
                storedKey = try await pairingCoordinator.pairedStore.getKey(for: envelope.sourceDeviceId)
            } catch {
                logToFile("ClipServer: Clipboard receive denied, the keys of the paired devices are locked")
                return Self.jsonResponse(.locked)
            }
            guard let key = storedKey else {
                logToFile("ClipServer: Clipboard receive denied, sender not paired: \(envelope.sourceDeviceId.uuidString)")
                return HTTPResponse(statusCode: 401, headers: [:], body: Data("Unauthorized".utf8))
            }
            guard await pairingCoordinator.pairedStore.isConnected(envelope.sourceDeviceId) else {
                return HTTPResponse(statusCode: 401, headers: [:], body: Data("Unauthorized".utf8))
            }

            let opened = try envelope.openStamped(
                ClipPayload.self,
                purpose: .clip,
                recipientDeviceId: identity.id,
                pairKey: key
            )
            let check = await replayGuard.check(sourceDeviceId: envelope.sourceDeviceId, nonce: envelope.nonce, sentAt: opened.sentAt)
            if let rejection = FileTransferResponse.rejection(for: check) {
                logToFile("ClipServer: Clip refused by replay guard: \(check)")
                return Self.jsonResponse(rejection)
            }

            if let remoteHost { onAuthenticatedContact?(envelope.sourceDeviceId, remoteHost) }
            let result = try await receiver.receive(opened.payload, from: envelope.sourceDeviceId, sentAt: opened.sentAt)
            onClipReceived?(envelope.sourceDeviceId, opened.payload.type)
            let status = (result == .duplicate) ? "duplicate" : "ok"
            return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{\"status\":\"\(status)\"}".utf8))
        } catch {
            logToFile("ClipServer: Failed to process inbound clip: \(error)")
            return HTTPResponse(statusCode: 400, headers: [:], body: Data("Bad Request".utf8))
        }
    }

    private func handleFileRequest(_ request: HTTPRequest, remoteHost: String) async -> HTTPResponse {
        guard let fileReceiver else { return Self.textResponse(404, "Not Found") }
        let result: FileTransferResponse
        if request.path == "/v1/file/chunk" {
            result = await fileReceiver.handleChunk(
                transferId: request.headers["x-transfer-id"] ?? "",
                chunkIndex: Int(request.headers["x-chunk-index"] ?? "") ?? -1,
                body: request.body
            )
        } else {
            let envelope = Self.decodeEnvelope(request.body)
            switch (request.path, envelope) {
            case let ("/v1/file/offer", envelope?): result = await fileReceiver.handleOffer(envelope: envelope)
            case let ("/v1/file/finish", envelope?): result = await fileReceiver.handleFinish(envelope: envelope)
            case let ("/v1/file/cancel", envelope?): result = await fileReceiver.handleCancel(envelope: envelope)
            case ("/v1/file/offer", nil), ("/v1/file/finish", nil), ("/v1/file/cancel", nil):
                result = FileTransferResponse(statusCode: 400, body: Data("{}".utf8))
            default:
                result = FileTransferResponse(statusCode: 404, body: Data("{}".utf8))
            }
        }
        if let deviceId = result.authenticatedDeviceId { onAuthenticatedContact?(deviceId, remoteHost) }
        return Self.jsonResponse(result)
    }

    private static func jsonResponse(_ response: FileTransferResponse) -> HTTPResponse {
        HTTPResponse(statusCode: response.statusCode, headers: ["Content-Type": "application/json"], body: response.body)
    }

    static func decodeEnvelope(_ body: Data) -> ClipEnvelope? {
        try? JSONDecoder().decode(ClipEnvelope.self, from: body)
    }
    
    /// Some Android mDNS/NsdManager stacks silently fail to resolve services whose
    /// Bonjour TXT records contain multi-byte UTF-8 (e.g. the curly apostrophe macOS
    /// uses in default computer names like "Leonardo's MacBook"), hiding the service
    /// from discovery entirely rather than just mangling the display name.
    /// The full name is told when pairing.
    static func bonjourSafeTXTValue(_ value: String) -> String {
        let straightened = value
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")

        let ascii = String(String.UnicodeScalarView(straightened.unicodeScalars.filter { $0.isASCII }))
        return ascii.allSatisfy(\.isWhitespace) ? "Mac" : ascii
    }

    static func identityResponseBody(id: UUID, name: String) -> Data {
        let dict: [String: Any] = ["deviceId": id.uuidString, "deviceName": name, "v": ClipEnvelope.currentVersion]
        return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    }

    static func remoteHost(from endpoint: NWEndpoint) -> String {
        if case let .hostPort(host, _) = endpoint {
            let value: String
            switch host {
            case .ipv4(let address):
                value = "\(address)"
            case .ipv6(let address):
                value = "\(address)"
            case .name(let name, _):
                value = name
            @unknown default:
                value = "\(host)"
            }
            return value.components(separatedBy: "%").first ?? value
        }
        return "\(endpoint)"
    }

    private func sendResponse(_ response: HTTPResponse, on connection: NWConnection) {
        logToFile("ClipServer: Sending HTTP response \(response.statusCode) (\(response.body.count) bytes)")
        let data = HTTPCodec.encodeResponse(response)
        connection.send(content: data, completion: .contentProcessed { error in
            if let error = error {
                logToFile("ClipServer: Failed to send response: \(error)")
            } else {
                logToFile("ClipServer: Successfully sent response, cancelling connection")
            }
            connection.cancel()
        })
    }
}
