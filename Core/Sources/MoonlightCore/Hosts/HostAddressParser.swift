import Darwin

/// Parses the manual-add field: a hostname, IPv4 address, or IPv6 literal
/// (bracketed or bare), each with an optional trailing `:port`. For a bare
/// IPv6 literal a trailing `:port` is never split off, because the colons are
/// part of the address; brackets are how the user says "this part is the
/// address". Empty and malformed input return nil rather than a guess.
public enum HostAddressParser {
    public static func parse(_ input: String) -> (host: String, port: UInt16?)? {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // [v6] or [v6]:port
        if trimmed.hasPrefix("[") {
            guard let closing = trimmed.firstIndex(of: "]") else { return nil }
            let address = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closing])
            guard isIPv6(address) else { return nil }
            let rest = trimmed[trimmed.index(after: closing)...]
            if rest.isEmpty {
                return (address, nil)
            }
            guard rest.first == ":", let port = parsePort(rest.dropFirst()) else { return nil }
            return (address, port)
        }

        // Bare v6 literal: every colon belongs to the address.
        if isIPv6(trimmed) {
            return (trimmed, nil)
        }

        let colons = trimmed.count(where: { $0 == ":" })
        if colons > 1 {
            // Not a valid v6 literal (checked above) and too many colons for
            // host:port. Garbage like ":::" lands here.
            return nil
        }
        if colons == 1 {
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            let host = String(parts[0])
            guard isIPv4(host) || isHostname(host), let port = parsePort(parts[1]) else {
                return nil
            }
            return (host, port)
        }
        guard isIPv4(trimmed) || isHostname(trimmed) else { return nil }
        return (trimmed, nil)
    }

    private static func isIPv4(_ string: String) -> Bool {
        var address = in_addr()
        return string.withCString { inet_pton(AF_INET, $0, &address) } == 1
    }

    private static func isIPv6(_ string: String) -> Bool {
        var address = in6_addr()
        return string.withCString { inet_pton(AF_INET6, $0, &address) } == 1
    }

    /// RFC 952/1123 shape: dot-separated labels of ASCII letters, digits, and
    /// interior hyphens; 63 bytes per label, 253 total. The last label cannot
    /// be all digits: `getaddrinfo` reads such a name as an address in
    /// `inet_aton` shorthand, so "192.168.1" would be sent to 192.168.0.1 and
    /// "192.168.1.256" would be called a hostname.
    private static func isHostname(_ string: String) -> Bool {
        guard !string.isEmpty, string.count <= 253 else { return false }
        let labels = string.split(separator: ".", omittingEmptySubsequences: false)
        guard let last = labels.last, !last.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return false
        }
        return labels.allSatisfy { label in
            guard !label.isEmpty, label.count <= 63,
                  label.first != "-", label.last != "-" else { return false }
            return label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    /// Accept a syntactically valid port so callers can give the specific
    /// fixed-port error for any value other than 9411.
    static let minimumPort: UInt16 = 1

    private static func parsePort(_ digits: Substring) -> UInt16? {
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = UInt16(digits), port >= minimumPort else { return nil }
        return port
    }
}
