import Foundation

/// Failures from the GameStream host HTTP API.
public enum NvHTTPError: Error {
    /// The host could not be reached: connection refused, timeout, or DNS
    /// failure.
    case unreachable(underlying: any Error)

    /// The address answered TLS, but with a certificate that is not the pinned
    /// one. The machine is up and serving; the pairing is what is stale.
    ///
    /// Its own case because it is indistinguishable from an offline host in the
    /// error URLSession reports. Cancelling a server-trust challenge surfaces
    /// as `NSURLErrorCancelled` (-999), the same code a probe cancelled by a
    /// lost race produces, so without this case the log could only say "did not
    /// answer over TLS" about a host that is serving perfectly.
    case certificateRejected

    /// The body was not the XML (or asset payload) the endpoint promises.
    case malformedResponse

    /// The reply ran past the most this request accepts, in bytes, and was
    /// dropped there.
    case replyTooLarge(limit: Int)

    /// The host answered status 401: this client is not paired.
    case unpaired

    /// The address answered, and answered correctly, but speaks a different
    /// Caracal wire protocol than this client.
    ///
    /// Carries both numbers because "incompatible" on its own sends somebody to
    /// check a host that is running perfectly. Which side is behind decides who
    /// updates.
    case incompatibleHost(hostVersion: Int?, expected: Int)

    /// The host reported a failure, either as a non-200 `status_code` in the
    /// XML root or as a bare HTTP error status.
    case serverError(code: Int, message: String?)
}
