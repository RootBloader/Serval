import Foundation
import Testing
@testable import MoonlightCore

@Suite struct LocalNetworkAccessTests {
    @Test func localNetworkAccessCheckHonorsTaskCancellation() async {
        let clock = ContinuousClock()
        let task = Task {
            await LocalNetworkAccess.check(address: "192.0.2.1", port: 9411,
                                           timeout: .seconds(5))
        }
        try? await Task.sleep(for: .milliseconds(50))
        let cancelledAt = clock.now
        task.cancel()
        let result = await task.value
        let elapsed = cancelledAt.duration(to: clock.now)
        #expect(result == .allowed)
        #expect(elapsed < .seconds(2))
    }
}
