import AppKit
import OSLog
@testable import PiWork
import SwiftUI
import XCTest

/// Local diagnostic for sidebar scroll cost. Prints wall time for 60 scroll
/// steps through the real `SidebarView` and a plain `List` baseline.
@MainActor
final class SidebarScrollDiagnosticsTests: XCTestCase {
    /// Opt-in only: these cases open real windows and print timings, which
    /// makes them useless in CI and unsafe next to other cases. Run them with
    /// `PIWORK_SIDEBAR_SCROLL=1 xcodebuild test -only-testing:PiWorkTests/SidebarScrollDiagnosticsTests`
    /// and watch `log stream --predicate 'category == "SidebarScrollDiagnostics"'`.
    private func requireDiagnosticsOptIn() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["PIWORK_SIDEBAR_SCROLL"] == "1",
            "Set PIWORK_SIDEBAR_SCROLL=1 to run the sidebar scroll diagnostic."
        )
    }

    private static let log = Logger(subsystem: "cc.vibevibe.pi-work", category: "SidebarScrollDiagnostics")
    private func makeSessions(_ count: Int) -> [AgentHostSessionSummary] {
        (0..<count).map { index in
            AgentHostSessionSummary(
                id: "session-\(index)",
                path: "/tmp/session-\(index).jsonl",
                cwd: "/tmp/project",
                title: "Session \(index)",
                firstMessage: "",
                messageCount: 0,
                createdAt: "2026-11-04T00:00:00Z",
                modifiedAt: "2026-11-04T00:00:00Z"
            )
        }
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        for subview in view.subviews {
            if let found = findScrollView(in: subview) { return found }
        }
        return nil
    }

    private func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    private func run(
        _ label: String,
        view: some View,
        size: CGSize = CGSize(width: 280, height: 700)
    ) throws {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        let scrollView = try XCTUnwrap(findScrollView(in: host), "\(label): no scroll view")
        let clip = scrollView.contentView
        let maximum = max(0, (scrollView.documentView?.bounds.height ?? 0) - clip.bounds.height)
        var origin = clip.bounds.origin
        for _ in 0..<20 {
            origin.y += 40
            if origin.y >= maximum { origin.y = 0 }
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
            host.layoutSubtreeIfNeeded()
        }
        origin = .zero
        let cpuStart = cpuSeconds()
        var elapsed: [Double] = []
        for _ in 0..<60 {
            let start = CFAbsoluteTimeGetCurrent()
            origin.y += 40
            if origin.y >= maximum { origin.y = 0 }
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
            host.layoutSubtreeIfNeeded()
            elapsed.append(CFAbsoluteTimeGetCurrent() - start)
        }
        let total = elapsed.reduce(0, +)
        let slowest = elapsed.max() ?? 0
        let cpuDelta = cpuSeconds() - cpuStart
        let documentHeight = Double(scrollView.documentView?.bounds.height ?? 0)
        Self.log.notice(
            """
            \(label, privacy: .public) total_ms=\(total * 1000, format: .fixed(precision: 2)) \
            max_ms=\(slowest * 1000, format: .fixed(precision: 2)) \
            cpu_ms=\(cpuDelta * 1000, format: .fixed(precision: 2)) \
            doc=\(documentHeight, format: .fixed(precision: 0))
            """
        )
    }

    func testChatSidebarScrollCost() throws {
        try requireDiagnosticsOptIn()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SidebarScroll-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectStore = ProjectStore(storeURL: root.appendingPathComponent("projects.json"))
        let sessions = makeSessions(200)
        try run(
            "sidebar-200",
            view: SidebarView(
                projectStore: projectStore,
                selectedProject: .constant(nil),
                selectedTab: .constant(.chat),
                onAddFolder: {},
                onNewSession: {},
                onNewProjectSession: { _ in },
                chatSessions: sessions
            )
            .frame(width: 280, height: 700)
        )
    }

    func testWorkProjectSidebarScrollCost() throws {
        try requireDiagnosticsOptIn()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SidebarWorkScroll-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectStore = ProjectStore(storeURL: root.appendingPathComponent("projects.json"))
        for index in 0..<60 {
            projectStore.addProject(path: "/tmp/sidebar-project-\(index)", name: "Project \(index)")
        }
        try run(
            "projects-60",
            view: SidebarView(
                projectStore: projectStore,
                selectedProject: .constant(nil),
                selectedTab: .constant(.work),
                onAddFolder: {},
                onNewSession: {},
                onNewProjectSession: { _ in }
            )
            .frame(width: 280, height: 700)
        )
    }

    func testPlainProjectListScrollCost() throws {
        try requireDiagnosticsOptIn()
        let names = (0..<60).map { "Project \($0)" }
        try run(
            "plain-projects-60",
            view: List {
                ForEach(names, id: \.self) { name in
                    Text(name)
                        .lineLimit(1)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 280, height: 700)
        )
    }

    private func buttonRow(_ name: String, contextMenu: Bool, dialog: Bool) -> some View {
        Button {
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 14))
                    .frame(width: 18)
                Text(name)
                    .font(.system(size: 14))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .modifier(DiagnosticRowMenus(contextMenu: contextMenu, dialog: dialog))
    }

    func testButtonRowsOnly() throws {
        try requireDiagnosticsOptIn()
        try runMenuVariant("button", contextMenu: false, dialog: false)
    }
    func testButtonRowsWithContextMenu() throws {
        try requireDiagnosticsOptIn()
        try runMenuVariant("button+menu", contextMenu: true, dialog: false)
    }
    func testButtonRowsWithDialog() throws {
        try requireDiagnosticsOptIn()
        try runMenuVariant("button+dialog", contextMenu: false, dialog: true)
    }
    func testButtonRowsWithBoth() throws {
        try requireDiagnosticsOptIn()
        try runMenuVariant("button+both", contextMenu: true, dialog: true)
    }

    func testPlainListScrollCost() throws {
        try requireDiagnosticsOptIn()
        try run(
            "plain-200",
            view: List {
                ForEach(makeSessions(200)) { session in
                    Text(session.title)
                        .lineLimit(1)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 280, height: 700)
        )
    }
}

private struct DiagnosticRowMenus: ViewModifier {
    let contextMenu: Bool
    let dialog: Bool
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .modifier(DiagnosticContextMenu(enabled: contextMenu))
            .modifier(DiagnosticDialog(enabled: dialog, isPresented: $isPresented))
    }
}

private struct DiagnosticContextMenu: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.contextMenu {
                Button("Delete") {}
            }
        } else {
            content
        }
    }
}

private struct DiagnosticDialog: ViewModifier {
    let enabled: Bool
    @Binding var isPresented: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.confirmationDialog("Remove?", isPresented: $isPresented) {
                Button("Delete", role: .destructive) {}
            }
        } else {
            content
        }
    }
}

extension SidebarScrollDiagnosticsTests {
    fileprivate func runMenuVariant(_ label: String, contextMenu: Bool, dialog: Bool) throws {
        let names = (0..<60).map { "Project \($0)" }
        try run(
            label,
            view: List {
                ForEach(names, id: \.self) { name in
                    self.buttonRow(name, contextMenu: contextMenu, dialog: dialog)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 280, height: 700)
        )
    }
}
