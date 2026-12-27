import CryptoKit
import Foundation

/// The same answers `ShareServer` gives on the home Wi-Fi, for a phone on another network: asked
/// and answered over its link to this Mac, a piece at a time. The server itself is never opened to
/// anywhere else, and the rules are the same ones (`ShareHTTP`).
///
/// Nothing is remembered between pieces. Each is decided anew, so a link taken back stops in the
/// middle of a file, and a phone whose connection broke goes on from where it was.
nonisolated enum ShareAway {
    struct Ask: Equatable, Sendable {
        var method: String
        /// `/s/<token>/…`, as the phone's browser asked for it.
        var target: String
        /// The path of the page that asked, for a site's root-relative requests.
        var from: String? = nil
        var range: String? = nil
        var accept: String? = nil
        var gzip = false
        var offset: Int64 = 0
        var length = 64 * 1024
    }

    static let largestPiece = 512 * 1024
    /// Text under this is packed whole before it is cut into pieces; larger is sent as it is.
    static let packUpTo = 8 * 1024 * 1024

    static func answer(_ ask: Ask, link: (String) -> ShareLink?) -> ShareFetchDTO {
        var headers = ["host": "phone"]
        headers["referer"] = ask.from.map { "http://phone" + $0 }
        headers["range"] = ask.range
        headers["accept"] = ask.accept
        // Reading only, and only whole answers: the home server's HEAD has no use here.
        var response = ask.method == "GET"
            ? ShareHTTP.respond(ShareHTTP.Request(method: "GET", target: ask.target, headers: headers),
                                hosts: ShareHTTP.Hosts(names: ["phone"], port: 80), link: link)
            : ShareHTTP.page(405, String(localized: "Only reading is allowed here."), extra: [("Allow", "GET")])
        if ask.gzip { pack(&response) }
        let offset = max(0, ask.offset), length = min(max(1, ask.length), largestPiece)
        var piece = Data(), total: Int64 = 0, version = ""
        switch response.body {
        case .none:
            break
        case .data(let data):
            total = Int64(data.count)
            version = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
            if offset < total { piece = Data(data.dropFirst(Int(offset)).prefix(length)) }
        case .file(let path, let start, let whole):
            total = whole
            version = stamp(path)
            if offset < whole, let handle = FileHandle(forReadingAtPath: path) {
                defer { try? handle.close() }
                try? handle.seek(toOffset: UInt64(start + offset))
                piece = (try? handle.read(upToCount: Int(min(Int64(length), whole - offset)))) ?? Data()
            }
        }
        return ShareFetchDTO(status: response.status, headers: response.headers.map { [$0.0, $0.1] },
                             data: piece.base64EncodedString(), total: total, version: version)
    }

    /// What a file was when a piece of it was read: a phone does not join two versions of one.
    private static func stamp(_ path: String) -> String {
        let a = try? FileManager.default.attributesOfItem(atPath: path)
        let changed = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(a?[.size] as? Int64 ?? 0)-\(changed)"
    }

    // MARK: Packing

    /// Pages, styles and scripts are a quarter of their size packed, and the browser unpacks them.
    private static func pack(_ response: inout ShareHTTP.Response) {
        guard response.status == 200, let type = response.header("Content-Type"),
              ["text/", "application/json", "application/xml", "application/manifest", "image/svg"].contains(where: type.hasPrefix)
        else { return }
        let plain: Data
        switch response.body {
        case .data(let data):
            plain = data
        case .file(let path, _, let length):
            guard length <= packUpTo, let data = FileManager.default.contents(atPath: path) else { return }
            plain = data
        case .none:
            return
        }
        guard plain.count > 1024, let packed = gzip(plain), packed.count < plain.count else { return }
        response.headers.removeAll { ["content-length", "accept-ranges"].contains($0.0.lowercased()) }
        response.headers += [("Content-Encoding", "gzip"), ("Content-Length", "\(packed.count)")]
        response.body = .data(packed)
    }

    /// RFC 1952 around the system's raw DEFLATE.
    static func gzip(_ data: Data) -> Data? {
        guard let deflated = try? (data as NSData).compressed(using: .zlib) as Data else { return nil }
        var out = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])
        out.append(deflated)
        withUnsafeBytes(of: crc32(data).littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: data.count).littleEndian) { out.append(contentsOf: $0) }
        return out
    }

    private static let crcTable: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crcTable[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }
}
