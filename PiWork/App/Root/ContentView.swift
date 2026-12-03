import AppKit
import SwiftUI

private struct DraftPreparation: Identifiable, Equatable {
    let id = UUID()
    let sessionID: String
    let profile: AgentHostSessionProfile
    let cwd: String
    let projectID: UUID?
    let previousChatSessionID: String?
    let previousWorkSessionID: String?
}

struct ContentView: View {
    @ObservedObject private var sessionStore: SessionStore
    @ObservedObject private var installedExtensionsStore: InstalledExtensionsStore
    @ObservedObject private var scheduleStore: ScheduleStore
    private let scheduleRunner: ScheduleRunner
    private let computerUseStore: ComputerUseStore?
    private let updateController: AppUpdateController?
    @StateObject private var projectStore = ProjectStore()
    @StateObject private var composerDrafts = SessionComposerDraftStore()
    @State private var workSession = WorkSessionSelection()
    @State private var selectedTab: SidebarTab = .work
    @State private var selectedCustomDestination: SidebarCustomDestination?
    @StateObject private var skillsCatalogStore = SkillsCatalogStore()
    @StateObject private var extensionsCatalogStore = ExtensionsCatalogStore()
    @State private var didBootstrapChat = false
    @State private var bootstrappedWorkProjectPaths: Set<String> = []
    @State private var sessionOpeningState = SessionOpeningState()
    @State private var sessionOpenTask: Task<Void, Never>?
    @State private var draftPreparation: DraftPreparation?
    @State private var sessionDraftTask: Task<Void, Never>?
    @State private var agentError: AgentErrorPresentation?
    @State private var exportingSessionIDs: Set<String> = []
    @State private var unreadState = SessionUnreadState()
    @State private var showsProjectChanges = false

    init(
        sessionStore: SessionStore,
        computerUseStore: ComputerUseStore? = nil,
        installedExtensionsStore: InstalledExtensionsStore,
        scheduleStore: ScheduleStore,
        scheduleRunner: ScheduleRunner,
        updateController: AppUpdateController? = nil
    ) {
        _sessionStore = ObservedObject(wrappedValue: sessionStore)
        _installedExtensionsStore = ObservedObject(wrappedValue: installedExtensionsStore)
        _scheduleStore = ObservedObject(wrappedValue: scheduleStore)
        self.scheduleRunner = scheduleRunner
        self.computerUseStore = computerUseStore
        self.updateController = updateController
    }

    var body: some View {
        splitView
            .frame(minWidth: 900, minHeight: 600)
            .overlayPreferenceValue(ProjectReviewControlInsetKey.self) { trailingInset in
                if let project = changesProject {
                    ProjectSessionMenuOverlay(project: project, reviewTrailingInset: trailingInset,
                        isReviewPresented: $showsProjectChanges,
                        canExport: canExportSelectedSession,
                        onExport: exportSelectedWorkSession)
                        .id(project.path)
                }
            }
            .onReceive(sessionStore.workspaceUpdates) { changedIDs in
                for id in changedIDs where sessionStore.records[id]?.runState == .running {
                    composerDrafts.acceptSubmission(sessionID: id)
                }
                var next = unreadState
                next.update(
                    activeSessionIDs: runningSessionIDs,
                    visibleSessionID: visibleSessionID
                )
                if next != unreadState { unreadState = next }
            }
            .onChange(of: visibleSessionID) { sessionID in
                if let sessionID { unreadState.markViewed(sessionID) }
            }
            .onChange(of: workSession.selectedProject?.path) { path in
                guard let path else { return }
                // Switching projects is the moment the sidebar has to become truth
                // again: re-read the host catalog so rows that were deleted (here, in
                // another window, or moved to the Trash) stop being listed.
                Task { await sessionStore.reconcileSessions(cwd: path, profile: .work) }
            }
            .onAppear {
                unreadState.update(
                    activeSessionIDs: runningSessionIDs,
                    visibleSessionID: visibleSessionID
                )
            }
            .task {
                await bootstrapChatIfNeeded()
                await bootstrapWorkProjects()
            }
    }

