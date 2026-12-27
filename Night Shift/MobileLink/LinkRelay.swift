import AppKit
import CryptoKit
import Foundation
import Network
import OSLog

/// This Mac's line to the link relay, which is how a phone reaches it from another network.
///
/// A Mac behind a home router cannot be called; it can call out. So it keeps one connection open to
/// the relay, proves with its key that the route made from that key is its own, and is told about
/// each phone that dials the route. For each it opens a second connection and joins it to a
/// listener of its own on the loopback (`LinkServer`, `.relay`), where the phone's TLS ends — on
/// this Mac, under the same key as on the home network. What the relay carries it cannot read.
///
/// Only outgoing connections on 443, so nothing has to be set up in a router, and a network that
/// lets a browser through lets this through.
@MainActor
final class LinkRelay {
    enum State: Equatable {
        case off
        case connecting
        /// Reachable: phones dial `host`:`port`.
        case online(host: String, port: Int)
        /// No line to the relay right now; tried again by itself.
        case unreachable
    }

    private(set) var state: State = .off {
        didSet { if state != oldValue { onState?(state) } }
    }
    var onState: ((State) -> Void)?
    /// Whether to pick up a phone the relay calls by this tag — a stranger who keeps failing is not.
    var admits: ((String) -> Bool)?

    /// How long to wait after the first, second… failed attempt. Tests shorten it.
    var backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30), .seconds(60)]
    var pingEvery: Duration = .seconds(25)
    var pongWithin: Duration = .seconds(10)

    private let log = Logger(subsystem: "com.stepanok.bulava", category: "link-relay")
    private var target: (identity: LinkIdentity, url: URL, port: () -> UInt16?)?
    private var line: NWConnection?
    private var life: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var failures = 0
    private var tunnels: [ObjectIdentifier: LinkTunnel] = [:]
    /// The relay's tag for the phone behind each loopback connection, by that connection's port.
    private var tags: [UInt16: String] = [:]
    private var paths: NWPathMonitor?
    private var lastPath: String?
    private var wakeObserver: NSObjectProtocol?

    // MARK: On and off

    /// `port` is where the loopback listener is, asked for each phone: it can move.
    func start(identity: LinkIdentity, url: URL, port: @escaping () -> UInt16?) {
        guard target == nil else { return }
        target = (identity, url, port)
        failures = 0
        watchTheNetwork()
        connect()
    }

    /// Off at once: the line, and every phone that came through it.
    func stop() {
        target = nil
        retry?.cancel(); retry = nil
        dropLine()
        for tunnel in tunnels.values { tunnel.close() }
        tunnels = [:]
        tags = [:]
        paths?.cancel(); paths = nil
        lastPath = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        state = .off
    }

    /// The relay's tag for the phone whose loopback connection came from `port`; nil when nothing
    /// of ours opened it — then it is another program on this Mac, and not a phone at all.
    func tag(from port: UInt16) -> String? { tags[port] }

    // MARK: The line

    private func dropLine() {
        life?.cancel(); life = nil
        line?.stateUpdateHandler = nil
        line?.cancel()
        line = nil
    }

    private func connect() {
        guard let target else { return }
        retry?.cancel(); retry = nil
        dropLine()
        if case .online = state {} else { state = .connecting }
        let connection = NWConnection(to: .url(target.url.appending(path: "v1/mac")), using: Self.webSocket(for: target.url))
        line = connection
        connection.stateUpdateHandler = { [weak self, weak connection] update in
            MainActor.assumeIsolated {
                guard let self, let connection, self.line === connection else { return }
                switch update {
                // `.waiting` is the system hoping the network comes back; the monitor below knows
                // better when that is.
                case .failed, .waiting, .cancelled: self.lost()
                default: break
                }
            }
        }
        connection.start(queue: .main)
        life = Task { [weak self] in
            // Reaching the relay and being taken on, or giving up on this attempt.
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.line === connection else { return }
            if case .online = self.state { return }
            self.lost()
        }
        hear(connection)
    }

    private func hear(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            MainActor.assumeIsolated {
                guard let self, self.line === connection else { return }
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                guard error == nil, meta?.opcode != .close else { self.lost(); return }
                if let data, !data.isEmpty, let message = try? JSONDecoder().decode(Message.self, from: data) {
                    self.heard(message, on: connection)
                }
                if self.line === connection { self.hear(connection) }
            }
        }
    }

    private struct Message: Codable {
        var type: String
        var nonce: String?
        var key: String?
        var signature: String?
        var host: String?
        var port: Int?
        var id: String?
        var peer: String?
        var reason: String?
    }

    private func heard(_ message: Message, on connection: NWConnection) {
        guard let target else { return }
        switch message.type {
        case "challenge":
            guard let nonce = message.nonce, let host = target.url.host(),
                  let signature = try? target.identity.privateKey.signature(for: Self.registration(host: host, nonce: nonce)),
                  let data = try? JSONEncoder().encode(Message(
                    type: "register",
                    key: target.identity.privateKey.publicKey.x963Representation.base64EncodedString(),
                    signature: signature.derRepresentation.base64EncodedString())) else { return }
            let context = NWConnection.ContentContext(identifier: "register", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
        case "ready":
            // The route is worked out here as well: a relay that names another is not believed.
            guard let host = message.host, host.hasPrefix(Self.route(pin: target.identity.pin) + "."), let port = message.port else {
                lost()
                return
            }
            failures = 0
            state = .online(host: host, port: port)
            log.notice("link relay: registered")
            keepAlive(connection)
        case "incoming":
            guard let id = message.id, let peer = message.peer else { return }
            answer(id: id, tag: peer)
        case "replaced":
            // Another Mac holds this same key — one restored from the other's backup. The one that
            // came last is served; trying again at once would only have the two take turns.
            log.notice("link relay: another Mac registered with this key")
            dropLine()
            state = .unreachable
            again(in: .seconds(300))
        default:
            lost()
        }
    }

    private func lost() {
        guard target != nil else { return }
        dropLine()
        state = .unreachable
        let wait = backoff[min(failures, backoff.count - 1)]
        failures += 1
        // Not everybody at the same moment when a relay comes back.
        again(in: wait * Double.random(in: 0.6...1))
    }

    private func again(in wait: Duration) {
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    /// A line can die without a word — a router that forgot it, a night asleep. Asked now and then.
    private func keepAlive(_ connection: NWConnection) {
        life?.cancel()
        life = Task { [weak self] in
            while !Task.isCancelled {
                guard let every = self?.pingEvery else { return }
                try? await Task.sleep(for: every)
                guard !Task.isCancelled, let self, self.line === connection else { return }
                self.probe(connection)
            }
        }
    }

    private func probe(_ connection: NWConnection) {
        var answered = false
        let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
        meta.setPongHandler(.main) { _ in answered = true }
        let context = NWConnection.ContentContext(identifier: "ping", metadata: [meta])
        connection.send(content: Data("bulava".utf8), contentContext: context, isComplete: true, completion: .idempotent)
        Task { [weak self] in
            guard let within = self?.pongWithin else { return }
            try? await Task.sleep(for: within)
            guard let self, self.line === connection, !answered else { return }
            self.log.notice("link relay: the line went quiet")
            self.lost()
        }
    }

    /// The network changed or the Mac woke: whatever was waiting its turn is tried now, and a line
    /// that looks alive has to prove it.
    private func networkMoved() {
        guard target != nil else { return }
        failures = 0
        if case .online = state, let line { probe(line) } else { connect() }
    }

    private func watchTheNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = path.status == .satisfied
                    ? path.availableInterfaces.map(\.name).joined(separator: ",") + "|" + path.gateways.map { "\($0)" }.joined(separator: ",")
                    : ""
                defer { self.lastPath = now }
                guard let before = self.lastPath, before != now, !now.isEmpty else { return }
                self.networkMoved()
            }
        }
        monitor.start(queue: .main)
        paths = monitor
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.networkMoved() } }
    }

    // MARK: Phones

    /// Phones through here at once: far more than one person has, and few enough that a stranger
    /// who found the route cannot fill the Mac with them.
    static let maximumTunnels = 24

    private func answer(id: String, tag: String) {
        guard let target, let port = target.port(), tunnels.count < Self.maximumTunnels, admits?(tag) ?? true else { return }
        let tunnel = LinkTunnel(relay: target.url.appending(path: "v1/stream/\(id)"),
                                parameters: Self.webSocket(for: target.url), localPort: port)
        tunnels[ObjectIdentifier(tunnel)] = tunnel
        var from: UInt16?
        tunnel.onJoined = { [weak self] local in
            from = local
            self?.tags[local] = tag
        }
        tunnel.onClosed = { [weak self, weak tunnel] in
            guard let self, let tunnel else { return }
            self.tunnels[ObjectIdentifier(tunnel)] = nil
            if let from { self.tags[from] = nil }
        }
        tunnel.open()
    }

    // MARK: What both ends must agree on

    /// Where this key is found. The same as in `bulava-mobile/link-relay/route.go`;
    /// `link-protocol/README.md` has an example both are tested against.
    nonisolated static func route(pin: String) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        let digest = SHA256.hash(data: Data("bulava-route-v1\n\(pin)".utf8))
        var out = "", buffer = 0, bits = 0
        for byte in digest {
            buffer = (buffer << 8 | Int(byte)) & 0xFFFF
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[buffer >> bits & 31])
                if out.count == 26 { return out }
            }
        }
        return out
    }

    nonisolated static func registration(host: String, nonce: String) -> Data {
        Data("bulava-link-register-v1\n\(host)\n\(nonce)".utf8)
    }

    nonisolated static func webSocket(for url: URL) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.connectionTimeout = 10
        tcp.noDelay = true
        // The relay's own certificate is an ordinary one, checked the ordinary way.
        let parameters = NWParameters(tls: url.scheme == "wss" ? NWProtocolTLS.Options() : nil, tcp: tcp)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 1 << 20
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        return parameters
    }
}

