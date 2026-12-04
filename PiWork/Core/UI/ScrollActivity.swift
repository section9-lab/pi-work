import AppKit
import Foundation

/// Process-wide "a scroll gesture is in flight" signal.
///
/// A streaming Markdown commit costs 10–12.4 ms (`bench/markdown-streaming`,
/// Release, 4.6 KB / 9.2 KB fixtures) and `StreamRevealClock` commits up to 30
/// times a second. AppKit runs scroll gestures in `NSEventTrackingRunLoopMode`
/// and that timer is registered for `.common`, so the commits keep landing
/// inside the gesture and the scroll misses its 16.7 ms frame budget. The
/// transcript and the sidebar live in the same window, so both feel it.
///
/// The signal is deliberately not `@Published`: writing SwiftUI state on every
/// wheel event would invalidate the view tree this gate exists to protect.
/// The quiet interval covers trackpad momentum, which keeps posting events
/// until it settles.
@MainActor
enum ScrollActivity {
    /// How long after the last wheel event the gesture still counts as live.
    /// Trackpad and mouse wheels post events every display frame, so this only
    /// has to bridge the gaps inside one gesture; a longer window would keep
    /// the reveal frozen while the reader is already reading history again.
    static let quietInterval: TimeInterval = 0.15

    private static var lastEventAt: TimeInterval = -.greatestFiniteMagnitude
    private static var monitor: Any?

    /// Observes wheel events for the whole application, including the sidebar
    /// and nested lists that a transcript-only monitor would never see.
    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            note()
            return event
        }
    }

    static func note(at date: Date = Date()) {
        lastEventAt = date.timeIntervalSinceReferenceDate
    }

    static func reset() {
        lastEventAt = -.greatestFiniteMagnitude
    }

    static var isActive: Bool { isActive(at: Date()) }

    static func isActive(at date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate - lastEventAt < quietInterval
    }
}