    private var splitView: some View {
        NavigationSplitView {
            SidebarView(
                projectStore: projectStore,
                selectedProject: $workSession.selectedProject,
                selectedTab: selectedTabBinding,
                onAddFolder: pickFolder,
                onNewSession: startNewSession,
                onNewProjectSession: startNewSession(for:),
                chatSessions: sessionStore.chatSessions,
                selectedChatSessionId: sessionStore.selectedChatSessionId,
                pendingChatSessionId: pendingChatSessionID,
                onSelectChatSession: openChatSession,
                onDeleteChatSession: deleteChatSession,
                workSessionsByProjectPath: sessionStore.workSessionsByProjectPath,
                activeSessionIDs: activeSessionIDs,
                unreadSessionIDs: unreadState.unreadSessionIDs,
                interruptedSessionIDs: interruptedSessionIDs,
                selectedWorkSidebarItem: workSession.sidebarItem,
                pendingWorkSidebarItem: pendingWorkSidebarItem,
                onSelectWorkSession: openWorkSession,
                onDeleteWorkSession: deleteWorkSession,
                onDeleteWorkProject: deleteWorkProject,
                onSelectCustomDestination: {
                    if $0 != nil { cancelSessionOpening() }
                    selectedCustomDestination = $0
                },
                updateController: updateController
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 420)
        } detail: {
            ProjectChangesWorkspace(project: changesProject, isPresented: $showsProjectChanges) {
                primaryContent
            }
            .background {
                AppBackgroundGradient()
            }
        }
    }

    // Workspace chrome, not a session destination: the review panel follows the
    // selected project and does not replace or recreate the conversation.
    private var changesProject: PiProject? {
        selectedTab == .work && selectedCustomDestination == nil ? workSession.selectedProject : nil
    }

    @ViewBuilder private var primaryContent: some View {
        if selectedTab == .work, selectedCustomDestination == .schedule {
            ScheduleView(store: scheduleStore, runner: scheduleRunner, projects: projectStore.projects)
        } else if selectedTab == .work, selectedCustomDestination == .skills {
            SkillsCatalogView(store: skillsCatalogStore)
        } else if selectedTab == .work, selectedCustomDestination == .connectedApps {
            ExtensionsCatalogView(store: extensionsCatalogStore, installedStore: installedExtensionsStore)
        } else {
            ChatView(
                mode: selectedTab,
                projects: projectStore.projects,
                selectedProject: $workSession.selectedProject,
                sessionStore: sessionStore,
                composerDrafts: composerDrafts,
                computerUseStore: computerUseStore,
                hostError: agentError,
                isLoadingSession: isOpeningSelectedSession,
                onSelectProject: startNewSession(for:),
                onAddFolder: pickFolder
            )
        }
    }

    private var runningSessionIDs: Set<String> {
        Set(
            sessionStore.records.values.compactMap { record in
                record.runState.showsSidebarActivity ? record.id : nil
            }
        )
    }

    private var interruptedSessionIDs: Set<String> {
        Set(
            sessionStore.records.values.compactMap { record in
                record.lastRunWasInterrupted && !record.runState.showsSidebarActivity
                    ? record.id
                    : nil
            }
        )
    }

    private var activeSessionIDs: Set<String> {
        runningSessionIDs.union(exportingSessionIDs)
    }

    /// The conversation actually rendered in the detail column. Switching tabs
    /// or opening a catalog makes the previous session count as background.
    private var visibleSessionID: String? {
        guard selectedCustomDestination == nil else { return nil }
        switch selectedTab {
        case .chat:
            return sessionStore.selectedChatSessionId
        case .work:
            guard let project = workSession.selectedProject else { return nil }
            return sessionStore.selectedWorkSessionIdByProjectPath[project.path]
        }
    }

    private var selectedTabBinding: Binding<SidebarTab> {
        Binding(
            get: { selectedTab },
            set: { tab in
                guard tab != selectedTab else { return }
                cancelSessionOpening()
                selectedTab = tab
            }
        )
    }

