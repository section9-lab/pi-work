import Foundation

/**
 * Throttles anchor capture independently of the write dedupe below. Scrolling
 * changes the anchor by more than the 0.5 pt write tolerance on every frame,
 * so the store's own guard cannot prevent an O(rows) capture per
 * bounds notification.
 */
@MainActor
final class TranscriptScrollSnapshotThrottle {
    static let minimumInterval: TimeInterval = 0.15
    private var lastSample: Date?

    func shouldSample(now: Date = Date()) -> Bool {
        if let lastSample,
           now.timeIntervalSince(lastSample) < Self.minimumInterval {
            return false
        }
        lastSample = now
        return true
    }
}

/// A reading position for one session. The message ID is the anchor; the
/// offset is that message's top relative to the viewport. A raw scroll offset
/// is not stable across paged history, but this pair is.
struct TranscriptScrollSnapshot: Equatable {
    let anchorMessageID: String
    let anchorOffset: CGFloat
    let atBottom: Bool
    let savedAt: Date
}

/// In-memory per-session scroll snapshots. Writes are cheap and idempotent;
/// the view calls them while the reader is stationary too, not only at switch
/// time. Snapshots expire so revisiting an old session lands at the latest
/// message instead of a stale reading position.
@MainActor
final class TranscriptScrollSnapshotStore {
    static let maximumAge: TimeInterval = 5 * 60
    static let maximumCount = 500
    /// The same position is rewritten at most once per second; this keeps
    /// layout callbacks from doing dictionary churn on every frame.
    static let rewriteInterval: TimeInterval = 1

    private var snapshots: [String: TranscriptScrollSnapshot] = [:]

    var count: Int { snapshots.count }

    func snapshot(for sessionID: String, now: Date = Date()) -> TranscriptScrollSnapshot? {
        guard let snapshot = snapshots[sessionID] else { return nil }
        guard now.timeIntervalSince(snapshot.savedAt) <= Self.maximumAge else {
            snapshots[sessionID] = nil
            return nil
        }
        return snapshot
    }

    func save(
        anchorMessageID: String,
        anchorOffset: CGFloat,
        atBottom: Bool,
        for sessionID: String,
        now: Date = Date()
    ) {
        if let existing = snapshots[sessionID],
           existing.anchorMessageID == anchorMessageID,
           abs(existing.anchorOffset - anchorOffset) < 0.5,
           existing.atBottom == atBottom,
           now.timeIntervalSince(existing.savedAt) < Self.rewriteInterval {
            return
        }
        snapshots[sessionID] = TranscriptScrollSnapshot(
            anchorMessageID: anchorMessageID,
            anchorOffset: anchorOffset,
            atBottom: atBottom,
            savedAt: now
        )
        prune(now: now)
    }

    /// Refresh the timestamp when the reader leaves a session. The TTL then
    /// measures time since departure, not time since the last scroll event.
    /// Unlike `snapshot(for:)`, this deliberately revives an old entry: the
    /// reader was in that session just now, and the clock starts at departure.
    func touch(_ sessionID: String, now: Date = Date()) {
        guard var snapshot = snapshots[sessionID] else { return }
        snapshot = TranscriptScrollSnapshot(
            anchorMessageID: snapshot.anchorMessageID,
            anchorOffset: snapshot.anchorOffset,
            atBottom: snapshot.atBottom,
            savedAt: now
        )
        snapshots[sessionID] = snapshot
    }

    func removeAll() {
        snapshots.removeAll(keepingCapacity: true)
    }

    private func prune(now: Date) {
        snapshots = snapshots.filter { now.timeIntervalSince($0.value.savedAt) <= Self.maximumAge }
        guard snapshots.count > Self.maximumCount else { return }
        let overflow = snapshots.count - Self.maximumCount
        let oldest = snapshots.sorted { $0.value.savedAt < $1.value.savedAt }.prefix(overflow)
        for (sessionID, _) in oldest {
            snapshots[sessionID] = nil
        }
    }
}
