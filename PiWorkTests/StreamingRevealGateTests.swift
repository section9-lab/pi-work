@testable import PiWork
import XCTest

/// The reveal gate is the P0 for "scrolling stutters while a reply streams".
/// A commit costs 10–12.4 ms of Markdown layout and the clock commits up to 30
/// times a second, so a gesture that overlaps those commits misses its 16.7 ms
/// frame budget. These cases pin the gate itself: deterministic quiet window,
/// no advances while held, and a drain once the gesture ends.
@MainActor
final class StreamingRevealGateTests: XCTestCase {
    func testQuietWindowOpensOnAWheelEventAndExpiresAfterIt() {
        let start = Date()
        ScrollActivity.reset()
        XCTAssertFalse(ScrollActivity.isActive(at: start))

        ScrollActivity.note(at: start)
        XCTAssertTrue(ScrollActivity.isActive(at: start))
        XCTAssertTrue(ScrollActivity.isActive(at: start.addingTimeInterval(ScrollActivity.quietInterval - 0.01)))
        XCTAssertFalse(ScrollActivity.isActive(at: start.addingTimeInterval(ScrollActivity.quietInterval + 0.01)))

        // A newer event extends the window.
        let retrigger = start.addingTimeInterval(ScrollActivity.quietInterval - 0.01)
        ScrollActivity.note(at: retrigger)
        XCTAssertTrue(ScrollActivity.isActive(at: retrigger.addingTimeInterval(ScrollActivity.quietInterval - 0.01)))

        ScrollActivity.reset()
        XCTAssertFalse(ScrollActivity.isActive(at: retrigger))
    }

    func testHeldClockDoesNotAdvanceAndDrainsOnceReleased() {
        let clock = StreamRevealClock(
            drainTime: 0.25,
            maxCharInterval: 0.005,
            maxCharsPerFrame: 200,
            minCommitInterval: 0
        )
        var commits = 0
        clock.onAdvance = { _ in commits += 1 }
        clock.isHeldBack = { true }

        let target = String(repeating: "streaming-character", count: 40)
        clock.setTarget(target)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))

        XCTAssertEqual(clock.displayedText, "", "a held clock must not advance its prefix")
        XCTAssertEqual(commits, 0, "a held clock must not commit layout work")
        XCTAssertTrue(clock.isRunning, "holding keeps the clock alive so it can resume")

        clock.isHeldBack = nil
        let deadline = Date(timeIntervalSinceNow: 2)
        while clock.displayedText != target, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }

        XCTAssertEqual(clock.displayedText, target, "the backlog must drain after the gesture")
        XCTAssertGreaterThan(commits, 0)
        clock.stop()
    }
}
