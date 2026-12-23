import AppKit
import MoonlightCore
import SwiftUI

/// Lights only the pieces of a fullscreen edge that lead to another macOS
/// display. The spans come from the input gate itself; this view owns no
/// display-arrangement policy.
struct CursorHandoffGlow: View {
    /// Total time from the beam appearing to its fade completing.
    private static let presentationDuration = Duration.milliseconds(1_800)
    private static let fadeDuration = Duration.milliseconds(350)

    @Bindable var controller: StreamController
    @State private var screenGeneration = 0
    @State private var isVisible = true

    var body: some View {
        let _ = screenGeneration
        let passages = controller.isCursorHandoffEnabled
            ? controller.cursorHandoffPassages : []

        GeometryReader { proxy in
            ForEach(passages, id: \.self) { passage in
                CursorHandoffBeam(passage: passage, surfaceSize: proxy.size)
            }
        }
        .opacity(isVisible ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didChangeScreenParametersNotification)) { _ in
            // NSScreen isn't observable. StreamFullscreenMode refreshes its
            // saved gate from this same notification; this invalidates the
            // projection after that refresh.
            screenGeneration += 1
        }
        .task {
            // This view is inserted by the fullscreen state itself, so the
            // task runs once per entry. Leave enough of the 1.8 seconds for a
            // soft disappearance instead of holding for 1.8 and then fading.
            try? await Task.sleep(
                for: Self.presentationDuration - Self.fadeDuration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: Self.fadeDuration.timeInterval)) {
                isVisible = false
            }
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let components = self.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1e18
    }
}

/// A sharp seam over a wider inward reflection. The miniplayer in Now Playing
/// Plus uses the same three ingredients at its bottom edge: a bright catch,
/// saturated light immediately behind it, and a long soft falloff into the
/// content. One eased mask covers all three, so a partial display overlap fades
/// away as one piece instead of leaving the line or the halo with a square end.
private struct CursorHandoffBeam: View {
    let passage: CursorEdgeAlignmentGate.NormalizedPassage
    let surfaceSize: CGSize

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Serval's orange from AccentColor.colorset. Reading the asset rather than
    /// copying its RGB values keeps this cue on the same colour as the rest of
    /// the app if the theme changes later.
    private let beamColor = Color.accentColor

    var body: some View {
        let lower = min(max(passage.lowerBound, 0), 1)
        let upper = min(max(passage.upperBound, lower), 1)

        switch passage.edge {
        case .left, .right:
            let length = surfaceSize.height * (upper - lower)
            let depth = min(58, max(34, surfaceSize.width * 0.035))
            beam(length: length)
                .frame(width: depth, height: length)
                .position(
                    x: passage.edge == .left ? depth / 2
                                              : surfaceSize.width - depth / 2,
                    // Gate coordinates rise from the bottom; SwiftUI's rise
                    // from the top.
                    y: surfaceSize.height * (1 - upper) + length / 2)

        case .top, .bottom:
            let length = surfaceSize.width * (upper - lower)
            let depth = min(58, max(34, surfaceSize.height * 0.05))
            beam(length: length)
                .frame(width: length, height: depth)
                .position(
                    x: surfaceSize.width * lower + length / 2,
                    y: passage.edge == .top ? depth / 2
                                             : surfaceSize.height - depth / 2)

        case .none:
            EmptyView()
        }
    }

    private func beam(length: CGFloat) -> some View {
        ZStack {
            // The broad reflection. Its blur is clipped by the window at the
            // outside edge, so every visible pixel falls inward over video.
            Rectangle()
                .fill(inwardGradient(
                    edgeColor: beamColor.opacity(reduceTransparency ? 0.25 : 0.62),
                    middleColor: beamColor.opacity(reduceTransparency ? 0.08 : 0.19)))
                .blur(radius: reduceTransparency ? 5 : 13)

            // A tighter saturated band gives the glow shape instead of reading
            // as a transparent wash over the stream.
            Rectangle()
                .fill(inwardGradient(
                    edgeColor: beamColor.opacity(0.78),
                    middleColor: beamColor.opacity(reduceTransparency ? 0.13 : 0.28)))
                .blur(radius: reduceTransparency ? 1 : 4)

            // The reflected edge itself. It stays orange rather than turning
            // into an unrelated white or cyan stripe at its brightest point.
            Rectangle()
                .fill(inwardGradient(
                    edgeColor: beamColor.opacity(0.92),
                    middleColor: beamColor.opacity(0.34),
                    middleLocation: 0.13))
        }
        .mask(passageEndMask)
        .blendMode(.plusLighter)
        .compositingGroup()
        // Half the original composited result. Applying this after the three
        // layers have mixed keeps their proportions and makes the whole cue
        // exactly 50% quieter.
        .opacity(length > 0.5 ? 0.5 : 0)
    }

    private func inwardGradient(
        edgeColor: Color,
        middleColor: Color,
        middleLocation: CGFloat = 0.32
    ) -> LinearGradient {
        LinearGradient(
            stops: [
                .init(color: edgeColor, location: 0),
                .init(color: middleColor, location: middleLocation),
                .init(color: .clear, location: 1),
            ],
            startPoint: outsideEdge,
            endPoint: insideEdge)
    }

    /// A smoothstep-shaped eighteen-percent ramp at each end. The earlier 6%
    /// linear ramp ended too quickly on a full-height shared edge, leaving a
    /// visible cutoff through both the seam and its blurred reflection.
    private var passageEndMask: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .white.opacity(0.05), location: 0.04),
                .init(color: .white.opacity(0.22), location: 0.09),
                .init(color: .white.opacity(0.58), location: 0.14),
                .init(color: .white, location: 0.18),
                .init(color: .white, location: 0.82),
                .init(color: .white.opacity(0.58), location: 0.86),
                .init(color: .white.opacity(0.22), location: 0.91),
                .init(color: .white.opacity(0.05), location: 0.96),
                .init(color: .clear, location: 1),
            ],
            startPoint: passage.edge == .left || passage.edge == .right
                ? .top : .leading,
            endPoint: passage.edge == .left || passage.edge == .right
                ? .bottom : .trailing)
    }

    private var outsideEdge: UnitPoint {
        switch passage.edge {
        case .left: .leading
        case .right: .trailing
        case .top: .top
        case .bottom: .bottom
        case .none: .center
        }
    }

    private var insideEdge: UnitPoint {
        switch passage.edge {
        case .left: .trailing
        case .right: .leading
        case .top: .bottom
        case .bottom: .top
        case .none: .center
        }
    }
}
