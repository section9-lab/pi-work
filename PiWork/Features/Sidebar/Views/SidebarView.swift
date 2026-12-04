import AppKit
import SwiftUI

/// Left sidebar: a segmented tab header, and — depending on which tab is
/// selected — either the "Chat" conversation-history list or the "Work"
/// folder workspace (nav placeholders + linked project folders), plus a
/// bottom-anchored account row. Layout mirrors the reference design.
///
/// The scrollable/selectable portion is a real system sidebar list
/// (`List(selection:)` + `.listStyle(.sidebar)`), not a hand-rolled
/// `ScrollView`/`VStack` — this gets keyboard navigation, hover states, and
/// accessibility for free from AppKit, while row content still renders our
/// own custom look via `.listRowBackground(Color.clear)` +
/// `.listRowInsets(EdgeInsets())`.

/// Which of the two sidebar surfaces is currently shown below the tab
/// header. `.chat` is project-free conversation; `.work` adds linked-folder
/// selection and project tools.
enum SidebarTab: Int, Hashable {
    case chat = 0
    case work = 1

    var showsProjectSelection: Bool { self == .work }
}

enum SidebarCustomDestination: Hashable {
    case schedule
    case skills
    case connectedApps

    var title: String {
        switch self {
        case .schedule: return L10n.string("sidebar.schedule")
        case .skills: return L10n.string("sidebar.skills")
        case .connectedApps: return L10n.string("sidebar.extensions")
        }
    }

    var icon: String {
        switch self {
        case .schedule: return "clock"
        case .skills: return "doc.text"
        case .connectedApps: return "puzzlepiece.extension"
        }
    }
}

struct SidebarView: View {
    @ObservedObject var projectStore: ProjectStore
    @Binding var selectedProject: PiProject?
    @Binding var selectedTab: SidebarTab
    var onAddFolder: () -> Void
    var onNewSession: () -> Void
    var onNewProjectSession: (PiProject) -> Void
    var chatSessions: [AgentHostSessionSummary] = []
    var selectedChatSessionId: String?
    var pendingChatSessionId: String?
    var onSelectChatSession: (AgentHostSessionSummary) -> Void = { _ in }
    var onDeleteChatSession: (AgentHostSessionSummary) -> Void = { _ in }
    var workSessionsByProjectPath: [String: [AgentHostSessionSummary]] = [:]
    var activeSessionIDs: Set<String> = []
    var unreadSessionIDs: Set<String> = []
    var interruptedSessionIDs: Set<String> = []
    var selectedWorkSidebarItem: WorkSidebarItem?
    var pendingWorkSidebarItem: WorkSidebarItem?
    var onSelectWorkSession: (PiProject, AgentHostSessionSummary) -> Void = { _, _ in }
    var onDeleteWorkSession: (PiProject, AgentHostSessionSummary) -> Void = { _, _ in }
    var onDeleteWorkProject: (PiProject) -> Void = { _ in }
    var onSelectCustomDestination: (SidebarCustomDestination?) -> Void = { _ in }
    var updateController: AppUpdateController?

    @State private var selectedCustomDestination: SidebarCustomDestination?
    @State private var projectDisclosureState = ProjectDisclosureState()
    @State private var sessionListDisclosureState = ProjectDisclosureState()
    @State private var pendingProjectDeletion: PiProject?

