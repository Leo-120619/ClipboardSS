import ClipboardCore
import Foundation
import Network
import Testing
@testable import ClipboardSS

@Suite("Network peer transport")
struct NWPeerTransportTests {
    @Test("Bonjour peers with no numeric port connect through service endpoint")
    func bonjourPeerUsesServiceEndpointWhenPortIsZero() {
        let peer = Peer(
            id: UUID(),
            name: "Phone",
            host: "Phone Service",
            port: 0
        )

        let endpoint = NWPeerTransport.endpoint(for: peer)

        guard case .service(let name, let type, let domain, _) = endpoint else {
            Issue.record("Expected a service endpoint, got \(endpoint)")
            return
        }
        #expect(name == "Phone Service")
        #expect(type == "_clipboardss._tcp")
        #expect(domain == "local.")
    }

    @Test("a device that refuses the connection is reported at once, not after the timeout")
    func refusedConnection() async {
        // Nothing listens on port 1.
        let peer = Peer(id: UUID(), name: "Loopback", host: "127.0.0.1", port: 1)
        let started = Date()
        await #expect(throws: (any Error).self) {
            try await NWPeerTransport().send(Data("x".utf8), to: peer, timeout: 60)
        }
        #expect(Date().timeIntervalSince(started) < 30)
    }

    @Test("cancelling hangs up at once, not after the timeout")
    func cancelling() async throws {
        // It takes the request, but does not answer.
        let (listener, peer) = try await Self.startServer { _ in }
        defer { listener.cancel() }
        let started = Date()
        let sending = Task { try await NWPeerTransport().send(Data("x".utf8), to: peer, timeout: 60) }
        try await Task.sleep(for: .milliseconds(200))
        sending.cancel()
        await #expect(throws: (any Error).self) { try await sending.value }
        #expect(Date().timeIntervalSince(started) < 30)
    }

    @Test("Immediate responses are not misreported as timeouts")
    func immediateResponseIsNotReportedAsTimeout() async throws {
        // A loopback server that replies instantly. The receive handler cancels the
        // timeout task the moment the response arrives; a cancelled timeout must not
        // resolve the request as a failure. Run repeatedly to flush out the race that
        // previously made pairing fail intermittently.
        let response = HTTPResponse(statusCode: 200, headers: [:], body: Data("OK".utf8))
        let responseBytes = HTTPCodec.encodeResponse(response)
        let (listener, peer) = try await Self.startServer { connection in
            connection.send(content: responseBytes, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
        defer { listener.cancel() }

        let transport = NWPeerTransport()
        let request = HTTPRequest(method: "POST", path: "/v1/ping", headers: [:], body: Data())
        let requestBytes = HTTPCodec.encodeRequest(request, host: "127.0.0.1")

        for _ in 0..<25 {
            let received = try await transport.send(requestBytes, to: peer)
            let parsed = try HTTPCodec.parseResponse(received)
            #expect(parsed.statusCode == 200)
        }
    }

    /// A server on this Mac that hands each connection to `answer` once a request has arrived.
    private static func startServer(
        _ answer: @escaping @Sendable (NWConnection) -> Void
    ) async throws -> (listener: NWListener, peer: Peer) {
        let listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { _, _, _, _ in
                answer(connection)
            }
        }
        // Await the listener reaching `.ready`, at which point it has a bound port.
        final class ResumeGuard: @unchecked Sendable {
            private let lock = NSLock()
            private var didResume = false
            func claim() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if didResume { return false }
                didResume = true
                return true
            }
        }
        let guardState = ResumeGuard()
        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if guardState.claim() {
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let error):
                    if guardState.claim() {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }
        let port = try #require(readyPort == 0 ? nil : readyPort)
        return (listener, Peer(id: UUID(), name: "Loopback", host: "127.0.0.1", port: port))
    }
}