    private func startNewSession() {
        cancelSessionOpening()
        selectedCustomDestination = nil
        switch selectedTab {
        case .chat:
            guard let preparation = prepareChatDraft() else { return }
            draftPreparation = preparation
            sessionDraftTask = Task { await createChatSession(preparation) }
        case .work:
            workSession.startNewSession()
        }
    }

    private func startNewSession(for project: PiProject) {
        cancelSessionOpening()
        selectedTab = .work
        selectedCustomDestination = nil
        workSession.startNewSession(for: project)
        guard let preparation = prepareWorkDraft(for: project) else { return }
        draftPreparation = preparation
        sessionDraftTask = Task { await createWorkSession(preparation) }
    }

    private var isOpeningSelectedSession: Bool {
        if isPreparingDraftForSelectedTab { return true }
        guard let target = sessionOpeningState.target else { return false }
        switch (selectedTab, target.profile) {
        case (.chat, .chat):
            return true
        case (.work, .work):
            return true
        default:
            return false
        }
    }

    private var isPreparingDraftForSelectedTab: Bool {
        guard let draftPreparation else { return false }
        switch (selectedTab, draftPreparation.profile) {
        case (.chat, .chat), (.work, .work):
            return true
        default:
            return false
        }
    }

    private var pendingChatSessionID: String? {
        if let pending = sessionOpeningState.pendingChatSessionID { return pending }
        guard draftPreparation?.profile == .chat else { return nil }
        return draftPreparation?.sessionID
    }

    private var pendingWorkSidebarItem: WorkSidebarItem? {
        if let pending = sessionOpeningState.pendingWorkSidebarItem { return pending }
        guard let preparation = draftPreparation,
              preparation.profile == .work,
              let projectID = preparation.projectID else { return nil }
        return .session(projectID: projectID, sessionID: preparation.sessionID)
    }

    private func openChatSession(_ session: AgentHostSessionSummary) {
        cancelSessionOpening()
        selectedCustomDestination = nil
        unreadState.markViewed(session.id)
        guard !selectCachedSessionIfAvailable(session, profile: .chat) else { return }
        beginOpeningSession(session, profile: .chat)
    }

    private func bootstrapChatIfNeeded() async {
        guard !didBootstrapChat else { return }
        didBootstrapChat = true
        do {
            let directory = try prepareChatWorkingDirectory()
            try await sessionStore.bootstrap(
                cwd: directory.path,
                sessionDirectory: nil,
                profile: .chat
            )
            if sessionStore.selectedChatSessionId == nil {
                if let session = sessionStore.chatSessions.first {
                    try await sessionStore.openSession(
                        session,
                        profile: .chat,
                        sessionDirectory: nil
                    )
                } else {
                    _ = try await sessionStore.createDraft(
                        cwd: directory.path,
                        sessionDirectory: nil,
                        profile: .chat
                    )
                }
            }
            agentError = nil
        } catch {
            agentError = AgentErrorPresentation(error)
        }
    }

    private func prepareChatDraft() -> DraftPreparation? {
        do {
            let directory = try prepareChatWorkingDirectory()
            let previousChatSessionID = sessionStore.selectedChatSessionId
            let previousWorkSessionID = workSession.selectedProject.flatMap {
                sessionStore.selectedWorkSessionIdByProjectPath[$0.path]
            }
            let sessionID = UUID().uuidString
            let model = visibleSessionID.flatMap { sessionStore.records[$0]?.model }
                ?? sessionStore.availableModels.first
            _ = sessionStore.beginProvisionalDraft(
                sessionId: sessionID,
                cwd: directory.path,
                sessionDirectory: nil,
                profile: .chat,
                model: model
            )
            return DraftPreparation(
                sessionID: sessionID,
                profile: .chat,
                cwd: directory.path,
                projectID: nil,
                previousChatSessionID: previousChatSessionID,
                previousWorkSessionID: previousWorkSessionID
            )
        } catch {
            agentError = AgentErrorPresentation(error)
            return nil
        }
    }