    var body: some View {
        VStack(spacing: 0) {
            SidebarTabHeader(selectedTab: $selectedTab)
                .padding(.horizontal, 10)
                .padding(.top, 14)
                .padding(.bottom, 6)
                .compositingGroup()

            switch selectedTab {
            case .chat:
                List(selection: $selectedProject) {
                    Section {
                        NavRow(
                            icon: "square.and.pencil",
                            title: L10n.string("sidebar.new"),
                            isSelected: false
                        ) {
                            selectedCustomDestination = nil
                            onSelectCustomDestination(nil)
                            onNewSession()
                        }
                        .equatable()
                    }

                    Section {
                        ForEach(chatSessions) { session in
                            ChatSessionRow(
                                session: session,
                                showsActivity: activeSessionIDs.contains(session.id),
                                showsUnread: unreadSessionIDs.contains(session.id),
                                showsInterrupted: interruptedSessionIDs.contains(session.id),
                                showsOpening: pendingChatSessionId == session.id,
                                isSelected: (pendingChatSessionId ?? selectedChatSessionId) == session.id,
                                action: {
                                    selectedProject = nil
                                    selectedCustomDestination = nil
                                    onSelectCustomDestination(nil)
                                    onSelectChatSession(session)
                                },
                                onDelete: { onDeleteChatSession(session) }
                            )
                            .equatable()
                        }
                    } header: {
                        SectionLabel(L10n.string("sidebar.history"))
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)

            case .work:
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        navigationRow(.schedule)
                        navigationRow(.skills)
                        navigationRow(.connectedApps)
                    }
                    .padding(.top, 8)

                    LinkedFoldersHeader(onAddFolder: onAddFolder)
                        .padding(.horizontal, 14)
                        .padding(.top, 14)
                        .padding(.bottom, 2)

                    List {
                        Section {
                            ForEach(projectStore.projects) { project in
                                let sessions = workSessionsByProjectPath[project.path] ?? []
                                let isExpanded = projectDisclosureState.isExpanded(project.id)
                                let showsAllSessions = sessionListDisclosureState.isExpanded(project.id)
                                let sessionList = SidebarSessionList(
                                    sessions: sessions,
                                    isExpanded: showsAllSessions,
                                    selectedSessionID: displayedWorkSessionID(in: project)
                                )
                                FolderRow(
                                    project: project,
                                    isSelected: displayedWorkSidebarItem == .project(project.id),
                                    isExpanded: isExpanded,
                                    onToggle: { toggleProject(project.id) },
                                    onNewSession: {
                                        expandProject(project.id)
                                        onNewProjectSession(project)
                                    },
                                    onDelete: { pendingProjectDeletion = project }
                                )
                                .equatable()

                                if isExpanded {
                                    if sessions.isEmpty {
                                        WorkSessionEmptyState()
                                    } else {
                                        ForEach(sessionList.visibleSessions) { session in
                                            WorkSessionRow(
                                                session: session,
                                                showsActivity: activeSessionIDs.contains(session.id),
                                                showsUnread: unreadSessionIDs.contains(session.id),
                                                showsInterrupted: interruptedSessionIDs.contains(session.id),
                                                showsOpening: pendingWorkSidebarItem == .session(
                                                    projectID: project.id,
                                                    sessionID: session.id
                                                ),
                                                isSelected: displayedWorkSidebarItem == .session(
                                                        projectID: project.id,
                                                        sessionID: session.id
                                                    ),
                                                action: {
                                                    selectedCustomDestination = nil
                                                    onSelectCustomDestination(nil)
                                                    onSelectWorkSession(project, session)
                                                },
                                                onDelete: { onDeleteWorkSession(project, session) }
                                            )
                                            .equatable()
                                        }
                                        if sessionList.canToggle {
                                            WorkSessionListToggleRow(
                                                projectID: project.id,
                                                isExpanded: showsAllSessions,
                                                hiddenCount: sessionList.hiddenCount,
                                                action: { sessionListDisclosureState.toggle(project.id) }
                                            )
                                            .equatable()
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                }
            }

            UserFooterView(updateController: updateController)
                .padding(.horizontal, 15)
                .padding(.top, 8)
                .padding(.bottom, 18)
                .compositingGroup()
                .frame(maxWidth: .infinity)
        }
        .background {
            if #available(macOS 26.0, *), NativeSidebarBackdropStabilizer.isRequired {
                NativeSidebarBackdropStabilizer()
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: selectedProject?.id) { projectID in
            if projectID != nil { selectedCustomDestination = nil }
        }
        .confirmationDialog(
            pendingProjectDeletion.map {
                L10n.format("sidebar.remove_project_title", $0.name)
            } ?? L10n.string("sidebar.remove_project"),
            isPresented: Binding(
                get: { pendingProjectDeletion != nil },
                set: { if !$0 { pendingProjectDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.string("sidebar.remove_project_action"), role: .destructive) {
                if let project = pendingProjectDeletion {
                    pendingProjectDeletion = nil
                    onDeleteWorkProject(project)
                }
            }
            Button(L10n.string("common.cancel"), role: .cancel) {
                pendingProjectDeletion = nil
            }
        } message: {
            Text(L10n.string("sidebar.remove_project_message"))
        }
    }

    private var displayedWorkSidebarItem: WorkSidebarItem? {
        pendingWorkSidebarItem ?? selectedWorkSidebarItem
    }

    private func displayedWorkSessionID(in project: PiProject) -> String? {
        guard case let .session(projectID, sessionID)? = displayedWorkSidebarItem,
              projectID == project.id else { return nil }
        return sessionID
    }

    private func navigationRow(_ destination: SidebarCustomDestination) -> some View {
        NavRow(
            icon: destination.icon,
            title: destination.title,
            isSelected: selectedCustomDestination == destination
        ) {
            selectedProject = nil
            selectedCustomDestination = destination
            onSelectCustomDestination(destination)
        }
        .equatable()
    }

    private func toggleProject(_ projectID: UUID) {
        withAnimation(.easeOut(duration: 0.16)) {
            projectDisclosureState.toggle(projectID)
        }
    }

    private func expandProject(_ projectID: UUID) {
        guard !projectDisclosureState.isExpanded(projectID) else { return }
        toggleProject(projectID)
    }
}

@available(macOS 26.0, *)
private struct NativeSidebarBackdropStabilizer: NSViewRepresentable {
    static var isRequired: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
    }

    func makeNSView(context: Context) -> NativeSidebarBackdropAnchor {
        NativeSidebarBackdropAnchor()
    }

    func updateNSView(_ nsView: NativeSidebarBackdropAnchor, context: Context) {
        nsView.stabilizeBackdrop()
    }
}

@available(macOS 26.0, *)
final class NativeSidebarBackdropAnchor: NSView {
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        stabilizeBackdrop()
        DispatchQueue.main.async { [weak self] in
            self?.stabilizeBackdrop()
        }
    }

    func stabilizeBackdrop() {
        guard let glass = firstGlassAncestor(),
              let container = glass.superview,
              let glassIndex = container.subviews.firstIndex(where: { $0 === glass }),
              glass.frame.minX > container.bounds.minX else {
            return
        }

        let outerBackdrop = container.subviews[..<glassIndex].last { sibling in
            sibling.frame.isApproximatelyEqual(to: container.bounds)
        }
        outerBackdrop?.isHidden = true
    }

    private func firstGlassAncestor() -> NSGlassEffectView? {
        var ancestor = superview
        while let current = ancestor {
            if let glass = current as? NSGlassEffectView {
                return glass
            }
            ancestor = current.superview
        }
        return nil
    }
}

private extension NSRect {
    func isApproximatelyEqual(to other: NSRect) -> Bool {
        abs(minX - other.minX) < 0.5
            && abs(minY - other.minY) < 0.5
            && abs(width - other.width) < 0.5
            && abs(height - other.height) < 0.5
    }
}

private extension View {
    /// Selected rows get one concrete pill; unselected rows pay no shape path.
    @ViewBuilder
    func sidebarSelectedRowBackground(
        _ isSelected: Bool,
        cornerRadius: CGFloat,
        fill: Color = AppPalette.selectedRowFill
    ) -> some View {
        if isSelected {
            background {
                SidebarSelectedRowSurface(cornerRadius: cornerRadius, fill: fill)
            }
        } else {
            self
        }
    }

    /// Fills a row and makes its whole padded rectangle clickable. Must be
    /// applied inside the button's label: padding or `contentShape` appended
    /// after `.buttonStyle(.plain)` grows the layout box on macOS without
    /// growing the hit-test region (see the note in `FolderRow`).
    func sidebarRowHitArea() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}

private struct SidebarSelectedRowSurface: View {
    let cornerRadius: CGFloat
    let fill: Color

    var body: some View {
        if #available(macOS 26.0, *) {
            ConcentricRectangle(
                corners: .concentric(minimum: .fixed(cornerRadius))
            )
            .fill(fill)
        } else {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(fill)
        }
    }
}

// MARK: - Pieces

/// Full-width segmented control at the top of the sidebar. Switches
/// `selectedTab` between conversation history ("Chat") and the folder
/// workspace ("Work"), which drives what the `List` below shows.
private struct SidebarTabHeader: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Binding var selectedTab: SidebarTab

    var body: some View {
        HStack(spacing: 0) {
            tab(title: L10n.string("sidebar.chat"), tab: .chat)
            tab(title: L10n.string("sidebar.work"), tab: .work)
        }
        .padding(3)
        .background {
            ZStack(alignment: .topLeading) {
                Capsule()
                    .fill(AppPalette.segmentedTrack)

                SegmentedTabIndicator(
                    selectedTab: selectedTab,
                    accessibilityReduceMotion: accessibilityReduceMotion
                )
                .equatable()
            }
        }
        .clipShape(Capsule())
    }

    private func tab(title: String, tab: SidebarTab) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Color.primary.opacity(isSelected ? 0.9 : 0.6))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// The moving half of the segmented control. Kept in its own Equatable view:
/// a tab switch also swaps the sidebar list and the detail pane, and every
/// session-store publication rebuilds both. Without `.equatable()` those
/// unrelated passes re-evaluate the capsule while its offset is animating,
/// which shows up as dropped frames. As an equatable child it is touched only
/// when `selectedTab` (or the motion setting) actually changes.
private struct SegmentedTabIndicator: View, Equatable {
    let selectedTab: SidebarTab
    let accessibilityReduceMotion: Bool

    var body: some View {
        GeometryReader { geometry in
            let indicatorWidth = (geometry.size.width - 6) / 2

            Capsule()
                .fill(AppPalette.raisedSurface)
                .shadow(color: AppPalette.subtleShadow, radius: 2, y: 1)
                .frame(width: indicatorWidth, height: geometry.size.height - 6)
                .offset(
                    x: 3 + CGFloat(selectedTab.rawValue) * indicatorWidth,
                    y: 3
                )
                .animation(
                    accessibilityReduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.82),
                    value: selectedTab
                )
        }
    }
}

private struct NavRow: View, Equatable {
    let icon: String
    let title: String
    let isSelected: Bool
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.icon == rhs.icon && lhs.title == rhs.title && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .regular))
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 14))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.primary.opacity(0.78))
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .sidebarRowHitArea()
        }
        .buttonStyle(.plain)
        .sidebarSelectedRowBackground(isSelected, cornerRadius: 10)
        .padding(.horizontal, 4)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }
}

