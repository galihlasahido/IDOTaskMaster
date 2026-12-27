import Darwin
import Foundation

/// One IP address as 16 bytes. IPv4 is held in its IPv4-mapped IPv6 form
/// (`::ffff:a.b.c.d`), so a socket reported as `::ffff:1.2.3.4` and a rule
/// written as `1.2.3.4` compare equal.
struct IPAddressBytes: Hashable, Sendable {
    let bytes: [UInt8]

    var isIPv4: Bool {
        bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
    }

    init?(_ text: String) {
        // A link-local address can carry an interface suffix (`fe80::1%en0`).
        let address = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            let raw = withUnsafeBytes(of: &v4) { Array($0) }
            bytes = [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF] + raw
            return
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, address, &v6) == 1 else { return nil }
        bytes = withUnsafeBytes(of: &v6) { Array($0) }
    }

    fileprivate init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    fileprivate func masked(to prefixLength: Int) -> IPAddressBytes {
        IPAddressBytes(bytes: bytes.enumerated().map { index, byte in
            let bits = min(8, max(0, prefixLength - index * 8))
            return bits == 0 ? 0 : byte & (0xFF << (8 - bits))
        })
    }

    var text: String {
        if isIPv4 { return bytes[12...].map(String.init).joined(separator: ".") }
        var raw = bytes
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &raw, &buffer, socklen_t(buffer.count))
        return String(cString: buffer)
    }
}

/// A single address or a CIDR range, IPv4 or IPv6.
struct IPRange: Hashable, Sendable {
    let base: IPAddressBytes
    /// Always out of 128: an IPv4 `/24` is held as 120, so the two families
    /// order on one scale.
    let prefixLength: Int

    /// Accepts `1.2.3.4`, `1.2.3.0/24`, `2001:db8::1` and `2001:db8::/32`.
    /// Host bits set below the prefix are cleared rather than rejected.
    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count), let address = IPAddressBytes(parts[0]) else { return nil }
        let isIPv4Text = !parts[0].contains(":")
        let width = isIPv4Text ? 32 : 128
        var length = width
        if parts.count == 2 {
            guard !parts[1].isEmpty, parts[1].allSatisfy(\.isASCII), let parsed = Int(parts[1]), (0...width).contains(parsed),
                  parts[1].allSatisfy(\.isNumber)
            else { return nil }
            length = parsed
        }
        self.init(address: address, prefixLength: length + (isIPv4Text ? 96 : 0))
    }

    private init(address: IPAddressBytes, prefixLength: Int) {
        self.prefixLength = prefixLength
        base = address.masked(to: prefixLength)
    }

    func contains(_ address: IPAddressBytes) -> Bool {
        address.masked(to: prefixLength) == base
    }

    var text: String {
        let v4 = base.isIPv4 && prefixLength >= 96
        let length = v4 ? prefixLength - 96 : prefixLength
        return length == (v4 ? 32 : 128) ? base.text : "\(base.text)/\(length)"
    }

    /// The neighbourhood offered as "This address range": `/24` for IPv4,
    /// `/64` for IPv6.
    static func neighbourhood(of address: String) -> IPRange? {
        guard let parsed = IPAddressBytes(address) else { return nil }
        return IPRange(address: parsed, prefixLength: parsed.isIPv4 ? 120 : 64)
    }
}