    private func prepareWorkDraft(for project: PiProject) -> DraftPreparation? {
        let previousChatSessionID = sessionStore.selectedChatSessionId
        let previousWorkSessionID = sessionStore.selectedWorkSessionIdByProjectPath[project.path]
        let sessionID = UUID().uuidString
        let model = previousWorkSessionID.flatMap { sessionStore.records[$0]?.model }
            ?? sessionStore.availableModels.first
        _ = sessionStore.beginProvisionalDraft(
            sessionId: sessionID,
            cwd: project.path,
            sessionDirectory: nil,
            profile: .work,
            model: model
        )
        return DraftPreparation(
            sessionID: sessionID,
            profile: .work,
            cwd: project.path,
            projectID: project.id,
            previousChatSessionID: previousChatSessionID,
            previousWorkSessionID: previousWorkSessionID
        )
    }

    private func createChatSession(_ preparation: DraftPreparation) async {
        let performanceTraceID = sessionStore.beginSessionDraftPerformanceTrace(profile: .chat)
        do {
            _ = try await sessionStore.createDraft(
                cwd: preparation.cwd,
                sessionDirectory: nil,
                profile: .chat,
                sessionId: preparation.sessionID,
                performanceTraceID: performanceTraceID
            )
            completeDraftPreparation(preparation)
            agentError = nil
        } catch is CancellationError {
            failDraftPreparation(preparation)
        } catch {
            failDraftPreparation(preparation)
            agentError = AgentErrorPresentation(error)
        }
    }

    private func bootstrapWorkProjects() async {
        for project in projectStore.projects {
            await bootstrapWorkProjectIfNeeded(project)
        }
    }

    private func bootstrapWorkProjectIfNeeded(
        _ project: PiProject,
        reportErrors: Bool = true
    ) async {
        guard !bootstrappedWorkProjectPaths.contains(project.path) else { return }
        bootstrappedWorkProjectPaths.insert(project.path)
        do {
            try await sessionStore.bootstrap(
                cwd: project.path,
                sessionDirectory: nil,
                profile: .work
            )
            agentError = nil
        } catch {
            bootstrappedWorkProjectPaths.remove(project.path)
            if reportErrors {
                agentError = AgentErrorPresentation(error)
            }
        }
    }

    private func createWorkSession(_ preparation: DraftPreparation) async {
        let performanceTraceID = sessionStore.beginSessionDraftPerformanceTrace(profile: .work)
        do {
            // The draft does not need the project's session list. Put its RPC
            // first, then refresh the sidebar without blocking the new session.
            _ = try await sessionStore.createDraft(
                cwd: preparation.cwd,
                sessionDirectory: nil,
                profile: .work,
                sessionId: preparation.sessionID,
                performanceTraceID: performanceTraceID
            )
            completeDraftPreparation(preparation)
            if let project = projectStore.projects.first(where: { $0.id == preparation.projectID }) {
                workSession.selectSession(preparation.sessionID, in: project)
                Task { await bootstrapWorkProjectIfNeeded(project, reportErrors: false) }
            }
            agentError = nil
        } catch is CancellationError {
            failDraftPreparation(preparation)
        } catch {
            failDraftPreparation(preparation)
            agentError = AgentErrorPresentation(error)
        }
    }

    private func completeDraftPreparation(_ preparation: DraftPreparation) {
        guard draftPreparation?.id == preparation.id else { return }
        draftPreparation = nil
        sessionDraftTask = nil
    }

    private func failDraftPreparation(_ preparation: DraftPreparation) {
        guard draftPreparation?.id == preparation.id else { return }
        sessionStore.discardProvisionalDraft(
            sessionId: preparation.sessionID,
            cwd: preparation.cwd,
            profile: preparation.profile,
            previousChatSessionID: preparation.previousChatSessionID,
            previousWorkSessionID: preparation.previousWorkSessionID
        )
        restoreWorkSelection(after: preparation)
        draftPreparation = nil
        sessionDraftTask = nil
    }

