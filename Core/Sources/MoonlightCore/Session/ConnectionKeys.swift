/// Gives each connection to a host a key of its own.
///
/// AES-GCM stops protecting anything once one key encrypts two messages under
/// the same nonce. Both ends count their nonces from 0 on every connection, so
/// a reconnect on the last connection's key repeats them, keystrokes included.
/// Caracal builds a new session from the key each `/resume` carries, so nothing
/// is lost by changing it.
///
/// A key that was sent but never connected with goes out again. The host holds
/// a request for up to 10 seconds waiting for its connection, ignores any later
/// one in that time, and decrypts with the first one's key.
public struct ConnectionKeys: Sendable {
    private var unused: RemoteInputKey?

    public init() {}

    /// The key for the next `/launch` or `/resume`, and its connection.
    public mutating func next() -> RemoteInputKey {
        let key = unused ?? .random()
        unused = key
        return key
    }

    /// Call before opening the connection, whether or not it then succeeds.
    public mutating func markUsed() {
        unused = nil
    }
}