private struct SectionLabel: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Color.primary.opacity(0.42))
            .compositingGroup()
    }
}

private struct ChatSessionRow: View, Equatable {
    let session: AgentHostSessionSummary
    let showsActivity: Bool
    let showsUnread: Bool
    let showsInterrupted: Bool
    let showsOpening: Bool
    let isSelected: Bool
    let action: () -> Void
    let onDelete: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session == rhs.session
            && lhs.showsActivity == rhs.showsActivity
            && lhs.showsUnread == rhs.showsUnread
            && lhs.showsInterrupted == rhs.showsInterrupted
            && lhs.showsOpening == rhs.showsOpening
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: "bubble.left")
                    .font(.system(size: 14))
                    .frame(width: 18)
                Text(session.title)
                    .font(.system(size: 14))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if showsActivity || showsOpening {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text(L10n.string(
                            showsOpening ? "chat.session_loading" : "chat.tool.running"
                        )))
                } else if showsInterrupted {
                    SessionInterruptedIndicator()
                } else if showsUnread {
                    SessionUnreadDot()
                }
            }
            .foregroundStyle(Color.primary.opacity(0.78))
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .sidebarRowHitArea()
        }
        .buttonStyle(.plain)
        .sidebarSelectedRowBackground(isSelected, cornerRadius: 10)
        .sessionContextMenu(sessionID: session.id, onDelete: onDelete)
        .padding(.horizontal, 4)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .accessibilityIdentifier("chat-session-\(session.id)")
    }
}

