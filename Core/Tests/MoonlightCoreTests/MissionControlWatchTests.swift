import Testing
@testable import MoonlightCore

@Suite struct MissionControlWatchTests {
    @Test func visibleFirstSampleIsAnEntry() {
        var state = ExposeVisibilityState()

        #expect(state.observe(true) == true)
        #expect(state.observe(true) == nil)
        #expect(state.observe(false) == false)
        #expect(state.observe(false) == nil)
    }

    @Test func hiddenFirstSampleIsOnlyABaseline() {
        var state = ExposeVisibilityState()

        #expect(state.observe(false) == nil)
        #expect(state.observe(true) == true)
    }
}
