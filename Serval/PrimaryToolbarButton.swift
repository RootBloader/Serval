import SwiftUI

/// Pair on the host browser, End Stream over a stream.
///
/// The toolbar item is always as wide as End Stream, & the capsule changes width
/// inside it. A toolbar takes an item's new size in one step, so a button that
/// resized its own item jumped from 85 to 128 points. Animating the item instead
/// lays the whole toolbar out again on every frame.
struct PrimaryToolbarButton: View {
    let isStreaming: Bool
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .trailing) {
            button(streaming: true).hidden()
            button(streaming: isStreaming)
        }
        // The gap a toolbar leaves beside an item that has the system's glass.
        .padding(.trailing, 4)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isStreaming)
    }

    private func button(streaming: Bool) -> some View {
        Button(role: streaming ? .destructive : nil, action: action) {
            HStack(spacing: 5) {
                Image(systemName: streaming ? "stop.fill" : "key.radiowaves.forward")
                    .imageScale(.large)
                    // `.replace` by itself means Magic Replace, which morphs one
                    // symbol into the other. Naming a direction is the plain swap.
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .frame(width: 20)
                BlendedWidthLayout(progress: streaming ? 1 : 0) {
                    word("Pair", isShown: !streaming)
                    word("End Stream", isShown: streaming)
                }
                // The longer word is cut by the capsule's edge, not by its own.
                .padding(.trailing, 10)
                .clipped()
                .padding(.trailing, -10)
            }
            // With the large glass style, the height of the toolbar's own capsule.
            .frame(height: 24)
            .padding(.horizontal, 2)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .fixedSize()
        .accessibilityLabel(streaming ? "End Stream" : "Pair")
        .help(streaming ? "End the stream and go back to the host page"
                        : "Pair with a host")
    }

    /// The old word is gone before the new one starts, so they're never read on
    /// top of each other.
    private func word(_ text: String, isShown: Bool) -> some View {
        Text(text)
            .fixedSize()
            .opacity(isShown ? 1 : 0)
            .animation(isShown ? .easeIn(duration: 0.16).delay(0.12) : .easeOut(duration: 0.1),
                       value: isShown)
    }
}

/// Two views at the same leading edge, in a width that goes from the first
/// one's to the second one's as `progress` goes from 0 to 1.
private struct BlendedWidthLayout: Layout {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews,
                      cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        guard sizes.count == 2 else { return .zero }
        return CGSize(width: sizes[0].width + (sizes[1].width - sizes[0].width) * progress,
                      height: max(sizes[0].height, sizes[1].height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        for view in subviews {
            view.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                       proposal: .unspecified)
        }
    }
}
