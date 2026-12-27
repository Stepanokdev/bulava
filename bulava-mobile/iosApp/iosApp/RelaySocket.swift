import CryptoKit
import Foundation
import Network
import Security
import Shared

/// The same WebSocket as `PinnedSocket`, for the way that leads through the relay.
///
/// It is made with Network.framework because there the pinned key is the whole check. URLSession
/// lets an app accept a certificate of its own only for an address on the local network; for a
/// public name App Transport Security wants one from a certificate authority, and the certificate at
/// the end of this road is the Mac's own — the relay passes the handshake through without a part
/// in it. Nothing is sent before the key has been compared.
final class RelaySocket: NSObject, IosSocket, @unchecked Sendable {
    private let listener: TransportListener
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.stepanok.bulava.relay-socket")
    private var opened = false
    private var finished = false

    init(url: URL, host: String, pin: String, listener: TransportListener) {
        self.listener = listener
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_tls_server_name(options, host)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_verify_block(options, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            done(chain?.first.flatMap(PinnedSocket.fingerprint(of:)) == pin)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let parameters = NWParameters(tls: tls, tcp: tcp)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 4 * 1024 * 1024
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        connection = NWConnection(to: .url(url), using: parameters)
        super.init()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !self.finished, !self.opened else { return }
                self.opened = true
                self.listener.onOpen()
                self.receive()
            // Waiting is the system hoping for a better network; the link has its own opinion on
            // when to try again, and is told of a new network at once.
            case .failed(let error), .waiting(let error):
                if case .waiting = state, self.opened { return }
                self.finish(error.localizedDescription)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: IosSocket

    func send(text: String) -> Bool { send(Data(text.utf8), .text) }

    /// Raw DEFLATE, which is what Foundation calls zlib; the Mac's `LinkPacking` reads it.
    func sendPacked(text: String) -> Bool {
        let plain = Data(text.utf8)
        guard let packed = try? (plain as NSData).compressed(using: .zlib) as Data else { return send(plain, .text) }
        return send(packed, .binary)
    }

    private func send(_ data: Data, _ opcode: NWProtocolWebSocket.Opcode) -> Bool {
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        connection.send(content: data, contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(error.localizedDescription) }
        })
        return true
    }

    func close() {
        queue.async {
            guard !self.finished else { return }
            self.finish(nil)
        }
    }

    // MARK: Receiving

    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, !self.finished else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            guard error == nil, let meta, meta.opcode != .close else {
                self.finish(error?.localizedDescription ?? "closed")
                return
            }
            if let data, !data.isEmpty {
                guard meta.opcode == .binary else {
                    self.listener.onText(text: String(decoding: data, as: UTF8.self))
                    self.receive()
                    return
                }
                // Packed by the Mac, whose key was checked before a byte was read.
                guard let plain = try? (data as NSData).decompressed(using: .zlib) as Data else {
                    self.finish("unreadable frame")
                    return
                }
                self.listener.onText(text: String(decoding: plain, as: UTF8.self))
            }
            self.receive()
        }
    }

    /// On `queue`, once.
    private func finish(_ failure: String?) {
        guard !finished else { return }
        finished = true
        connection.cancel()
        listener.onClosed(failure: failure)
    }
}