    private func cancelDraftPreparation() {
        guard let preparation = draftPreparation else { return }
        sessionDraftTask?.cancel()
        sessionDraftTask = nil
        sessionStore.discardProvisionalDraft(
            sessionId: preparation.sessionID,
            cwd: preparation.cwd,
            profile: preparation.profile,
            previousChatSessionID: preparation.previousChatSessionID,
            previousWorkSessionID: preparation.previousWorkSessionID
        )
        restoreWorkSelection(after: preparation)
        draftPreparation = nil
    }

    private func restoreWorkSelection(after preparation: DraftPreparation) {
        guard preparation.profile == .work,
              let project = projectStore.projects.first(where: { $0.id == preparation.projectID }) else {
            return
        }
        if let previousWorkSessionID = preparation.previousWorkSessionID,
           sessionStore.records[previousWorkSessionID] != nil {
            workSession.selectSession(previousWorkSessionID, in: project)
        } else {
            workSession.selectProject(project)
        }
    }

    private func openWorkSession(
        _ project: PiProject,
        _ session: AgentHostSessionSummary
    ) {
        cancelSessionOpening()
        selectedTab = .work
        selectedCustomDestination = nil
        unreadState.markViewed(session.id)
        guard !selectCachedSessionIfAvailable(
            session,
            profile: .work,
            project: project
        ) else { return }
        beginOpeningSession(session, profile: .work, project: project)
    }

