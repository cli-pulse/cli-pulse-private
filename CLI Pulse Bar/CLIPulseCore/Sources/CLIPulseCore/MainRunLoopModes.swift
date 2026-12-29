#if os(macOS)
import AppKit

/// 1.68: keeps the main thread within reach while a button is held.
///
/// The first message any thread sends to `NSApplication` runs AppKit's one-time
/// set-up, and that set-up makes the event-tracking and modal-panel modes
/// common modes of the run loop of the thread it runs on. `SentrySDK.start`
/// sends such a message (to a subclass, in its first step), and `SentryLogger`
/// calls it on a background queue. In a launch where that came first, the main
/// run loop never got the two modes. Nothing showed until the first press of a
/// button: AppKit then waits for the release in event-tracking mode, where
/// neither the main queue nor the release itself could reach the main thread,
/// and the app stayed frozen until it was killed.
///
/// Compiled on its own by `MainRunLoopModesTests`, so it uses nothing else of
/// this module.
enum MainRunLoopModes {
    /// Call on the main thread before anything can reach AppKit on another one.
    static func register() {
        // AppKit's set-up, here and now. A class message, not
        // `NSApplication.shared`: that would create a plain `NSApplication`
        // before SwiftUI creates its own subclass.
        _ = NSApplication.version()
        // And in case another thread has been there already. Adding a mode that
        // is a common one does nothing.
        for mode in [RunLoop.Mode.eventTracking, .modalPanel] {
            CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(mode.rawValue as CFString))
        }
    }
}
#endif
