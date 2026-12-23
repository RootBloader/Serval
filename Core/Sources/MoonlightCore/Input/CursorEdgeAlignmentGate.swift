import CoreGraphics

/// The exact parts of a fullscreen display edge that lead onto another macOS
/// display in the current global display arrangement.
///
/// `NSScreen.frame` rectangles use one AppKit-global coordinate space. Two
/// displays therefore share a traversable edge only when the corresponding
/// frame boundaries touch and their perpendicular spans overlap. Corner-only
/// contact has no span and deliberately creates no passage.
public struct CursorEdgeAlignmentGate: Sendable {
    /// One traversable portion of a source display edge, expressed from 0 to 1
    /// along that edge in AppKit's bottom-left coordinate system.
    ///
    /// Left and right passages run from the source display's bottom to top.
    /// Top and bottom passages run from left to right. Keeping this projection
    /// beside the gate's global-coordinate passage means a caller can draw the
    /// exact opening without independently rebuilding the display geometry.
    public struct NormalizedPassage: Sendable, Hashable {
        public var edge: CursorSyncEdge
        public var lowerBound: CGFloat
        public var upperBound: CGFloat

        public init(edge: CursorSyncEdge,
                    lowerBound: CGFloat,
                    upperBound: CGFloat) {
            self.edge = edge
            self.lowerBound = lowerBound
            self.upperBound = upperBound
        }
    }

    private struct Passage: Sendable {
        var edge: CursorSyncEdge
        var lowerBound: CGFloat
        var upperBound: CGFloat
    }

    private let sourceFrame: CGRect
    private let passages: [Passage]

    /// The same openings ``allows(_:atAppKitScreenPoint:)`` enforces, ready
    /// for a view whose bounds cover the source display.
    public var normalizedPassages: [NormalizedPassage] {
        passages.map { passage in
            let sourceMinimum: CGFloat
            let sourceLength: CGFloat
            switch passage.edge {
            case .left, .right:
                sourceMinimum = sourceFrame.minY
                sourceLength = sourceFrame.height
            case .top, .bottom:
                sourceMinimum = sourceFrame.minX
                sourceLength = sourceFrame.width
            case .none:
                return NormalizedPassage(edge: .none,
                                         lowerBound: 0,
                                         upperBound: 0)
            }
            guard sourceLength > 0 else {
                return NormalizedPassage(edge: passage.edge,
                                         lowerBound: 0,
                                         upperBound: 0)
            }
            return NormalizedPassage(
                edge: passage.edge,
                lowerBound: (passage.lowerBound - sourceMinimum) / sourceLength,
                upperBound: (passage.upperBound - sourceMinimum) / sourceLength)
        }
    }

    public init(sourceFrame: CGRect, displayFrames: [CGRect]) {
        let source = sourceFrame.standardized
        var passages: [Passage] = []
        passages.reserveCapacity(displayFrames.count)

        for rawCandidate in displayFrames {
            let candidate = rawCandidate.standardized
            guard candidate != source else { continue }

            if candidate.maxX == source.minX {
                Self.appendPassage(.left,
                                   sourceMin: source.minY,
                                   sourceMax: source.maxY,
                                   candidateMin: candidate.minY,
                                   candidateMax: candidate.maxY,
                                   to: &passages)
            }
            if candidate.minX == source.maxX {
                Self.appendPassage(.right,
                                   sourceMin: source.minY,
                                   sourceMax: source.maxY,
                                   candidateMin: candidate.minY,
                                   candidateMax: candidate.maxY,
                                   to: &passages)
            }
            if candidate.minY == source.maxY {
                Self.appendPassage(.top,
                                   sourceMin: source.minX,
                                   sourceMax: source.maxX,
                                   candidateMin: candidate.minX,
                                   candidateMax: candidate.maxX,
                                   to: &passages)
            }
            if candidate.maxY == source.minY {
                Self.appendPassage(.bottom,
                                   sourceMin: source.minX,
                                   sourceMax: source.maxX,
                                   candidateMin: candidate.minX,
                                   candidateMax: candidate.maxX,
                                   to: &passages)
            }
        }

        self.sourceFrame = source
        self.passages = passages
    }

    /// Whether this point lies in a non-zero aligned passage on `edge`.
    public func allows(_ edge: CursorSyncEdge,
                       atAppKitScreenPoint point: CGPoint) -> Bool {
        let coordinate: CGFloat
        switch edge {
        case .left, .right:
            coordinate = point.y
        case .top, .bottom:
            coordinate = point.x
        case .none:
            return false
        }

        return passages.contains {
            $0.edge == edge
                && coordinate >= $0.lowerBound
                && coordinate < $0.upperBound
        }
    }

    private static func appendPassage(
        _ edge: CursorSyncEdge,
        sourceMin: CGFloat,
        sourceMax: CGFloat,
        candidateMin: CGFloat,
        candidateMax: CGFloat,
        to passages: inout [Passage]
    ) {
        let lowerBound = max(sourceMin, candidateMin)
        let upperBound = min(sourceMax, candidateMax)
        guard lowerBound < upperBound else { return }
        passages.append(Passage(edge: edge,
                                lowerBound: lowerBound,
                                upperBound: upperBound))
    }
}
