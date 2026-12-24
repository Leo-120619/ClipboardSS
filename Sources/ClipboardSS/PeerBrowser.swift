import Combine
import dnssd
import Foundation
import Network
import ClipboardCore

/// Finds devices running ClipboardSS on this network over Bonjour. Its listings are not
/// authenticated: they nominate devices, and only a pong or a pairing proves one.
@MainActor
public final class PeerBrowser: ObservableObject {
    @Published public private(set) var peers: [Peer] = []
    /// macOS does not let the app use the local network, so it can neither find nor reach a device.
    @Published public private(set) var isAccessDenied = false

    private nonisolated static let serviceType = "_clipboardss._tcp"
    private nonisolated static let domain = "local."

    private let identityId: UUID
    /// How long a device stays in `peers` after its listing disappeared. Listings flicker, for
    /// example while a device changes networks.
    private let gracePeriod: TimeInterval
    private var browser: NWBrowser?
    private var failureCount = 0
    private var restart: Task<Void, Never>?
    private var listed: [Peer] = []
    /// Devices whose listing disappeared, and when.
    private var vanished: [UUID: (peer: Peer, at: Date)] = [:]
    private var expiry: Task<Void, Never>?

    public init(identityId: UUID, gracePeriod: TimeInterval = 10) {
        self.identityId = identityId
        self.gracePeriod = gracePeriod
    }

    public func start() {
        stop()
        logToFile("PeerBrowser: starting")
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: Self.domain), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.update(from: results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.stateChanged(to: state) }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    public func stop() {
        restart?.cancel()
        restart = nil
        browser?.cancel()
        browser = nil
    }

    private func stateChanged(to state: NWBrowser.State) {
        logToFile("PeerBrowser: state changed to \(state)")
        switch state {
        case .ready:
            failureCount = 0
            setAccessDenied(false)
        case .waiting(let error):
            setAccessDenied(Self.isAccessDenied(error))
        case .failed(let error):
            setAccessDenied(Self.isAccessDenied(error))
            // It never recovers by itself, for example after the system's Bonjour service restarted.
            browser?.cancel()
            browser = nil
            failureCount += 1
            let delay = ClipServer.retryDelaySeconds(failureCount: failureCount)
            restart = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.start()
            }
        default:
            break
        }
    }

    private func setAccessDenied(_ denied: Bool) {
        if denied != isAccessDenied { isAccessDenied = denied }
    }

    static func isAccessDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return Int(code) == kDNSServiceErr_PolicyDenied }
        return false
    }

    private func update(from results: Set<NWBrowser.Result>) {
        update(listed: results.compactMap { result in
            guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let txt) = result.metadata else {
                logToFile("PeerBrowser: no TXT record for \(result.endpoint)")
                return nil
            }
            return Self.peer(serviceName: name, txt: txt.dictionary, identityId: identityId)
        })
    }

    /// Takes in everything the browser lists now.
    func update(listed found: [Peer], now: Date = Date()) {
        let foundIds = Set(found.map(\.id))
        for peer in listed where !foundIds.contains(peer.id) { vanished[peer.id] = (peer, now) }
        vanished = vanished.filter { !foundIds.contains($0.key) }
        listed = found
        publish(now: now)
    }

    private func publish(now: Date) {
        vanished = vanished.filter { now.timeIntervalSince($0.value.at) < gracePeriod }
        var byId = vanished.mapValues { $0.peer }
        for peer in listed { byId[peer.id] = peer }
        let next = byId.values.sorted { first, second in
            switch first.name.localizedCaseInsensitiveCompare(second.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: first.id.uuidString < second.id.uuidString
            }
        }
        if next != peers {
            logToFile("PeerBrowser: now \(next.map { "\($0.name) (\($0.id.uuidString))" }.joined(separator: ", "))")
            peers = next
        }

        expiry?.cancel()
        guard let oldest = vanished.values.map(\.at).min() else { return }
        let wait = gracePeriod - now.timeIntervalSince(oldest)
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.publish(now: Date())
        }
    }

    /// The address of the device behind a Bonjour service. A listing does not say it, and it can
    /// change while the listing stays, so it is found by connecting. nil when nothing answers in time.
    nonisolated static func address(ofService name: String, timeout: TimeInterval = 1) async -> String? {
        let parameters = NWParameters.tcp
        // Between two Macs IPv6 would mean link-local addresses, which are no use without their interface.
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(
            to: .service(name: name, type: serviceType, domain: domain, interface: nil),
            using: parameters
        )
        let (endpoints, continuation) = AsyncStream.makeStream(of: NWEndpoint.self)
        connection.stateUpdateHandler = { [weak connection] state in
            switch state {
            case .ready:
                if let endpoint = connection?.currentPath?.remoteEndpoint { continuation.yield(endpoint) }
                continuation.finish()
            case .waiting, .failed, .cancelled:
                continuation.finish()
            default:
                break
            }
        }
        connection.start(queue: .global())
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { connection.cancel() }
        var address: String?
        for await endpoint in endpoints {
            address = DeviceLinkTracker.nominableHost(ClipServer.remoteHost(from: endpoint))
        }
        connection.cancel()
        return address
    }

    static func peer(serviceName: String, txt: [String: String], identityId: UUID) -> Peer? {
        // Older peers are still listed (marked "needs update"), never hidden.
        guard let vStr = txtValue("v", in: txt), let version = Int(vStr), version >= 1,
              let deviceIdStr = txtValue("deviceId", in: txt),
              let deviceId = UUID(uuidString: deviceIdStr),
              deviceId != identityId else {
            return nil
        }

        let deviceName = txtValue("deviceName", in: txt).flatMap { $0.isEmpty ? nil : $0 } ?? serviceName
        return Peer(id: deviceId, name: deviceName, host: serviceName, port: 0, protocolVersion: version)
    }

    private static func txtValue(_ targetKey: String, in txt: [String: String]) -> String? {
        if let value = txt[targetKey] { return value }
        let lowerTarget = targetKey.lowercased()
        for (key, val) in txt {
            if key.lowercased() == lowerTarget {
                return val
            }
        }
        return nil
    }
}