private struct FolderRow: View, Equatable {
    let project: PiProject
    let isSelected: Bool
    let isExpanded: Bool
    let onToggle: () -> Void
    let onNewSession: () -> Void
    let onDelete: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.project == rhs.project && lhs.isSelected == rhs.isSelected && lhs.isExpanded == rhs.isExpanded
    }
    @State private var isHovering = false

    var body: some View {
        // NOTE: the padding that makes up the row's visible "pill" highlight
        // must live *inside* each button's own label, before `.buttonStyle`
        // is applied, with `.contentShape(Rectangle())` also inside the label
        // (right after the frame). Appending padding/contentShape *after*
        // `.buttonStyle` only grows the button's layout box — on macOS this
        // does not reliably grow the actual click/hit-test region, so the
        // toggle button would visually occupy the full pill but only its
        // rendered content (icon/text) would respond to clicks. Keeping
        // padding+contentShape together, inside the label, guarantees the
        // whole padded rectangle is genuinely clickable, matching the pill
        // that `.background` paints around it.
        HStack(spacing: 4) {
            Button {
                onToggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "folder.fill" : "folder")
                        .font(.system(size: 14))
                        .frame(width: 18)
                    Text(project.name)
                        .font(.system(size: 14))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 4)
                .padding(.trailing, 30)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded
                ? L10n.format("sidebar.collapse_project", project.name)
                : L10n.format("sidebar.expand_project", project.name))
            .accessibilityLabel(isExpanded
                ? L10n.format("sidebar.collapse_project", project.name)
                : L10n.format("sidebar.expand_project", project.name))
            .accessibilityIdentifier("project-disclosure-\(project.id.uuidString)")
        }
        .overlay(alignment: .trailing) {
            if showsHoverAction {
                Button(action: onNewSession) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(Color.primary.opacity(0.62))
                        .frame(width: 22, height: 22)
                        .padding(.vertical, 7)
                        .padding(.trailing, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.format("sidebar.new_project_session", project.name))
                .accessibilityLabel(L10n.format("sidebar.new_project_session", project.name))
                .accessibilityIdentifier("new-session-\(project.id.uuidString)")
            }
        }
        .foregroundStyle(Color.primary.opacity(0.78))
        .sidebarSelectedRowBackground(
            isSelected || isHovering,
            cornerRadius: 10,
            fill: isSelected ? AppPalette.selectedRowFill : AppPalette.hoverRowFill
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .contextMenu {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label(L10n.string("sidebar.remove_project"), systemImage: "trash")
            }
        }
        .padding(.leading, 0)
        .padding(.trailing, 4)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }

    private var showsHoverAction: Bool {
        SidebarHoverActionVisibility(isHovering: isHovering).showsAction
    }
}