    private func selectCachedSessionIfAvailable(
        _ session: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        project: PiProject? = nil
    ) -> Bool {
        guard sessionStore.records[session.id] != nil else { return false }
        // Clicking the already displayed session is a no-op; do not flash the
        // transition mask. A work session can be remembered as its project's
        // selection while another project is displayed, so both the project and
        // the session have to match. Otherwise the click was swallowed and the
        // old transcript stayed on screen.
        if CachedSessionSelection.isDisplayed(
            profile: profile,
            clickedSessionID: session.id,
            clickedSessionCWD: session.cwd,
            clickedProjectPath: project?.path,
            selectedChatSessionID: sessionStore.selectedChatSessionId,
            selectedWorkSessionID: sessionStore.selectedWorkSessionIdByProjectPath[session.cwd],
            selectedProjectPath: workSession.selectedProject?.path
        ) {
            return true
        }
        sessionOpenTask?.cancel()
        let performanceTraceID = sessionStore.beginSessionOpenPerformanceTrace(
            sessionID: session.id,
            profile: profile
        )
        let request = sessionOpeningState.begin(
            SessionOpeningTarget(
                sessionID: session.id,
                profile: profile,
                cwd: session.cwd,
                projectID: project?.id
            )
        )
        // Let SwiftUI commit the loading mask and unmount the outgoing
        // transcript before changing the selected id. The two phases keep a
        // large outgoing transcript from being torn down in the same frame as
        // the new one is prepared.
        sessionOpenTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard sessionOpeningState.isCurrent(request) else {
                sessionStore.cancelSessionOpenPerformanceTrace(performanceTraceID)
                return
            }
            do {
                try sessionStore.selectOpenSession(
                    sessionId: session.id,
                    profile: profile,
                    cwd: session.cwd
                )
                if let project {
                    workSession.selectSession(session.id, in: project)
                }
                sessionStore.markSessionOpenPerformanceTrace(
                    performanceTraceID,
                    stage: .cacheHit
                )
                sessionStore.markSessionOpenPerformanceTrace(
                    performanceTraceID,
                    stage: .selectionCommitted
                )
                sessionOpeningState.complete(request)
                agentError = nil
            } catch {
                sessionStore.failSessionOpenPerformanceTrace(performanceTraceID)
                sessionOpeningState.complete(request)
                if !dropRowIfSessionMissing(error, session: session, profile: profile) {
                    agentError = AgentErrorPresentation(error)
                }
            }
        }
        return true
    }

    private func beginOpeningSession(
        _ session: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        project: PiProject? = nil
    ) {
        sessionOpenTask?.cancel()
        let performanceTraceID = sessionStore.beginSessionOpenPerformanceTrace(
            sessionID: session.id,
            profile: profile
        )
        let request = sessionOpeningState.begin(
            SessionOpeningTarget(
                sessionID: session.id,
                profile: profile,
                cwd: session.cwd,
                projectID: project?.id
            )
        )
        sessionOpenTask = Task { @MainActor in
            await Task.yield()
            do {
                try await sessionStore.openSessionWithPreview(
                    session,
                    profile: profile,
                    sessionDirectory: nil,
                    selectSession: false,
                    performanceTraceID: performanceTraceID
                )
                try Task.checkCancellation()
                guard sessionOpeningState.isCurrent(request) else {
                    sessionStore.cancelSessionOpenPerformanceTrace(performanceTraceID)
                    return
                }
                try commitSessionSelection(for: request.target)
                sessionStore.markSessionOpenPerformanceTrace(
                    performanceTraceID,
                    stage: .selectionCommitted
                )
                sessionOpeningState.complete(request)
                agentError = nil
            } catch is CancellationError {
                sessionStore.cancelSessionOpenPerformanceTrace(performanceTraceID)
                return
            } catch {
                sessionStore.failSessionOpenPerformanceTrace(performanceTraceID)
                guard sessionOpeningState.complete(request) else { return }
                if !dropRowIfSessionMissing(error, session: session, profile: profile) {
                    agentError = AgentErrorPresentation(error)
                }
            }
        }
    }

    private func commitSessionSelection(for target: SessionOpeningTarget) throws {
        let project = target.projectID.flatMap { projectID in
            projectStore.projects.first { $0.id == projectID && $0.path == target.cwd }
        }
        if target.profile == .work, project == nil {
            throw SessionStoreError.sessionNotOpen(target.sessionID)
        }
        try sessionStore.selectOpenSession(
            sessionId: target.sessionID,
            profile: target.profile,
            cwd: target.cwd
        )
        if let project {
            workSession.selectSession(target.sessionID, in: project)
        }
    }

    private func cancelSessionOpening() {
        sessionOpenTask?.cancel()
        sessionOpenTask = nil
        sessionOpeningState.cancel()
        cancelDraftPreparation()
    }

    /// The host reports a row it no longer knows about. Such a row has no file to
    /// reopen, so it must leave the sidebar instead of staying as a control that
    /// can only fail with `Session not found`.
    @discardableResult
    private func dropRowIfSessionMissing(
        _ error: Error,
        session: AgentHostSessionSummary,
        profile: AgentHostSessionProfile
    ) -> Bool {
        guard case AgentHostClientError.requestFailed(let code, _) = error,
              code == "session_not_found" else { return false }
        sessionStore.dropMissingSession(
            sessionId: session.id,
            cwd: session.cwd,
            profile: profile
        )
        return true
    }

    private func deleteChatSession(_ session: AgentHostSessionSummary) {
        Task {
            do {
                try await sessionStore.deleteSession(
                    session,
                    profile: .chat,
                    sessionDirectory: nil
                )
                composerDrafts.removeSession(session.id)
                unreadState.remove(session.id)
                agentError = nil
                await sessionStore.reconcileSessions(cwd: session.cwd, profile: .chat)
            } catch {
                agentError = AgentErrorPresentation(error)
            }
        }
    }

    private func deleteWorkSession(
        _ project: PiProject,
        _ session: AgentHostSessionSummary
    ) {
        guard project.path == session.cwd else { return }
        Task {
            do {
                try await sessionStore.deleteSession(
                    session,
                    profile: .work,
                    sessionDirectory: nil
                )
                composerDrafts.removeSession(session.id)
                unreadState.remove(session.id)
                agentError = nil
                // The row is already gone locally; reconciling also drops rows
                // deleted outside this window at the same moment.
                await sessionStore.reconcileSessions(cwd: project.path, profile: .work)
            } catch {
                agentError = AgentErrorPresentation(error)
            }
        }
    }

    private var selectedWorkSession: AgentHostSessionSummary? {
        guard let project = changesProject,
              let sessionID = sessionStore.selectedWorkSessionIdByProjectPath[project.path] else { return nil }
        return sessionStore.workSessionsByProjectPath[project.path]?.first { $0.id == sessionID }
    }

    private var canExportSelectedSession: Bool {
        guard let session = selectedWorkSession else { return false }
        return !isOpeningSelectedSession
            && !activeSessionIDs.contains(session.id)
            && !exportingSessionIDs.contains(session.id)
    }

    private func exportSelectedWorkSession() {
        guard canExportSelectedSession, let project = changesProject,
              let session = selectedWorkSession else { return }
        exportWorkSession(project, session)
    }

    private func exportWorkSession(
        _ project: PiProject,
        _ session: AgentHostSessionSummary
    ) {
        guard project.path == session.cwd,
              !activeSessionIDs.contains(session.id),
              !exportingSessionIDs.contains(session.id) else { return }
        exportingSessionIDs.insert(session.id)
        Task {
            defer { exportingSessionIDs.remove(session.id) }
            do {
                let reportURL = try await sessionStore.exportHTMLReport(
                    session,
                    profile: .work,
                    sessionDirectory: nil
                )
                // HTML may be associated with an editor. Resolve the default
                // HTTPS handler explicitly and open the local report in it.
                guard let webURL = URL(string: "https://localhost"),
                      let browserURL = NSWorkspace.shared.urlForApplication(toOpen: webURL) else {
                    throw SessionStoreError.cannotOpenExportedReport(reportURL.path)
                }
                _ = try await NSWorkspace.shared.open(
                    [reportURL],
                    withApplicationAt: browserURL,
                    configuration: NSWorkspace.OpenConfiguration()
                )
                agentError = nil
            } catch {
                agentError = AgentErrorPresentation(error)
            }
        }
    }

    private func deleteWorkProject(_ project: PiProject) {
        let sessionIDs = Set(
            (sessionStore.workSessionsByProjectPath[project.path] ?? []).map(\.id)
        )
        Task {
            do {
                try await sessionStore.deleteWorkSessions(
                    cwd: project.path,
                    sessionDirectory: nil
                )
                for sessionID in sessionIDs { unreadState.remove(sessionID) }
                if workSession.selectedProject?.id == project.id {
                    workSession.startNewSession()
                }
                bootstrappedWorkProjectPaths.remove(project.path)
                composerDrafts.removeProject(project.path)
                projectStore.removeProject(project)
                agentError = nil
            } catch {
                agentError = AgentErrorPresentation(error)
            }
        }
    }

    private func prepareChatWorkingDirectory() throws -> URL {
        let directory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("pi-work/Chat", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.string("sidebar.add_mac_folder")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        projectStore.addProject(path: url.path)
        guard let project = projectStore.projects.first(where: { $0.path == url.path }) else { return }
        startNewSession(for: project)
    }
}

/// Single window-spanning gradient drawn once behind the sidebar + content
/// split, so the two panels share one continuous background instead of each
/// drawing its own — matching the reference design's unified backdrop.
/// See `AppPalette.windowGradient` for the light/dark stops.
struct AppBackgroundGradient: View {
    var body: some View {
        AppPalette.windowGradient
            .ignoresSafeArea()
    }
}

#Preview {
    let service = AgentHostService(
        executableURL: URL(fileURLWithPath: "/usr/bin/false"),
        requiredCapabilities: []
    )
    let sessionStore = SessionStore(service: service)
    let scheduleStore = ScheduleStore()
    ContentView(
        sessionStore: sessionStore,
        installedExtensionsStore: InstalledExtensionsStore(service: service),
        scheduleStore: scheduleStore,
        scheduleRunner: ScheduleRunner(
            store: scheduleStore,
            executor: ScheduleAgentExecutor(sessionClient: sessionStore)
        )
    )
}
