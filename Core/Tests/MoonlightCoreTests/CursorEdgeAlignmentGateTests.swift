import CoreGraphics
import Testing
@testable import MoonlightCore

@Suite struct CursorEdgeAlignmentGateTests {
    private let source = CGRect(x: 0, y: 0, width: 1_728, height: 1_117)

    @Test func offsetDisplayOpensOnlyItsSharedVerticalSpan() {
        let gate = CursorEdgeAlignmentGate(
            sourceFrame: source,
            displayFrames: [
                source,
                CGRect(x: 1_728, y: 120, width: 1_920, height: 1_080)
            ])

        #expect(!gate.allows(.right,
                             atAppKitScreenPoint: CGPoint(x: 1_730, y: 119)))
        #expect(gate.allows(.right,
                            atAppKitScreenPoint: CGPoint(x: 1_730, y: 120)))
        #expect(gate.allows(.right,
                            atAppKitScreenPoint: CGPoint(x: 1_730, y: 900)))
        #expect(!gate.allows(.right,
                             atAppKitScreenPoint: CGPoint(x: 1_730, y: 1_117)))

        #expect(gate.normalizedPassages == [
            CursorEdgeAlignmentGate.NormalizedPassage(
                edge: .right,
                lowerBound: 120 / source.height,
                upperBound: 1)
        ])
    }

    @Test func horizontalAlignmentUsesTheSharedHorizontalSpan() {
        let gate = CursorEdgeAlignmentGate(
            sourceFrame: source,
            displayFrames: [
                CGRect(x: 400, y: 1_117, width: 900, height: 700)
            ])

        #expect(!gate.allows(.top,
                             atAppKitScreenPoint: CGPoint(x: 399, y: 1_119)))
        #expect(gate.allows(.top,
                            atAppKitScreenPoint: CGPoint(x: 400, y: 1_119)))
        #expect(gate.allows(.top,
                            atAppKitScreenPoint: CGPoint(x: 1_299, y: 1_119)))
        #expect(!gate.allows(.top,
                             atAppKitScreenPoint: CGPoint(x: 1_300, y: 1_119)))

        #expect(gate.normalizedPassages == [
            CursorEdgeAlignmentGate.NormalizedPassage(
                edge: .top,
                lowerBound: 400 / source.width,
                upperBound: 1_300 / source.width)
        ])
    }

    @Test func cornerContactAndGapsDoNotCreatePassages() {
        let gate = CursorEdgeAlignmentGate(
            sourceFrame: source,
            displayFrames: [
                CGRect(x: 1_728, y: 1_117, width: 800, height: 600),
                CGRect(x: -801, y: 200, width: 800, height: 600),
                source
            ])

        #expect(!gate.allows(.right,
                             atAppKitScreenPoint: CGPoint(x: 1_730, y: 1_116)))
        #expect(!gate.allows(.top,
                             atAppKitScreenPoint: CGPoint(x: 1_727, y: 1_119)))
        #expect(!gate.allows(.left,
                             atAppKitScreenPoint: CGPoint(x: -2, y: 400)))
        #expect(!gate.allows(.none,
                             atAppKitScreenPoint: .zero))
        #expect(gate.normalizedPassages.isEmpty)
    }

    @Test func normalizedPassageIsRelativeToAnOffsetSourceDisplay() {
        let offsetSource = CGRect(x: 1_920, y: -200,
                                  width: 1_600, height: 900)
        let gate = CursorEdgeAlignmentGate(
            sourceFrame: offsetSource,
            displayFrames: [
                CGRect(x: 920, y: 100, width: 1_000, height: 400)
            ])

        #expect(gate.normalizedPassages == [
            CursorEdgeAlignmentGate.NormalizedPassage(
                edge: .left,
                lowerBound: 300 / offsetSource.height,
                upperBound: 700 / offsetSource.height)
        ])
    }
}
