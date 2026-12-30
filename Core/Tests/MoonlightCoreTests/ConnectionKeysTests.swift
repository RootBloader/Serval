import Foundation
import MoonlightCore
import Testing

@Suite struct ConnectionKeysTests {

    /// A launch, then four reconnects.
    @Test func everyConnectionGetsItsOwnKey() {
        var keys = ConnectionKeys()
        let sent = (0 ..< 5).map { _ in
            let key = keys.next()
            keys.markUsed()
            return key
        }
        #expect(Set(sent.map(\.key)).count == 5)
        #expect(Set(sent.map(\.keyID)).count == 5)
    }

    /// The host still holds the first request and would decrypt with its key.
    @Test func aKeyThatNeverConnectedIsSentAgain() {
        var keys = ConnectionKeys()
        let unanswered = keys.next()
        #expect(keys.next() == unanswered)

        keys.markUsed()
        #expect(keys.next() != unanswered)
    }

    @Test func aResumeCarriesADifferentKeyThanItsLaunch() throws {
        var keys = ConnectionKeys()
        let launch = LaunchRequest(settings: StreamSettings(), remoteInputKey: keys.next())
        keys.markUsed()
        let resume = LaunchRequest(settings: StreamSettings(), remoteInputKey: keys.next())

        for name in ["rikey", "rikeyid"] {
            let first = try #require(launch.queryItems.first { $0.name == name }?.value)
            let second = try #require(resume.resumeQueryItems.first { $0.name == name }?.value)
            #expect(first != second)
        }
    }
}
