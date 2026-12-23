import SwiftUI

/// One dissolve for every boundary around a stream: browser to connection
/// backdrop, backdrop to the first decoded frame, and stream back to browser.
/// All three read from this one curve so separate opacity animations cannot
/// stack into a long, muddy transition.
enum StreamCrossfadeMotion {
    static func animation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .easeInOut(duration: 0.36)
    }

    static func transition(reduceMotion: Bool) -> AnyTransition {
        .opacity.animation(animation(reduceMotion: reduceMotion))
    }
}