private struct WorkSessionRow: View, Equatable {
    let session: AgentHostSessionSummary
    let showsActivity: Bool
    let showsUnread: Bool
    let showsInterrupted: Bool
    let showsOpening: Bool
    let isSelected: Bool
    let action: () -> Void
    let onDelete: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session == rhs.session
            && lhs.showsActivity == rhs.showsActivity
            && lhs.showsUnread == rhs.showsUnread
            && lhs.showsInterrupted == rhs.showsInterrupted
            && lhs.showsOpening == rhs.showsOpening
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(session.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if showsActivity || showsOpening {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Color.primary.opacity(0.55))
                        .accessibilityLabel(Text(L10n.string(
                            showsOpening ? "chat.session_loading" : "chat.tool.running"
                        )))
                } else if showsInterrupted {
                    SessionInterruptedIndicator()
                } else if showsUnread {
                    SessionUnreadDot()
                }
            }
            .foregroundStyle(Color.primary.opacity(0.72))
            .padding(.leading, 20)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .sidebarRowHitArea()
        }
        .buttonStyle(.plain)
        .sidebarSelectedRowBackground(isSelected, cornerRadius: 9)
        // The menu preview must share the styled button's bounds, excluding
        // the outer indentation, so its outline matches the selected fill.
        .sessionContextMenu(
            sessionID: session.id,
            cornerRadius: 9,
            onDelete: onDelete
        )
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .accessibilityIdentifier("work-session-\(session.id)")
    }
}

private struct SessionUnreadDot: View {
    var body: some View {
        Circle()
            .fill(Color.accentColor)
            .frame(width: 7, height: 7)
            .padding(.leading, 2)
            .help(L10n.string("sidebar.session_finished_unread"))
            .accessibilityLabel(Text(L10n.string("sidebar.session_finished_unread")))
            .accessibilityIdentifier("session-unread-dot")
    }
}

private struct SessionInterruptedIndicator: View {
    var body: some View {
        Image(systemName: "minus.circle.fill")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.32))
            .frame(width: 14, height: 14)
            .help(L10n.string("sidebar.session_interrupted"))
            .accessibilityLabel(Text(L10n.string("sidebar.session_interrupted")))
            .accessibilityIdentifier("session-interrupted-indicator")
    }
}

private extension View {
    func sessionContextMenu(
        sessionID: String,
        cornerRadius: CGFloat = 10,
        onDelete: @escaping () -> Void
    ) -> some View {
        modifier(SessionContextMenuModifier(
            sessionID: sessionID,
            cornerRadius: cornerRadius,
            onDelete: onDelete
        ))
    }
}

private struct SessionContextMenuModifier: ViewModifier {
    let sessionID: String
    let cornerRadius: CGFloat
    let onDelete: () -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(.interaction, Rectangle())
            .contextMenu {
                Button(action: copySessionID) {
                    Label {
                        Text(L10n.string("sidebar.copy_session_id"))
                    } icon: {
                        Image(systemName: "doc.on.doc")
                    }
                }

                Divider()

                Button(role: .destructive, action: onDelete) {
                    Label {
                        Text(L10n.string("sidebar.delete_session"))
                    } icon: {
                        Image(systemName: "trash")
                    }
                }
            }
            .modifier(SessionContextMenuFocusModifier())
    }

    private func copySessionID() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(sessionID, forType: .string)
    }
}

