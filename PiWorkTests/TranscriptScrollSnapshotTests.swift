import AppKit
import SwiftUI
import XCTest
@testable import PiWork

@MainActor
final class TranscriptScrollSnapshotTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_000_000)

    func testSnapshotSurvivesWithinTheRestoreWindowAndExpiresAfterIt() {
        let store = TranscriptScrollSnapshotStore()
        store.save(
            anchorMessageID: "message-a",
            anchorOffset: 120,
            atBottom: false,
            for: "session-a",
            now: base
        )

        let inside = store.snapshot(
            for: "session-a",
            now: base.addingTimeInterval(TranscriptScrollSnapshotStore.maximumAge - 1)
        )
        XCTAssertEqual(inside?.anchorMessageID, "message-a")
        XCTAssertEqual(inside?.anchorOffset, 120)
        XCTAssertFalse(inside?.atBottom ?? true)

        XCTAssertNil(store.snapshot(
            for: "session-a",
            now: base.addingTimeInterval(TranscriptScrollSnapshotStore.maximumAge + 1)
        ))
        XCTAssertEqual(store.count, 0)
    }

    func testTouchRefreshesTimeSinceDepartureWithoutMovingTheAnchor() {
        let store = TranscriptScrollSnapshotStore()
        store.save(
            anchorMessageID: "message-a",
            anchorOffset: 80,
            atBottom: false,
            for: "session-a",
            now: base
        )
        store.touch("session-a", now: base.addingTimeInterval(240))

        let restored = store.snapshot(
            for: "session-a",
            now: base.addingTimeInterval(TranscriptScrollSnapshotStore.maximumAge + 200)
        )
        XCTAssertEqual(restored?.anchorMessageID, "message-a")
        XCTAssertEqual(restored?.anchorOffset, 80)
    }

    func testBottomFlagIsPreserved() {
        let store = TranscriptScrollSnapshotStore()
        store.save(
            anchorMessageID: "message-last",
            anchorOffset: -40,
            atBottom: true,
            for: "session-a",
            now: base
        )
        XCTAssertTrue(store.snapshot(for: "session-a", now: base)?.atBottom ?? false)
    }

    func testSnapshotStoreKeepsTheMostRecentEntriesBounded() {
        let store = TranscriptScrollSnapshotStore()
        for index in 0..<(TranscriptScrollSnapshotStore.maximumCount + 1) {
            store.save(
                anchorMessageID: "message-\(index)",
                anchorOffset: 0,
                atBottom: false,
                for: "session-\(index)",
                now: base.addingTimeInterval(TimeInterval(index) * 0.01)
            )
        }
        XCTAssertEqual(store.count, TranscriptScrollSnapshotStore.maximumCount)
        XCTAssertNil(store.snapshot(for: "session-0", now: base.addingTimeInterval(10)))
        XCTAssertNotNil(store.snapshot(
            for: "session-\(TranscriptScrollSnapshotStore.maximumCount)",
            now: base.addingTimeInterval(10)
        ))
    }

    func testRepeatedIdenticalWritesDoNotChurnTheTimestamp() {
        let store = TranscriptScrollSnapshotStore()
        store.save(
            anchorMessageID: "message-a",
            anchorOffset: 40,
            atBottom: false,
            for: "session-a",
            now: base
        )
        store.save(
            anchorMessageID: "message-a",
            anchorOffset: 40.1,
            atBottom: false,
            for: "session-a",
            now: base.addingTimeInterval(0.2)
        )
        let snapshot = store.snapshot(for: "session-a", now: base)
        XCTAssertEqual(snapshot?.savedAt, base)
    }

    func testAnchorSamplingIsThrottledButAcceptsTheNextWindow() {
        let throttle = TranscriptScrollSnapshotThrottle()
        XCTAssertTrue(throttle.shouldSample(now: base))
        XCTAssertFalse(throttle.shouldSample(now: base.addingTimeInterval(0.05)))
        XCTAssertTrue(
            throttle.shouldSample(
                now: base.addingTimeInterval(TranscriptScrollSnapshotThrottle.minimumInterval + 0.01)
            )
        )
    }
}
