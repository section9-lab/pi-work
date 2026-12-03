import AppKit
@testable import PiWork
import SwiftUI
import XCTest

@MainActor
final class TranscriptSessionRestoreTests: XCTestCase {
    private func summary(_ id: String) -> AgentHostSessionSummary {
        .init(id: id, path: "/tmp/\(id).jsonl", cwd: "/tmp/project", title: "Restore",
              firstMessage: "", messageCount: 0, createdAt: "", modifiedAt: "")
    }

    private func snapshot(_ messages: [AgentHostSessionMessage],
                          id: String) -> AgentHostSessionSnapshotResult {
        .init(session: .init(id: id, path: "/tmp/\(id).jsonl", cwd: "/tmp/project", title: "Restore"),
              messages: messages, history: nil, state: .idle, sequence: 0, turnId: nil,
              model: nil, thinkingLevel: .high, availableThinkingLevels: [.high],
              accessMode: .none, pendingApprovals: [])
    }

    private func user(_ id: String, _ text: String) -> AgentHostSessionMessage {
        .init(id: id, role: .user, content: [.text(text)], timestamp: "", provider: nil,
              model: nil, stopReason: nil, errorMessage: nil, toolCallId: nil,
              toolName: nil, isError: nil)
    }

    private func conversation(prefix: String) -> [AgentHostSessionMessage] {
        (1...36).map { index in
            let paragraphs = (1...8).map {
                "Paragraph \($0): the quick brown fox jumps over the lazy dog."
            }.joined(separator: "\n\n")
            return user("\(prefix)-\(index)", paragraphs)
        }
    }