/// One phone's bytes, carried between the relay and this Mac's loopback listener. Ciphertext both
/// ways: the phone's TLS starts on the phone and ends at that listener.
///
/// Each side is read only once the other has taken what was read before, so a phone on a slow link
/// slows the Mac's sending down instead of filling its memory.
nonisolated final class LinkTunnel: @unchecked Sendable {
    /// On the main queue, before a byte moves: the port the loopback connection comes from.
    var onJoined: (@MainActor (UInt16) -> Void)?
    var onClosed: (@MainActor () -> Void)?

    private let relay: NWConnection
    private let local: NWConnection
    private let queue = DispatchQueue(label: "com.stepanok.bulava.link-tunnel", qos: .userInitiated)
    private var ready = 0
    private var closed = false

    init(relay url: URL, parameters: NWParameters, localPort: UInt16) {
        relay = NWConnection(to: .url(url), using: parameters)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let loopback = NWParameters(tls: nil, tcp: tcp)
        loopback.preferNoProxies = true
        local = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: localPort) ?? .any, using: loopback)
    }

    func open() {
        for connection in [relay, local] {
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.oneReady()
                case .failed, .cancelled, .waiting: self?.shut()
                default: break
                }
            }
            connection.start(queue: queue)
        }
        queue.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.ready < 2 else { return }
            self.shut()
        }
    }

    func close() { queue.async { self.shut() } }

    private func oneReady() {
        ready += 1
        guard ready == 2, !closed else { return }
        guard case .hostPort(_, let port)? = local.currentPath?.localEndpoint else { shut(); return }
        // Said first, so the listener's side of this connection already has a name when the
        // phone's first frame gets there.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onJoined?(port.rawValue) } }
        fromPhone()
        toPhone()
    }

    private func fromPhone() {
        relay.receiveMessage { [weak self] data, context, _, error in
            guard let self, !self.closed else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            guard error == nil, meta != nil, meta?.opcode != .close else { self.shut(); return }
            guard let data, !data.isEmpty else { self.fromPhone(); return }
            self.local.send(content: data, completion: .contentProcessed { error in
                if error == nil { self.fromPhone() } else { self.shut() }
            })
        }
    }

    private func toPhone() {
        local.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            let onwards = { if complete || error != nil { self.shut() } else { self.toPhone() } }
            guard let data, !data.isEmpty else { onwards(); return }
            let context = NWConnection.ContentContext(identifier: "bytes", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
            self.relay.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if error == nil { onwards() } else { self.shut() }
            })
        }
    }

    private func shut() {
        guard !closed else { return }
        closed = true
        relay.cancel()
        local.cancel()
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onClosed?() } }
    }
}
