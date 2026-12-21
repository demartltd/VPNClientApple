import Foundation
import zlib

/// Decoded `openflux://v1` share link (Yandex Telemost / Boards carrier).
struct OpenFluxLinkConfig: Equatable, Sendable {
    let secret: String
    let carrierUrl: String
    let transport: String
}

enum OpenFluxLink {
    private static let prefix = "openflux://v1/"
    private static let maxPayload = 16 * 1024
    private static let known: Set<String> = ["telemost", "boards", "yandex", "vyandex", "mailru"]

    static func decode(_ link: String) throws -> OpenFluxLinkConfig {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { throw DecodeError.notOpenFluxLink }
        let body = normalizeBody(String(trimmed.dropFirst(prefix.count)))
        guard let packed = Data(base64URLEncoded: padBase64(body)) else {
            throw DecodeError.badBase64
        }
        let raw = try inflateRaw(packed)
        guard raw.count <= maxPayload else { throw DecodeError.payloadTooLarge }
        guard let json = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            throw DecodeError.badJSON
        }
        let secret = ((json["secret"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard secret.count >= 16 else { throw DecodeError.shortSecret }
        var transport = ""
        var url = ""
        if let transports = json["transports"] as? [[String: Any]] {
            for t in transports {
                let type = ((t["type"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let u = ((t["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if type.isEmpty || u.isEmpty { continue }
                if known.contains(type) || transport.isEmpty {
                    transport = type
                    url = u
                    if known.contains(type) { break }
                }
            }
        }
        if url.isEmpty {
            url = ((json["context"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if transport.isEmpty {
            let lower = url.lowercased()
            if lower.contains("telemost.yandex") { transport = "telemost" }
            else if lower.contains("boards.yandex") { transport = "boards" }
            else { transport = "telemost" }
        }
        guard !url.isEmpty else { throw DecodeError.carrierUrlMissing }
        return OpenFluxLinkConfig(secret: secret, carrierUrl: url, transport: transport)
    }

    /// Public IPv4 and media/ICE hosts from liboflux Telemost log lines.
    static func carrierEndpoints(in log: String) -> (ips: [String], hosts: [String]) {
        var ips = Set<String>()
        var hosts = Set<String>()
        for line in log.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard text.contains("[Telemost]") || text.contains("telemost") || text.contains("stun:")
                || text.contains("turn:")
            else { continue }
            if let media = firstMatch(text, pattern: #"media=(\S+)"#),
               let host = URL(string: media)?.host?.lowercased(), !host.isEmpty
            {
                hosts.insert(host)
            }
            for ip in allMatches(text, pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#) where isPublicIPv4(ip) {
                ips.insert(ip)
            }
            for host in allMatches(text, pattern: #"(?:stun|turn)s?:([^:\s]+)"#) {
                let h = host.lowercased()
                if isPublicIPv4(h) { ips.insert(h) }
                else if h.contains(".") { hosts.insert(h) }
            }
        }
        return (ips.sorted(), hosts.sorted())
    }

    /// liboflux lines worth keeping in the app journal (WS / ICE / start errors).
    static func journalLines(in log: String) -> [String] {
        log.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return nil }
            if line.contains("[Telemost]") || line.contains("[ERROR]") || line.contains("[BRIDGE]") {
                return line
            }
            return nil
        }
    }

    enum DecodeError: Error {
        case notOpenFluxLink, badBase64, payloadTooLarge, badJSON, shortSecret, carrierUrlMissing, inflateFailed
    }

    private static func normalizeBody(_ b: String) -> String {
        let drop: Set<Character> = [" ", "\t", "\r", "\n", "\u{00a0}", "\u{200b}"]
        return String(b.filter { !drop.contains($0) })
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    private static func padBase64(_ s: String) -> String {
        let rem = s.count % 4
        return rem == 0 ? s : s + String(repeating: "=", count: 4 - rem)
    }

    /// Raw DEFLATE (Android `Inflater(nowrap=true)` / RFC 1951).
    private static func inflateRaw(_ packed: Data) throws -> Data {
        let srcBytes = [UInt8](packed)
        var outCap = max(srcBytes.count * 16, 2048)
        for _ in 0..<4 {
            var outBytes = [UInt8](repeating: 0, count: outCap)
            let (rc, written): (Int32, Int) = srcBytes.withUnsafeBufferPointer { src in
                outBytes.withUnsafeMutableBufferPointer { dst in
                    var stream = z_stream()
                    guard inflateInit2_(
                        &stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
                    ) == Z_OK else { return (Z_MEM_ERROR, 0) }
                    defer { inflateEnd(&stream) }
                    stream.next_in = UnsafeMutablePointer(mutating: src.baseAddress!)
                    stream.avail_in = uInt(src.count)
                    stream.next_out = dst.baseAddress!
                    stream.avail_out = uInt(dst.count)
                    let code = inflate(&stream, Z_FINISH)
                    let n = dst.count - Int(stream.avail_out)
                    return (code, n)
                }
            }
            if rc == Z_STREAM_END {
                return Data(outBytes.prefix(written))
            }
            if rc == Z_BUF_ERROR || rc == Z_OK {
                outCap *= 4
                continue
            }
            throw DecodeError.inflateFailed
        }
        throw DecodeError.inflateFailed
    }

    private static func firstMatch(_ text: String, pattern: String) -> String? {
        allMatches(text, pattern: pattern).first
    }

    private static func allMatches(_ text: String, pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, range: range).compactMap { m in
            let idx = m.numberOfRanges > 1 ? 1 : 0
            guard let r = Range(m.range(at: idx), in: text) else { return nil }
            return String(text[r])
        }
    }

    /// Destination excludes must not swallow the phone's own LAN / loopback.
    static func isPublicIPv4(_ raw: String) -> Bool {
        let p = raw.split(separator: ".").compactMap { UInt8($0) }
        guard p.count == 4 else { return false }
        if p[0] == 0 || p[0] == 10 || p[0] == 127 || p[0] >= 224 { return false }
        if p[0] == 169 && p[1] == 254 { return false }
        if p[0] == 172 && (16...31).contains(p[1]) { return false }
        if p[0] == 192 && p[1] == 168 { return false }
        if p[0] == 100 && (64...127).contains(p[1]) { return false }
        return true
    }
}

private extension Data {
    init?(base64URLEncoded string: String) {
        var s = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem != 0 { s += String(repeating: "=", count: 4 - rem) }
        self.init(base64Encoded: s)
    }
}
