import Foundation
import Testing
@testable import MoonlightCore

/// When a silent host may only look silent, because this Mac is the one
/// without a network. Time is passed in, so nothing here waits.
@Suite struct ClientPathTests {
    private let start = ContinuousClock.now
    private func at(_ seconds: Double) -> ContinuousClock.Instant {
        start.advanced(by: .milliseconds(Int(seconds * 1000)))
    }

    /// A path that has been up for a while.
    private func steady() -> ClientPath {
        var path = ClientPath(at: start)
        _ = path.report(isUsable: true, interfaces: ["en0"], at: at(0.01))
        return path
    }

    @Test func theFirstReportIsABaseline() {
        var path = ClientPath(at: start)
        #expect(path.excusesSilence(at: start), "nothing is known yet")
        #expect(path.report(isUsable: true, interfaces: ["en0"], at: at(0.01)) == .none)
        #expect(!path.excusesSilence(at: at(0.01)))
    }

    /// A report that never came must not leave hosts unchecked.
    @Test func waitingForTheFirstReportEnds() {
        #expect(!ClientPath(at: start).excusesSilence(at: at(1)))
    }

    @Test func aShortOutageExcusesEveryHost() {
        var path = steady()
        #expect(path.report(isUsable: false, interfaces: [], at: at(60)) == .lost)
        #expect(path.excusesSilence(at: at(69.9)))
        #expect(path.report(isUsable: true, interfaces: ["en0"], at: at(66))
                == .changed(outage: .seconds(6)))
        #expect(!path.excusesSilence(at: at(66)))
    }

    @Test func aLongOutageStopsExcusingThem() {
        var path = steady()
        _ = path.report(isUsable: false, interfaces: [], at: at(60))
        #expect(!path.excusesSilence(at: at(70)))
    }

    /// The system reports a lost path more than once as interfaces go.
    @Test func moreNewsOfTheSameOutageDoesNotExtendIt() {
        var path = steady()
        _ = path.report(isUsable: false, interfaces: ["en0"], at: at(60))
        #expect(path.report(isUsable: false, interfaces: [], at: at(65)) == .none)
        #expect(!path.excusesSilence(at: at(70)))
    }

    /// Opening the window with Wi-Fi off, then turning it on.
    @Test func aPathThatStartsOutMissingIsAnOutage() {
        var path = ClientPath(at: start)
        #expect(path.report(isUsable: false, interfaces: [], at: at(0.01)) == .lost)
        #expect(path.excusesSilence(at: at(5)))
        #expect(path.report(isUsable: true, interfaces: ["en0"], at: at(5.01))
                == .changed(outage: .seconds(5)))
    }

    @Test func movingToAnotherInterfaceIsAChange() {
        var path = steady()
        #expect(path.report(isUsable: true, interfaces: ["en0", "en0"], at: at(1)) == .none)
        #expect(path.report(isUsable: true, interfaces: ["en0", "en5"], at: at(2))
                == .changed(outage: .zero))
        #expect(!path.excusesSilence(at: at(2)))
    }

    @Test func wakingGivesWiFiFiveSeconds() {
        var path = steady()
        path.woke(at: at(3600))
        #expect(path.excusesSilence(at: at(3604.9)))
        #expect(!path.excusesSilence(at: at(3605)))
    }

    /// Opening the lid shows the window, so the path watch starts just after
    /// the wake, and its first report can still describe the old connection.
    @Test func theFirstReportAfterAWakeDoesNotEndTheWait() {
        var path = ClientPath(at: at(0.2))
        path.woke(at: start)
        _ = path.report(isUsable: true, interfaces: ["en0"], at: at(0.21))
        #expect(path.excusesSilence(at: at(4.9)))
        _ = path.report(isUsable: false, interfaces: [], at: at(1))
        _ = path.report(isUsable: true, interfaces: ["en0"], at: at(3))
        #expect(!path.excusesSilence(at: at(3)), "Wi-Fi is back, so misses count again")
    }

    /// Waking during an outage never shortens it.
    @Test func wakingDoesNotCutAnOutageShort() {
        var path = steady()
        _ = path.report(isUsable: false, interfaces: [], at: at(60))
        path.woke(at: at(61))
        #expect(path.excusesSilence(at: at(69)))
    }
}
