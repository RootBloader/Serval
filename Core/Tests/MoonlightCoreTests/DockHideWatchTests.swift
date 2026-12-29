import Testing
@testable import MoonlightCore

@Suite struct DockHideWatchTests {
    @Test func hiddenDockNeedsNothing() {
        var state = DockHideState()

        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: false) == .idle)
        #expect(state.observe(exposeIsShowing: true, dockIsOnScreen: false) == .idle)
    }

    @Test func dockLeftBehindByMissionControlIsAskedToHide() {
        var state = DockHideState()

        #expect(state.observe(exposeIsShowing: true, dockIsOnScreen: true) == .recheck)
        #expect(state.observe(exposeIsShowing: true, dockIsOnScreen: true) == .recheck)
        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: true) == .recheck)
        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: true) == .requestHide)
        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: false) == .idle)
    }

    @Test func dockStillHidingAfterAnOrdinaryReturnIsLeftAlone() {
        var state = DockHideState()

        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: true) == .recheck)
        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: false) == .idle)
        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: true) == .recheck)
    }

    @Test func requestsStopUntilTheDockGoesAway() {
        var state = DockHideState()

        _ = state.observe(exposeIsShowing: false, dockIsOnScreen: true)
        for _ in 0..<DockHideState.maximumRequests {
            #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: true) == .requestHide)
        }
        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: true) == .idle)

        _ = state.observe(exposeIsShowing: false, dockIsOnScreen: false)
        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: true) == .recheck)
        #expect(state.observe(exposeIsShowing: false, dockIsOnScreen: true) == .requestHide)
    }
}