    private func wait(_ description: String, timeout: Double = 8,
                      until condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard condition() else {
            XCTFail(description)
            throw NSError(domain: "SessionRestore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: description])
        }
    }

    private func findObserver(_ view: NSView) -> TranscriptUserScrollObserverView? {
        if let observer = view as? TranscriptUserScrollObserverView { return observer }
        return view.subviews.lazy.compactMap { self.findObserver($0) }.first
    }

    func testReturningToASessionRestoresTheReadingAnchorInsteadOfTheTail() async throws {
        let host = FakeAgentHost()
        let messagesA = conversation(prefix: "a")
        let messagesB = conversation(prefix: "b")
        await host.setSnapshot(snapshot(messagesA, id: "restore-a"))
        let store = SessionStore(service: host)
        try await store.openSession(summary("restore-a"), profile: .work, sessionDirectory: nil)
        await host.setSnapshot(snapshot(messagesB, id: "restore-b"))
        try await store.openSession(summary("restore-b"), profile: .work, sessionDirectory: nil)

        let controller = NSHostingController(rootView: ChatView(
            mode: .work, projects: [],
            selectedProject: .constant(PiProject(name: "Project", path: "/tmp/project")),
            sessionStore: store, composerDrafts: SessionComposerDraftStore(), onAddFolder: {}
        ).background(Color.white).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 840, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.orderFront(nil)
        controller.view.layoutSubtreeIfNeeded()
        defer { window.close() }

        try store.selectOpenSession(sessionId: "restore-a", profile: .work, cwd: "/tmp/project")
        try await wait("Session A never rendered") {
            controller.view.layoutSubtreeIfNeeded()
            guard let observer = self.findObserver(controller.view),
                  let viewport = observer.viewport,
                  let scroll = observer.enclosingScrollView,
                  let height = scroll.documentView?.bounds.height else { return false }
            return height > 1000 && viewport.frames["a-1"] != nil
        }

        guard let observer = findObserver(controller.view),
              let viewport = observer.viewport,
              let scroll = observer.enclosingScrollView,
              let document = scroll.documentView else {
            XCTFail("No transcript scroll view")
            return
        }

        // Move to a stable mid-history position, then wait for the snapshot
        // recorded from real bounds/preference callbacks.
        var bounds = scroll.contentView.bounds
        bounds.origin.y = document.isFlipped ? 2_000 : document.bounds.maxY - 2_640
        scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        try await Task.sleep(nanoseconds: 300_000_000)
        controller.view.layoutSubtreeIfNeeded()

        let messages = [PiChatMessage](store.records["restore-a"]?.transcript.map {
            PiChatMessage(message: $0, isStreaming: false)
        } ?? [])
        guard let expected = viewport.captureMessageAnchor(in: messages) else {
            XCTFail("No visible anchor before switching")
            return
        }

        try store.selectOpenSession(sessionId: "restore-b", profile: .work, cwd: "/tmp/project")
        try await wait("Session B never rendered") {
            controller.view.layoutSubtreeIfNeeded()
            return self.findObserver(controller.view)?.viewport?.frames["b-1"] != nil
        }
        try store.selectOpenSession(sessionId: "restore-a", profile: .work, cwd: "/tmp/project")

        var restoredOffset: CGFloat?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
            controller.view.layoutSubtreeIfNeeded()
            restoredOffset = self.findObserver(controller.view)?.viewport?.frames[expected.message.id]?.minY
            if let restoredOffset, abs(restoredOffset - expected.offset) <= 1 { break }
        }

        let offset = try XCTUnwrap(restoredOffset)
        XCTAssertEqual(offset, expected.offset, accuracy: 1,
                       "Returning to the session must restore the saved message anchor")
        await store.stop()
    }
    private func distanceFromBottom(_ scroll: NSScrollView) -> CGFloat? {
        guard let document = scroll.documentView else { return nil }
        return TranscriptScrollPresentation.distances(
            documentBounds: document.bounds,
            visibleRect: scroll.documentVisibleRect,
            isFlipped: document.isFlipped
        ).fromBottom
    }

    func testReturningToASessionThatWasAtTheBottomStillShowsTheLatestMessage() async throws {
        let host = FakeAgentHost()
        await host.setSnapshot(snapshot(conversation(prefix: "a"), id: "bottom-a"))
        let store = SessionStore(service: host)
        try await store.openSession(summary("bottom-a"), profile: .work, sessionDirectory: nil)
        await host.setSnapshot(snapshot(conversation(prefix: "b"), id: "bottom-b"))
        try await store.openSession(summary("bottom-b"), profile: .work, sessionDirectory: nil)

        let controller = NSHostingController(rootView: ChatView(
            mode: .work, projects: [],
            selectedProject: .constant(PiProject(name: "Project", path: "/tmp/project")),
            sessionStore: store, composerDrafts: SessionComposerDraftStore(), onAddFolder: {}
        ).background(Color.white).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 840, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.orderFront(nil)
        controller.view.layoutSubtreeIfNeeded()
        defer { window.close() }

        try store.selectOpenSession(sessionId: "bottom-a", profile: .work, cwd: "/tmp/project")
        try await wait("Session A never settled at the bottom") {
            controller.view.layoutSubtreeIfNeeded()
            guard let observer = self.findObserver(controller.view),
                  let scroll = observer.enclosingScrollView else { return false }
            return (self.distanceFromBottom(scroll) ?? .infinity) <= 32
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        try store.selectOpenSession(sessionId: "bottom-b", profile: .work, cwd: "/tmp/project")
        try await wait("Session B never rendered") {
            controller.view.layoutSubtreeIfNeeded()
            return self.findObserver(controller.view)?.viewport?.frames["b-1"] != nil
        }
        try store.selectOpenSession(sessionId: "bottom-a", profile: .work, cwd: "/tmp/project")
        try await wait("Returning to the bottom session did not reach the tail") {
            controller.view.layoutSubtreeIfNeeded()
            guard let observer = self.findObserver(controller.view),
                  let scroll = observer.enclosingScrollView else { return false }
            return (self.distanceFromBottom(scroll) ?? .infinity) <= 32
        }
        await store.stop()
    }

}
