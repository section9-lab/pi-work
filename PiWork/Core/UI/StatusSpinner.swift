import SwiftUI

/// The 16 pt activity ring used in chat status slots.
///
/// `ProgressView().controlSize(.mini)` is an AppKit `NSProgressIndicator`.
/// Pinned to a 16 pt frame it is proposed exactly its intrinsic length, and
/// AppKit answers every re-layout with `Invalid Configuration: … has an
/// maximum length (16.000650) that doesn't satisfy min (16.000650) <= max
/// (16.000650)` — measured on 0.1.62 at roughly one fault per display frame
/// while a reply streamed. A SwiftUI ring fills the same slot without
/// hosting an AppKit subview, so there is no intrinsic-size constraint left
/// to conflict with the frame.
struct StatusSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { context in
            Circle()
                .trim(from: 0, to: 0.28)
                .stroke(Color.primary.opacity(0.45), lineWidth: 1.4)
                .frame(width: 12, height: 12)
                .rotationEffect(.degrees(turnFraction(at: context.date) * 360))
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }

    /// One turn per 0.9 s, the cadence of the AppKit spinner this replaces.
    /// The angle comes from the frame timestamp, so re-layouts of an
    /// enclosing streaming bubble cannot restart or freeze the rotation.
    private func turnFraction(at date: Date) -> Double {
        let turn: TimeInterval = 0.9
        let elapsed = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: turn)
        return elapsed / turn
    }
}