private struct SessionContextMenuFocusModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.focusEffectDisabled()
        } else {
            content.focusable(false)
        }
    }
}

private struct WorkSessionListToggleRow: View, Equatable {
    let projectID: UUID
    let isExpanded: Bool
    let hiddenCount: Int
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.projectID == rhs.projectID && lhs.isExpanded == rhs.isExpanded && lhs.hiddenCount == rhs.hiddenCount
    }

    var body: some View {
        Button(action: action) {
            HStack {
                Text(isExpanded
                    ? L10n.string("sidebar.show_fewer_sessions")
                    : L10n.format("sidebar.show_more_sessions", hiddenCount))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.secondary)
                Spacer(minLength: 0)
            }
            .padding(.leading, 20)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .sidebarRowHitArea()
        }
        .buttonStyle(.plain)
        .sidebarSelectedRowBackground(false, cornerRadius: 9)
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .accessibilityIdentifier("work-session-list-toggle-\(projectID.uuidString)")
    }
}

private struct WorkSessionEmptyState: View {
    var body: some View {
        HStack(spacing: 0) {
            Text(L10n.string("sidebar.no_session"))
                .font(.system(size: 13))
                .foregroundStyle(Color.primary.opacity(0.34))
            Spacer(minLength: 0)
        }
        .padding(.leading, 32)
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .accessibilityIdentifier("work-session-empty")
    }
}

private struct LinkedFoldersHeader: View {
    let onAddFolder: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            Text(L10n.string("sidebar.project_folders"))
                .font(.system(size: 13))
                .foregroundStyle(Color.primary.opacity(0.42))

            Spacer(minLength: 0)

            Button(action: onAddFolder) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.primary.opacity(0.58))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: 7))
            .opacity(showsHoverAction ? 1 : 0)
            .allowsHitTesting(showsHoverAction)
            .help(L10n.string("sidebar.add_mac_folder"))
            .accessibilityLabel(L10n.string("sidebar.add_mac_folder"))
            .accessibilityIdentifier("add-linked-folder")
            .accessibilityHidden(!showsHoverAction)
            .animation(.easeOut(duration: 0.12), value: showsHoverAction)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .compositingGroup()
    }

    private var showsHoverAction: Bool {
        SidebarHoverActionVisibility(isHovering: isHovering).showsAction
    }
}

/// Bottom-of-sidebar account row. Shows the signed-in user (or the local
/// session) and opens the account popover (settings / help / sign out).
private struct UserFooterView: View {
    @ObservedObject private var authSession = AuthSession.shared
    @State private var isPopoverPresented = false
    var updateController: AppUpdateController?

    private var displayName: String {
        if authSession.isLocalMode { return L10n.string("account.local_mode") }
        return authSession.user?.displayName ?? "pi-work"
    }

    private var accountSubtitle: String {
        if authSession.isLocalMode { return L10n.string("account.local_mode_detail") }
        if authSession.isOffline { return L10n.string("account.offline") }
        return authSession.provider.accountSubtitle
    }

    private var initial: String {
        authSession.user?.avatarInitial ?? "p"
    }

    var body: some View {
        AppUpdateAccountRow(controller: updateController) { accountButton }
    }

    private var accountButton: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            HStack(spacing: 10) {
                AccountAvatarImage(
                    url: authSession.user?.avatarURL,
                    fallbackInitial: initial,
                    fallbackFontSize: 15
                )
                .frame(width: 30, height: 30)
                Text(displayName)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.primary.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: 10))
        .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
            UserAccountPopover(
                isPresented: $isPopoverPresented,
                accountName: displayName,
                accountSubtitle: accountSubtitle,
                accountInitial: initial,
                accountAvatarURL: authSession.user?.avatarURL,
                isLocalMode: authSession.isLocalMode,
                onSettings: {
                    openLegacySettings()
                },
                onHelp: { isPopoverPresented = false },
                onSignIn: {
                    isPopoverPresented = false
                    authSession.requestSignIn()
                },
                onLogout: {
                    isPopoverPresented = false
                    authSession.signOut()
                }
            )
        }
    }

    private func openLegacySettings() {
        let opened = NSApp.sendAction(
            Selector(("showSettingsWindow:")),
            to: nil,
            from: nil
        )
        if !opened {
            NSApp.sendAction(
                Selector(("showPreferencesWindow:")),
                to: nil,
                from: nil
            )
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}
