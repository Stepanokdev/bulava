import Compression
import Foundation

/// Frames made small for a phone on a slow network: raw DEFLATE (RFC 1951) of the same JSON, sent
/// as a binary WebSocket frame. A list of chats is a tenth of its size this way. Only through the
/// relay, and only with a phone that said it can read them.
nonisolated enum LinkPacking {
    /// Under this a frame is sent as it is: there is nothing to win.
    static let worthIt = 512

    static func pack(_ data: Data) -> Data? {
        guard data.count >= worthIt, let packed = try? (data as NSData).compressed(using: .zlib) as Data,
              packed.count < data.count else { return nil }
        return packed
    }

    /// Nil when it is no DEFLATE stream, or would come out larger than any frame may be.
    static func unpack(_ data: Data, limit: Int = LinkProtocol.maximumFrame) -> Data? {
        var out = Data(count: limit + 1)
        let size = out.withUnsafeMutableBytes { to in
            data.withUnsafeBytes { from -> Int in
                guard let target = to.bindMemory(to: UInt8.self).baseAddress,
                      let source = from.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(target, limit + 1, source, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard size > 0, size <= limit else { return nil }
        return out.prefix(size)
    }
}

/// What a phone was sent and has not said it has.
///
/// The system takes whatever it is given, and with a relay in the middle there are several places
/// for it to pile up. On a slow network that is minutes of an answer's every intermediate state,
/// with the reply to a tap waiting behind them. So the phone counts the frames it has, and the Mac
/// holds its next picture of things until there is room: what is sent then is the newest one, and
/// the ones in between were never needed.
nonisolated struct LinkWindow {
    static let bytes = 32 * 1024
    static let frames = 4

    private var sizes: [Int] = []
    private var acknowledged = 0
    private(set) var outstanding = 0
    private(set) var waitingSince: ContinuousClock.Instant?

    var hasRoom: Bool { outstanding < Self.bytes && sizes.count < Self.frames }

    mutating func sent(_ size: Int, now: ContinuousClock.Instant = .now) {
        if sizes.isEmpty { waitingSince = now }
        sizes.append(size)
        outstanding += size
    }

    /// `count` is how many frames the phone has had since the handshake, in all.
    mutating func received(_ count: Int, now: ContinuousClock.Instant = .now) {
        let new = min(count - acknowledged, sizes.count)
        guard new > 0 else { return }
        outstanding -= sizes.prefix(new).reduce(0, +)
        sizes.removeFirst(new)
        acknowledged += new
        waitingSince = sizes.isEmpty ? nil : now
    }
}
