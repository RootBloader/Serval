import AppKit

/// Waits out a chord the user is physically holding, and says whether they held
/// it long enough.
///
/// A port of Chromium's hold-to-quit, `-[ConfirmQuitPanelController
/// runConfirmQuitLoopWithEvent:]` in
/// `chrome/browser/ui/cocoa/confirm_quit_panel_controller.mm`. It exists to
/// solve the problem Serval had: Command-Q auto-repeats, and an app that acts
/// on the keystroke leaves the chord still physically down when it goes away.
/// macOS hands the rest of that repeat to whichever app is frontmost next, so
/// quitting Serval quit the app behind it and beeped on the way past. Command-W
/// did the same to the host browser it had just returned to.
///
/// So nothing may happen until the keys are up, and the only trustworthy answer
/// to "are they up" is the window server's own key state. Asking the local
/// event monitor for a matching key-up does not work, because an app is not
/// guaranteed to be sent one: AppKit matches Command-Q as a menu key equivalent
/// before any monitor runs, that menu command moves focus, and the key-up goes
/// wherever focus went. Worse, each auto-repeat re-enters the same path and
/// re-reports the key as released, which fires the action mid-hold with the
/// chord still down.
///
/// Three pieces, all Chromium's:
///
///  - The loop condition is `CGEventSourceKeyState`, the physical state of the
///    key, polled rather than inferred from events. Measured against an ad-hoc
///    signed bundle carrying only `com.apple.security.app-sandbox`: the
///    combined-session-state reads answer inside the sandbox exactly as they do
///    outside it, so Serval's container costs this nothing.
///  - Only key-up events are dequeued while it spins. Everything else, the
///    auto-repeat included, stays in the queue undelivered, so the chord cannot
///    re-enter this or reach the responder chain behind it.
///  - The queue is discarded on the way out, so the repeats that piled up
///    during the hold are not replayed once the app starts listening again.
@MainActor
enum KeyHold {
    /// How long a poll waits for a key-up before looking at the clock again.
    ///
    /// Chromium waits 100 ms a turn because its panel only has to hold still.
    /// Serval checks at 60 Hz so releasing a rejected hold feels immediate.
    /// The visible progress is one compositor animation and does not depend on
    /// this polling cadence.
    private static let pollInterval: TimeInterval = 1.0 / 60

    /// Spins until `keyCode` comes up, reporting progress from 0 to 1 towards
    /// `duration` as it goes.
    ///
    /// Blocks the main thread for as long as the key is held, which is the
    /// point: the app is meant to be doing nothing else, and no keystroke may
    /// reach the host or the responder chain until the question is settled.
    /// Video, audio, and the stream's own threads are untouched.
    ///
    /// `onProgress` is called with 1 at the moment the hold completes, which is
    /// where the caller commits: Chromium fades its windows there while the
    /// process itself waits for the key. Serval's overlay says to release at
    /// that point, naming the physical action still required.
    ///
    /// - Returns: whether the key was still down when `duration` elapsed.
    static func waitOut(keyCode: UInt16,
                        for duration: TimeInterval,
                        onProgress: (Double) -> Void) -> Bool {
        let key = CGKeyCode(keyCode)
        // A key that is not down has no hold in it. This is the menu item
        // clicked with the mouse and the synthesized event: there is nothing to
        // wait for, and waiting would sit here until something else came up.
        guard CGEventSource.keyState(.combinedSessionState, key: key) else { return false }

        let started = Date()
        var isCommitted = false
        var lastKeyUp: NSEvent?
        repeat {
            // Dequeues without dispatching. A key-up for some other key is
            // taken too, and deliberately ignored: only the physical state of
            // this key decides when the loop ends, and pulling every key-up out
            // keeps the queue from filling with events nobody will read.
            if let keyUp = NSApp.nextEvent(matching: .keyUp,
                                           until: Date() + pollInterval,
                                           inMode: .eventTracking,
                                           dequeue: true) {
                lastKeyUp = keyUp
            }
            if !isCommitted {
                let progress = min(Date().timeIntervalSince(started) / duration, 1)
                onProgress(progress)
                isCommitted = progress >= 1
            }
        } while CGEventSource.keyState(.combinedSessionState, key: key)

        // A nil `lastKeyUp` discards the whole queue, which is the right
        // reading of it here: the key came up without its event ever being
        // dequeued, so there is no boundary to keep anything after.
        NSApp.discardEvents(matching: .any, before: lastKeyUp)
        return isCommitted
    }
}
