import Darwin

/// Conservative global-unicast policy. Reject IPv4-embedding mechanisms entirely instead of allowing a private IPv4
/// destination to hide inside an IPv6 spelling. The one exception is the well-known NAT64 prefix, which is judged by
/// the IPv4 address it embeds.
enum HTTPPluginPublicAddress {
    /// RFC 6052 `64:ff9b::/96`, which DNS64 synthesizes for IPv4-only hosts on IPv6-only networks.
    private static let nat64Prefix: [UInt8] = [0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]

    static func isAllowed(_ literal: String) -> Bool {
        var v4 = in_addr()
        if literal.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let bytes = withUnsafeBytes(of: &v4) { Array($0) }
            // Darwin accepts leading zeroes in inet_pton; require the canonical
            // dotted-decimal spelling rather than an ambiguous alternative.
            guard bytes.map({ String($0) }).joined(separator: ".") == literal else { return false }
            return isAllowedIPv4(bytes)
        }
        var v6 = in6_addr()
        guard literal.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }
        if bytes.starts(with: nat64Prefix) { return isAllowedIPv4(Array(bytes.suffix(4))) }
        // This excludes unspecified, loopback, ULA, link-local, multicast,
        // IPv4-mapped/compatible, and the local-use NAT64 prefix.
        guard bytes[0] & 0xE0 == 0x20 else { return false }
        // Reject 6to4 and the IETF special-purpose 2001::/23 block,
        // including Teredo, benchmark and ORCHID destinations.
        guard !(bytes[0] == 0x20 && bytes[1] == 0x02),
              !(bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] < 2),
              !(bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8),
              !(bytes[0] == 0x3F && bytes[1] == 0xFE),
              !(bytes[0] == 0x3F && bytes[1] == 0xFF && bytes[2] & 0xF0 == 0)
        else { return false }
        return true
    }

    /// `bytes` are the four octets in network order.
    private static func isAllowedIPv4(_ bytes: [UInt8]) -> Bool {
        let a = bytes[0], b = bytes[1], c = bytes[2]
        return a != 0 && a != 10 && a != 127 && a < 224 &&
            !(a == 100 && (64 ... 127).contains(b)) && !(a == 169 && b == 254) &&
            !(a == 172 && (16 ... 31).contains(b)) &&
            !(a == 192 && ((b == 0 && (c == 0 || c == 2)) || b == 168 || (b == 88 && c == 99))) &&
            !(a == 198 && ((b == 18 || b == 19) || (b == 51 && c == 100))) &&
            !(a == 203 && b == 0 && c == 113)
    }
}
