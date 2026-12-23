import AppKit

/// Serval's one AppKit-owned main window.
///
/// AppKit automatically runs every titled window through `constrainFrameRect`
/// when it is shown or resized. On a MacBook with a camera housing that changes
/// a physical-screen frame into the 32-point-shorter safe frame. This subclass
/// disables that one constraint only while Serval's custom fullscreen mode owns
/// the geometry; ordinary browser and stream windows keep AppKit's behavior.
final class StreamPresentationWindow: NSWindow {
    var allowsUnconstrainedFullscreenFrame = false
    var enforcesLiveResizeMinimum = false
    private var liveResizeMinimumFrameSize = NSSize.zero

    /// Where AppKit's fullscreen command goes. Set while a stream owns this
    /// window and nil the rest of the time, which is what makes the browser
    /// window a window with no fullscreen rather than one with a broken button.
    var customFullscreenToggle: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// Never save or restore window geometry through `Saved Application State`.
    /// A force-quit or crash while fullscreen would otherwise reopen the next
    /// launch with the host browser stretched across the display.
    override func encodeRestorableState(with coder: NSCoder) {}
    override func restoreState(with coder: NSCoder) {}

    /// Every route into fullscreen ends here: the green button, the system
    /// View menu's Enter Full Screen item, and the Globe-F that item carries.
    /// Each one runs Serval's own fullscreen mode instead.
    ///
    /// `super` is never called, so the window cannot enter AppKit's native
    /// fullscreen by any route. That mode puts the window in its own Space and
    /// reserves the camera housing on a MacBook panel, which is the whole
    /// reason `StreamFullscreenMode` exists.
    override func toggleFullScreen(_ sender: Any?) {
        customFullscreenToggle?()
    }

    /// The closest a window can sit to the stream's proportions.
    ///
    /// Not exact, because no window can be: AppKit rounds a content size to
    /// whole points and rounds it up. Asked for 1000 by 562.5, a 2x-backed
    /// window measured 1000 by 563, and 16:9 has no whole-point size at that
    /// width at all. What this removes is the avoidable half of the error,
    /// which is rounding the two dimensions separately: the height follows
    /// from the width and the ratio, so the result is off by at most the one
    /// rounding AppKit is going to do anyway. The layer absorbs the remainder
    /// in `LayerHostingView.applyVideoGravity()`.
    static func aspectExactContentSize(_ proposed: NSSize,
                                       ratio: NSSize) -> NSSize {
        guard ratio.width > 0, ratio.height > 0 else { return proposed }
        let width = proposed.width.rounded()
        return NSSize(width: width,
                      height: (width * ratio.height / ratio.width).rounded())
    }

    /// The frame size for a proposed one, with its content on the exact ratio.
    /// Nothing to do for a window with no aspect lock, which is the browser.
    func aspectExactFrameSize(_ proposed: NSSize) -> NSSize {
        let ratio = contentAspectRatio
        guard ratio.width > 0, ratio.height > 0 else { return proposed }
        let proposedFrame = NSRect(origin: .zero, size: proposed)
        let chrome = proposed.height - contentRect(forFrameRect: proposedFrame).height
        let content = Self.aspectExactContentSize(
            contentRect(forFrameRect: proposedFrame).size, ratio: ratio)
        return NSSize(width: proposed.width, height: content.height + chrome)
    }

    /// Converts once when browser chrome is installed. Live resize then needs
    /// no view measurement or content-to-frame conversion.
    func setLiveResizeMinimumContentSize(_ contentSize: NSSize) {
        liveResizeMinimumFrameSize = frameRect(
            forContentRect: NSRect(origin: .zero, size: contentSize)).size
    }

    /// Clamps the size proposed by AppKit's live resize loop.
    func constrainLiveResizeFrameSize(_ proposedSize: NSSize) -> NSSize {
        guard enforcesLiveResizeMinimum else { return proposedSize }
        return NSSize(width: max(proposedSize.width, liveResizeMinimumFrameSize.width),
                      height: max(proposedSize.height, liveResizeMinimumFrameSize.height))
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        guard !allowsUnconstrainedFullscreenFrame else { return frameRect }
        var constrained = super.constrainFrameRect(frameRect, to: screen)
        let minimumSize = constrainLiveResizeFrameSize(constrained.size)
        if minimumSize != constrained.size {
            let top = constrained.maxY
            constrained.size = minimumSize
            constrained.origin.y = top - minimumSize.height
        }
        return constrained
    }
}

/// `NSWindow.minSize` can be replaced while an `NSHostingController` updates
/// its constraints. This delegate is the final live-resize boundary: every
/// frame produced by a user's drag passes through it before AppKit applies it.
final class StreamPresentationWindowDelegate: NSObject, NSWindowDelegate {
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let window = sender as? StreamPresentationWindow else { return frameSize }
        // The aspect correction goes after the minimum, so a drag held against
        // the floor is still on the stream's exact proportions.
        return window.aspectExactFrameSize(
            window.constrainLiveResizeFrameSize(frameSize))
    }
}
