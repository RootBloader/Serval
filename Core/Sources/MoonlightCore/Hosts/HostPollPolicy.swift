import Foundation

/// When a host is asked, and what one silence means.
public enum HostPollPolicy {
    public static let selectedInterval = Duration.seconds(3)
    public static let otherInterval = Duration.seconds(10)
    /// A host that was just online and missed one poll.
    public static let retryInterval = Duration.seconds(1)
    /// A host Bonjour just had news of, for ``watchWindow`` after it. A PC
    /// that is starting up advertises before its server is ready, and one
    /// shutting down can still answer for a moment after its goodbye.
    public static let watchedInterval = Duration.seconds(2)
    public static let watchWindow = Duration.seconds(30)

    /// Polls in a row an online host may miss before it reads as offline.
    /// moonlight-qt uses the same number. One lost packet on Wi-Fi used to be
    /// enough to swap the host's page for "not answering" and back.
    public static let missesBeforeOffline = 2
    /// How recent the last answer has to be for a miss to be forgiven. After
    /// an hour with the window closed, "online" is a memory, and the first
    /// silence settles it.
    public static let answerLifetime = Duration.seconds(20)

    /// How often a host reached the long way round is asked everywhere again.
    public static let betterPathInterval = Duration.seconds(30)

    /// Whether an online host keeps that status after a miss.
    ///
    /// - Parameters:
    ///   - misses: Misses in a row, this one included.
    ///   - sinceAnswer: Time since the host last answered, or nil if it never has.
    public static func forgives(misses: Int, sinceAnswer: Duration?) -> Bool {
        guard let sinceAnswer else { return false }
        return misses < missesBeforeOffline && sinceAnswer <= answerLifetime
    }

    /// Whether to ask every address, not only the one that answered last.
    ///
    /// One address is enough while it is the best kind this host has. When it
    /// isn't, asking only there never finds out that the LAN address works
    /// again: a laptop brought home kept streaming through the router's outside
    /// address, at the away-from-home bitrate, until the host next went offline.
    public static func shouldAskEverywhere(known: String, candidates: [String],
                                           sinceLast: Duration?) -> Bool {
        guard !HostProbe.isBestPath(known, among: candidates) else { return false }
        guard let sinceLast else { return true }
        return sinceLast >= betterPathInterval
    }
}
