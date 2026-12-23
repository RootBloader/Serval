/// Network location of a Caracal host.
public struct HostAddress: Sendable, Hashable {
    /// Hostname or IP literal.
    public let host: String

    /// TLS API port.
    public let httpPort: UInt16

    /// Caracal has no plain-HTTP listener or port-offset rule.
    public var httpsPort: UInt16 { httpPort }

    public init(host: String) {
        self.host = host
        self.httpPort = CaracalProtocol.apiPort
    }

    /// Test seam for closed-port and URL-construction coverage. Production
    /// callers use the fixed-port initializer above.
    init(host: String, httpPort: UInt16) {
        self.host = host
        self.httpPort = httpPort
    }
}
