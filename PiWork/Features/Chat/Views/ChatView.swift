import AppKit
import MarkdownUI
import SwiftUI
import UniformTypeIdentifiers

/// One conversation surface shared by Chat and Work. Chat owns an isolated
/// application-support working directory; Work only creates an agent after
/// the user has selected a linked project.
struct ChatView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @ObservedObject private var sessionStore: SessionStore
    @ObservedObject private var composerDrafts: SessionComposerDraftStore
    @Binding private var selectedProject: PiProject?

    let mode: SidebarTab
    let projects: [PiProject]
    let hostError: AgentErrorPresentation?
    let isLoadingSession: Bool
    let onSelectProject: (PiProject) -> Void
    let onAddFolder: () -> Void
    private let computerUseStore: ComputerUseStore?

    @AppStorage(RunningMessageBehavior.preferenceKey) private var runningMessageBehavior = RunningMessageBehavior.followUp.rawValue
    @State private var slashCommands: [AgentHostSlashCommand] = []
    @State private var commandsLoadedSessionID: String?
    @State private var compactionRequests: Set<String> = []

    private var composerDraftKey: SessionComposerDraftKey {
        SessionComposerDraftKey(
            mode: mode == .work ? "work" : "chat",
            projectPath: mode == .work ? selectedProject?.path : nil,
            sessionID: activeSessionId
        )
    }

    private var draft: String {
        get { composerDrafts.draft(for: composerDraftKey).text }
        nonmutating set { composerDrafts.set(newValue, at: \.text, for: composerDraftKey) }
    }

    private var selectedSlashCommand: AgentHostSlashCommand? {
        get { composerDrafts.draft(for: composerDraftKey).selectedCommand }
        nonmutating set { composerDrafts.set(newValue, at: \.selectedCommand, for: composerDraftKey) }
    }

    private var imageAttachments: [ComposerImageAttachment] {
        get { composerDrafts.draft(for: composerDraftKey).attachments }
        nonmutating set { composerDrafts.set(newValue, at: \.attachments, for: composerDraftKey) }
    }

    private var isProcessingImageAttachments: Bool {
        composerDrafts.draft(for: composerDraftKey).imageProcessingID != nil
    }
    @State private var actionFailure: AgentErrorPresentation?
    @State private var gitBranches = AgentHostGitBranchesResult.unavailable
    @State private var isFollowingTranscriptTail = true
    @State private var isTranscriptAutoFollowPaused = false
    @State private var isAdjustingTranscriptScroll = false
    // True while a freshly presented session still has to prove either its
    // saved reading anchor or the tail. Layout callbacks must not record the
    // transient top-of-document position as a user reading position.
    @State private var isSessionScrollPending = false
    @State private var pendingSessionScrollRestore: PendingSessionScrollRestore?
    @State private var transcriptScrollSnapshots = TranscriptScrollSnapshotStore()
    @State private var transcriptScrollRequest = 0
    @State private var transcriptScrollTask: Task<Void, Never>?
    @State private var transcriptScrollTaskID: UUID?
    @StateObject private var transcriptPresentation = TranscriptPresentationCache()
    @StateObject private var promptRailCache = PromptRailPresentationCache()
    @StateObject private var transcriptToolExpansion = TranscriptToolExpansionState()
    @State private var transcriptMessageLimit = TranscriptWindow.batchSize
    @State private var transcriptNavigation = TranscriptWindowNavigation()
    @State private var transcriptViewport = TranscriptViewport()
    @State private var scrollSnapshotThrottle = TranscriptScrollSnapshotThrottle()
    @State private var historyLoadID: UUID?
    @State private var historyPrefetchTask: Task<Void, Never>?
    @State private var historyPrefetchID: UUID?
    @State private var historyPrefetchCursor: String?
    @State private var historyLoadRevision = 0
    @State private var virtualizationEpoch = 0
    @State private var historyAnchorRestoreTask: Task<Void, Never>?
    @State private var historyAnchorRestoreID: UUID?
    @State private var presentedSessionID: String?
    @State private var readySessionPresentationID: String?
    @State private var presentedMessageLimit = TranscriptWindow.batchSize
    @State private var isPreparingSessionPresentation = false
    // Monotonic attempt counter. `sessionPresentationID` is only
    // "mode:session", so switching A → B → A reuses the same string. A
    // cancelled task for the first A (including its 2s backstop) must not be
    // able to mark the second A as ready.
    @State private var presentationAttempt = 0
    @State private var loadedToolOutputs: [String: String] = [:]
    @State private var loadedToolOutputOrder: [String] = []
    @State private var loadedToolOutputBytes = 0
    @State private var loadingToolOutputIDs: Set<String> = []
    @State private var currentPromptID: String?
    @State private var highlightedPromptID: String?
    @State private var promptHighlightTask: Task<Void, Never>?
    @State private var promptJumpTask: Task<Void, Never>?
    @State private var promptJumpID: UUID?
    @State private var isPromptJumping = false

    private struct PendingSessionScrollRestore: Equatable {
        let sessionID: String
        let snapshot: TranscriptScrollSnapshot
        let restorationID: UUID
    }

    init(
        mode: SidebarTab,
        projects: [PiProject],
        selectedProject: Binding<PiProject?>,
        sessionStore: SessionStore,
        composerDrafts: SessionComposerDraftStore,
        computerUseStore: ComputerUseStore? = nil,
        hostError: AgentErrorPresentation? = nil,
        isLoadingSession: Bool = false,
        onSelectProject: @escaping (PiProject) -> Void = { _ in },
        onAddFolder: @escaping () -> Void
    ) {
        self.mode = mode
        self.computerUseStore = computerUseStore
        self.projects = projects
        self._selectedProject = selectedProject
        self._sessionStore = ObservedObject(wrappedValue: sessionStore)
        self._composerDrafts = ObservedObject(wrappedValue: composerDrafts)
        self.hostError = hostError
        self.isLoadingSession = isLoadingSession
        self.onSelectProject = onSelectProject
        self.onAddFolder = onAddFolder
    }

    var body: some View {
        let transitioning = isSessionTransitioning
        // While the mask is up the transcript is not mounted. Avoid projecting
        // the outgoing record and building its prompt history in the same body
        // pass that prepares the next session.
        let messagePresentation = transitioning
            ? TranscriptWindow(messages: [], hiddenCount: 0)
            : self.messagePresentation
        let allMessages = messagePresentation.messages
        let draftKey = composerDraftKey
        VStack(spacing: 0) {
            ZStack {
                // A session swap never mounts the outgoing transcript. The
                // content is invisible while the mask is up, so rendering it
                // buys nothing and costs a full transcript layout on every
                // frame the swap stays open.
                if isSessionTransitioning {
                    SessionTranscriptLoadingMask()
                        .transition(.opacity)
                } else {
                    Group {
                        if allMessages.isEmpty {
                            emptySession
                                .transition(.asymmetric(insertion: .opacity, removal: .identity))
                        } else {
                            transcript(
                                messages: allMessages,
                                hiddenMessageCount: messagePresentation.hiddenCount,
                                hasNewerMessages: messagePresentation.hasNewerMessages,
                                sourceSpans: messagePresentation.sourceSpans
                            )
                                .id(sessionPresentationID)
                                // Removing the outgoing transcript must be
                                // instant. A symmetric fade keeps the old and
                                // the new transcript mounted for the 0.18s
                                // animation window, so both report
                                // PromptRowFramesPreferenceKey and SwiftUI
                                // logs "tried to update multiple times per
                                // frame" again. Only the incoming transcript
                                // fades in.
                                .transition(.asymmetric(insertion: .opacity, removal: .identity))
                        }
                    }
                }
            }
            .animation(
                accessibilityReduceMotion ? nil : .easeOut(duration: 0.18),
                value: isSessionTransitioning
            )

            if let notice = errorNotice {
                SessionErrorNotice(notice: notice)
                    .frame(maxWidth: 900)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }

            if activeRecord?.attachmentState.isAttaching == true {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.string("chat.session_attaching"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 900, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.bottom, 6)
                .accessibilityIdentifier("session-attachment-status")
            }

            inputQueue
                .frame(maxWidth: 900)
                .padding(.horizontal, 28)

            SessionComposer(
                sessionIdentity: sessionPresentationID,
                mode: mode,
                projects: projects,
                selectedProject: $selectedProject,
                draft: Binding(
                    get: { composerDrafts.draft(for: draftKey).text },
                    set: { composerDrafts.set($0, at: \.text, for: draftKey) }
                ),
                selectedSlashCommand: Binding(
                    get: { composerDrafts.draft(for: draftKey).selectedCommand },
                    set: { composerDrafts.set($0, at: \.selectedCommand, for: draftKey) }
                ),
                slashCommands: availableSlashCommands,
                promptHistory: transitioning
                    ? []
                    : (presentedRecord.map {
                        SessionComposerState.promptHistory(inTranscript: $0.transcript)
                    } ?? SessionComposerState.promptHistory(in: allMessages)),
                imageAttachments: imageAttachments,
                isProcessingImageAttachments: isProcessingImageAttachments,
                selectedModelSupportsImages: selectedModelSupportsImages,
                isExecuting: isExecuting,
                isSubmittingInput: activeSessionId.map { composerDrafts.isSubmitting(sessionID: $0) } ?? false,
                runningMessageBehavior: RunningMessageBehavior.resolve(runningMessageBehavior),
                canSend: canSend,
                availableModels: availableModels,
                selectedModel: selectedModel,
                selectedModelName: selectedModelName,
                contextUsage: activeRecord?.contextUsage,
                plan: activeRecord?.acpState.plan ?? [],
                extensionStatuses: activeRecord?.acpState.extensionStatuses ?? [:],
                extensionWidgets: activeRecord?.acpState.extensionWidgets ?? [:],
                cost: activeRecord?.acpState.cost,
                responseModel: activeRecord?.acpState.responseModel,
                compaction: activeRecord?.compaction,
                canCompact: canCompact,
                onCompact: compactContext,
                onCancelCompaction: sessionStore.supportsCompactionCancellation ? cancelCompaction : nil,
                selectedThinkingLevel: activeRecord?.thinkingLevel,
                availableThinkingLevels: activeRecord?.availableThinkingLevels ?? [],
                modelOptions: activeRecord?.modelOptions ?? .unsupported,
                genericConfigOptions: activeRecord?.acpState.genericConfigOptions ?? [],
                genericModeState: activeRecord?.acpState.genericModeState,
                selectedAccessMode: activeRecord?.accessMode,
                gitBranches: gitBranches.branches,
                isGitAvailable: gitBranches.available,
                selectedGitBranch: activeRecord?.gitBranch,
                canSelectGitBranch: activeRecord?.messages.isEmpty == true,
                onAddFolder: onAddFolder,
                onSelectProject: onSelectProject,
                onSelectGitBranch: selectGitBranch,
                onSelectModel: selectModel,
                onSelectThinkingLevel: selectThinkingLevel,
                onSelectModelOption: selectModelOption,
                onSelectConfigOption: selectConfigOption,
                onSelectSessionMode: selectSessionMode,
                onSelectAccessMode: selectAccessMode,
                onPasteboard: handlePasteboard,
                onPickImages: pickImageAttachments,
                onRemoveImage: removeImageAttachment,
                onSend: send,
                onStop: stopGeneration,
                computerUseStore: computerUseStore
            )
            .frame(maxWidth: 900)
            // Keep the composer visible while history loads, but prevent
            // actions from targeting the previously selected conversation.
            .disabled(isSessionTransitioning)
            .padding(.horizontal, 28)
            .padding(.bottom, 16)
        }
        .overlay(alignment: .top) {
            if !isLoadingSession, !isPreparingSessionPresentation, !allMessages.isEmpty {
                VStack(spacing: 0) {
                    AppPalette.transcriptTopFadeSurface
                        .frame(height: 32)

                    AppPalette.transcriptTopFadeSurface
                        .mask(
                            LinearGradient(
                                colors: [.black, .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(height: 32)
                }
                    .ignoresSafeArea(edges: .top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .environment(\.transcriptToolExpansion, transcriptToolExpansion)
        .onReceive(sessionStore.transcriptUpdates) { update in
            if activeSessionId.map(update.structuralSessionIDs.contains) == true
                || presentedSessionID.map(update.structuralSessionIDs.contains) == true {
                transcriptPresentation.invalidate()
            }
        }
        .onChange(of: activeRecord?.attachmentState) { state in
            guard state == .attached else { return }
            Task { await loadSlashCommands() }
        }
        .onChange(of: isLoadingSession) { isLoading in
            // A provisional draft is selectable before the host registers it.
            // Asking for its commands then fails with `session_not_found`;
            // retry once the draft or session open has actually committed.
            guard !isLoading, commandsLoadedSessionID != activeSessionId else { return }
            Task { await loadSlashCommands() }
        }
        .onDisappear {
            historyPrefetchTask?.cancel()
            historyPrefetchTask = nil; historyPrefetchID = nil; historyPrefetchCursor = nil
            transcriptPresentation.clear()
            transcriptScrollTask?.cancel()
            transcriptScrollTask = nil
            transcriptScrollTaskID = nil
            promptJumpTask?.cancel()
            promptJumpTask = nil
            promptJumpID = nil
            isPromptJumping = false
            historyAnchorRestoreTask?.cancel()
            historyAnchorRestoreTask = nil
            historyAnchorRestoreID = nil
            isAdjustingTranscriptScroll = false
            isSessionScrollPending = false
            if let presentedSessionID {
                transcriptScrollSnapshots.touch(presentedSessionID)
            }
        }
        .task(id: activeSessionId) {
            if let presentedSessionID {
                transcriptScrollSnapshots.touch(presentedSessionID)
            }
            historyPrefetchTask?.cancel()
            historyPrefetchTask = nil; historyPrefetchID = nil; historyPrefetchCursor = nil
            await loadSlashCommands()
        }
        .task(id: gitBranchLoadID) {
            await loadGitBranches()
        }
        .task(id: sessionPresentationID) {
            guard activeSessionId != nil else {
                transcriptPresentation.clear()
                transcriptToolExpansion.reset()
                transcriptScrollTask?.cancel()
                transcriptScrollTask = nil
                transcriptScrollTaskID = nil
                historyAnchorRestoreTask?.cancel()
                historyAnchorRestoreTask = nil
                historyAnchorRestoreID = nil
                isAdjustingTranscriptScroll = false
                isSessionScrollPending = false
                pendingSessionScrollRestore = nil
                presentedSessionID = nil
                readySessionPresentationID = nil
                isPreparingSessionPresentation = false
                return
            }
            let presentationID = sessionPresentationID
            presentationAttempt &+= 1
            let attempt = presentationAttempt
            let activeID = activeSessionId
            let visibleIDs: [String]
            let restoreSnapshot: TranscriptScrollSnapshot?
            if let activeID, let record = sessionStore.records[activeID] {
                visibleIDs = TranscriptSourceProjection.visibleMessages(
                    in: record,
                    streamingID: record.streamingTranscriptMessageID
                ).map(\.id)
                restoreSnapshot = transcriptScrollSnapshots.snapshot(for: activeID)
            } else {
                visibleIDs = []
                restoreSnapshot = nil
            }
            if let activeSessionId {
                sessionStore.markActiveSessionOpenPerformance(
                    sessionID: activeSessionId,
                    stage: .presentationStarted
                )
            }
            isPreparingSessionPresentation = true
            // Leaving the swap is not optional: the loading mask, the disabled
            // composer, and the hidden transcript all key off it. Every exit
            // path — cancellation, an early return, a thrown error — has to
            // close it, so the cleanup lives in one place instead of at each
            // `return`. Without this a cancelled presentation leaves the chat
            // permanently masked and unresponsive.
            defer { finishSessionPresentation(attempt) }
            // Backstop for a presentation task that never gets to resume (a
            // main thread busy with layout can starve the continuation above).
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                finishSessionPresentation(attempt)
            }
            await Task.yield()

            transcriptScrollTask?.cancel()
            transcriptScrollTask = nil
            transcriptScrollTaskID = nil
            promptJumpTask?.cancel()
            promptJumpTask = nil
            promptJumpID = nil
            isPromptJumping = false
            historyAnchorRestoreTask?.cancel()
            historyAnchorRestoreTask = nil
            historyAnchorRestoreID = nil
            isAdjustingTranscriptScroll = false
            actionFailure = nil
            gitBranches = .unavailable
            historyLoadID = nil
            historyLoadRevision &+= 1
            transcriptMessageLimit = TranscriptWindow.batchSize
            transcriptNavigation = TranscriptWindowNavigation()
            presentedMessageLimit = SessionPresentationBatch.initialCount
            presentedSessionID = activeID
            loadedToolOutputs.removeAll()
            loadedToolOutputOrder.removeAll()
            loadedToolOutputBytes = 0
            loadingToolOutputIDs.removeAll()
            transcriptToolExpansion.reset()
            transcriptViewport.frames = [:]
            transcriptViewport.partFrames = [:]
            transcriptViewport.clearVirtualizationHeights()
            virtualizationEpoch &+= 1
            MessageImageThumbnailCache.clear()
            isTranscriptAutoFollowPaused = false
            isFollowingTranscriptTail = true
            isSessionScrollPending = true
            pendingSessionScrollRestore = nil
            if let activeID, let restoreSnapshot, !restoreSnapshot.atBottom,
               visibleIDs.contains(restoreSnapshot.anchorMessageID) {
                // Recreate the bounded window around the saved anchor instead
                // of starting from the latest 48 rows. Jump keeps half a
                // window below the anchor so it is on screen immediately.
                var navigation = TranscriptWindowNavigation()
                navigation.jump(to: restoreSnapshot.anchorMessageID, in: visibleIDs)
                transcriptNavigation = navigation
                transcriptMessageLimit = navigation.count
                presentedMessageLimit = navigation.count
                isTranscriptAutoFollowPaused = true
                isFollowingTranscriptTail = false
                pendingSessionScrollRestore = PendingSessionScrollRestore(
                    sessionID: activeID,
                    snapshot: restoreSnapshot,
                    restorationID: UUID()
                )
            }
            if pendingSessionScrollRestore == nil {
                transcriptScrollRequest &+= 1
            }
            await Task.yield()

            // The whole window renders in one pass; a single frame is enough for
            // layout to settle before pinning the scroll view to the tail.
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard !Task.isCancelled, attempt == presentationAttempt else { return }
            if pendingSessionScrollRestore == nil {
                transcriptScrollRequest &+= 1
            }
            await Task.yield()
            guard attempt == presentationAttempt else { return }
            readySessionPresentationID = presentationID
            isPreparingSessionPresentation = false
            if messagePresentation.messages.isEmpty {
                // Empty sessions never mount a scroll view; no later
                // onAppear will clear this gate.
                isSessionScrollPending = false
            }
            if let activeSessionId {
                sessionStore.markActiveSessionOpenPerformance(
                    sessionID: activeSessionId,
                    stage: .presentationReady
                )
            }

            while presentedMessageLimit < transcriptMessageLimit {
                try? await Task.sleep(nanoseconds: 16_000_000)
                guard !Task.isCancelled else { return }
                presentedMessageLimit = SessionPresentationBatch.nextLimit(
                    current: presentedMessageLimit,
                    target: transcriptMessageLimit
                )
                if isFollowingTranscriptTail, !isTranscriptAutoFollowPaused {
                    transcriptScrollRequest &+= 1
                }
                await Task.yield()
            }
        }
        .overlay {
            if let activeSessionId, !isSessionTransitioning {
                SessionOpenFirstFrameReporter {
                    sessionStore.finishActiveSessionOpenPerformance(
                        sessionID: activeSessionId
                    )
                }
            }
        }
        .sheet(item: elicitationBinding) { request in
            ACPElicitationFormView(request: request) { response in
                resolve(elicitation: request, response: response)
            }
            .interactiveDismissDisabled()
        }
    }

    private func transcript(
        messages: [PiChatMessage],
        hiddenMessageCount: Int,
        hasNewerMessages: Bool,
        sourceSpans: [String: TranscriptRowSourceSpan]
    ) -> some View {
        // The rail indexes every loaded user turn. Selecting a mark moves the
        // bounded render window around that turn before scrolling.
        let prompts = promptRailCache.entries(
            record: presentedRecord,
            fallbackMessages: messages,
            structuralRevision: presentedRecord.map {
                sessionStore.transcriptStructureRevision(sessionID: $0.id)
            } ?? 0
        )
        let rows = transcriptToolExpansion.rows(for: messages)
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if hiddenMessageCount > 0 {
                            HStack(spacing: 8) {
                                if historyLoadID != nil {
                                    ProgressView().controlSize(.small)
                                    Text(L10n.string("chat.history.loading"))
                                } else {
                                    Button(L10n.string("chat.history.load_earlier")) {
                                        loadEarlierMessages(messages: messages, using: proxy)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .accessibilityIdentifier("transcript-history-loader")
                        }
                        // The window is bounded and measured, so rows far from
                        // the viewport can keep their exact height without
                        // mounting their Markdown/tools. Streaming or mutating
                        // rows, unmeasured rows, navigation and VoiceOver mount
                        // normally.
                        let mountedRowIDs = mountedRowIDs(
                            for: rows,
                            viewportHeight: viewport.size.height,
                            epoch: virtualizationEpoch
                        )
                        ForEach(rows) { row in
                            transcriptRowContainer(
                                row,
                                isGrouped: sourceSpans[row.message.id]?.isGrouped == true,
                                isMounted: mountedRowIDs?.contains(row.id) ?? true
                            )
                        }
                        if hasNewerMessages {
                            Button(L10n.string("chat.history.load_newer")) {
                                loadNewerMessages(messages: messages, using: proxy)
                            }
                            .buttonStyle(.plain)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .accessibilityIdentifier("transcript-newer-loader")
                        }

                        Color.clear
                            .frame(height: 1)
                            .id(TranscriptLayout.tailID)
                            .background(
                                GeometryReader { tail in
                                    Color.clear.preference(
                                        key: TranscriptBottomPreferenceKey.self,
                                        value: tail.frame(
                                            in: .named(TranscriptLayout.coordinateSpace)
                                        ).maxY
                                    )
                                }
                            )
                    }
                    .frame(maxWidth: TranscriptLayout.transcriptMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.leading, PromptRailLayout.transcriptInset)
                    .padding(.trailing, PromptRailLayout.transcriptTrailingInset(hasPrompts: !prompts.isEmpty))
                    .padding(.vertical, 16)
                    .coordinateSpace(name: TranscriptLayout.documentCoordinateSpace)
                    .transaction { transaction in
                        if historyLoadID != nil || isAdjustingTranscriptScroll {
                            transaction.animation = nil
                            transaction.disablesAnimations = true
                        }
                    }
                    .background {
                        TranscriptUserScrollObserver(
                            topThreshold: TranscriptLayout.historyLoadThreshold,
                            bottomThreshold: TranscriptLayout.followThreshold,
                            newerLoadThreshold: max(TranscriptLayout.followThreshold, viewport.size.height * 0.75),
                            hasEarlierMessages: hiddenMessageCount > 0,
                            hasNewerMessages: hasNewerMessages,
                            viewport: transcriptViewport,
                            historyLoadRevision: historyLoadRevision,
                            onUserScroll: pauseTranscriptAutoFollow,
                            onReachTop: {
                                loadEarlierMessages(messages: messages, using: proxy)
                            },
                            onReachBottom: {
                                loadNewerMessages(messages: messages, using: proxy)
                            },
                            onScrollPositionChange: { nearBottom in
                                updateTranscriptAutoFollowFromScrollView(
                                    isNearBottom: nearBottom && !hasNewerMessages
                                )
                                recordTranscriptScrollSnapshot(
                                    messages: messages,
                                    hasNewerMessages: hasNewerMessages,
                                    isNearBottom: nearBottom
                                )
                            },
                            onVirtualizationWindowChange: {
                                virtualizationEpoch &+= 1
                            }
                        )
                    }
                }
                .coordinateSpace(name: TranscriptLayout.coordinateSpace)
                .environment(\.transcriptViewport, transcriptViewport)
                .environment(\.transcriptFollowsTail, isFollowingTranscriptTail)
                .onChange(of: viewport.size.width) { _ in
                    // Cached row heights are only valid at the width that
                    // produced them; mount everything once and re-measure.
                    transcriptViewport.clearVirtualizationHeights()
                    virtualizationEpoch &+= 1
                }
                .overlay(alignment: .bottom) {
                    Group {
                        if !isFollowingTranscriptTail {
                            Button {
                                scrollToTranscriptTail(using: proxy)
                            } label: {
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 34, height: 34)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.primary.opacity(0.72))
                            .background(.regularMaterial, in: Circle())
                            .overlay(
                                Circle()
                                    .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
                            )
                            .shadow(color: AppPalette.subtleShadow, radius: 7, y: 2)
                            .padding(.bottom, 12)
                            .help(L10n.string("chat.scroll_to_latest"))
                            .accessibilityLabel(L10n.string("chat.scroll_to_latest"))
                            .accessibilityIdentifier("transcript-jump-to-latest")
                            .transition(.opacity)
                        }
                    }
                    .animation(
                        accessibilityReduceMotion ? nil : .easeOut(duration: 0.16),
                        value: isFollowingTranscriptTail
                    )
                }
                .overlay(alignment: .trailing) {
                    // Space is reserved in the transcript above, so navigation
                    // remains available beside wide sidebars and review panels.
                    if !prompts.isEmpty {
                        PromptRailView(
                            entries: prompts,
                            currentID: currentPromptID,
                            height: PromptRailLayout.railHeight(
                                count: prompts.count,
                                available: viewport.size.height - 40
                            )
                        ) { entry in
                            selectPrompt(entry, using: proxy)
                        }
                        .id(sessionPresentationID)
                        .padding(.trailing, PromptRailLayout.edgeInset)
                        .transition(.opacity)
                    }
                }
                .overlay(alignment: .top) {
                    if isPromptJumping {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L10n.string("chat.history.loading"))
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                        )
                        .padding(.top, 8)
                        .transition(.opacity)
                        .accessibilityIdentifier("prompt-jump-loader")
                    }
                }
                .onPreferenceChange(TranscriptBottomPreferenceKey.self) { bottomY in
                    guard !hasNewerMessages else { return }
                    let shouldFollow = isFollowingTranscriptTail && !isTranscriptAutoFollowPaused
                    let updated = TranscriptScrollPresentation.updatedAutoFollowState(
                        current: TranscriptAutoFollowState(
                            isFollowingTail: isFollowingTranscriptTail,
                            isPaused: isTranscriptAutoFollowPaused
                        ),
                        bottomY: bottomY,
                        viewportHeight: viewport.size.height,
                        threshold: TranscriptLayout.followThreshold,
                        isAdjustingScroll: isAdjustingTranscriptScroll
                    )
                    isFollowingTranscriptTail = updated.isFollowingTail
                    isTranscriptAutoFollowPaused = updated.isPaused
                    if TranscriptScrollPresentation.needsTailScroll(
                        bottomY: bottomY,
                        viewportHeight: viewport.size.height,
                        threshold: TranscriptLayout.followThreshold,
                        isFollowing: shouldFollow,
                        isAdjusting: isAdjustingTranscriptScroll
                    ) {
                        scheduleTranscriptScroll(using: proxy)
                    }
                }
                .onPreferenceChange(TranscriptRowFramesPreferenceKey.self) { frames in
                    transcriptViewport.frames = frames
                    transcriptViewport.rememberMeasuredHeights(frames)
                    recordTranscriptScrollSnapshot(
                        messages: messages,
                        hasNewerMessages: hasNewerMessages
                    )
                }
                .onPreferenceChange(TranscriptPartFramesPreferenceKey.self) { frames in
                    transcriptViewport.partFrames = frames
                }
                .onPreferenceChange(PromptRowFramesPreferenceKey.self) { frames in
                    guard !isSessionTransitioning, !isPromptJumping else { return }
                    let next = PromptRailPresentation.currentPromptID(
                        in: prompts,
                        frames: frames,
                        readingLine: TranscriptLayout.promptReadingLine
                    )
                    // Scroll fires this constantly; only the marker moving is news.
                    guard next != currentPromptID else { return }
                    currentPromptID = next
                }
                .onChange(of: transcriptScrollToken(for: messages)) { _ in
                    guard isFollowingTranscriptTail, !isTranscriptAutoFollowPaused else { return }
                    scheduleTranscriptScroll(using: proxy)
                }
                .onChange(of: transcriptScrollRequest) { _ in
                    guard pendingSessionScrollRestore == nil else { return }
                    scrollToTranscriptTail(using: proxy)
                }
                .onAppear {
                    DispatchQueue.main.async {
                        if let restore = pendingSessionScrollRestore,
                           restore.sessionID == activeSessionId {
                            restoreSessionScroll(restore, using: proxy)
                        } else {
                            pendingSessionScrollRestore = nil
                            scrollToTranscriptTail(using: proxy)
                        }
                    }
                }
            }
        }
    }

    /// Rows inside the viewport plus 1.5 screens of buffer mount normally.
    /// Everything else keeps its measured height as a placeholder, preserving
    /// document geometry and anchor math without laying out Markdown or tools.
    private func mountedRowIDs(
        for rows: [TranscriptVisibleRow],
        viewportHeight: CGFloat,
        epoch: Int
    ) -> Set<TranscriptVisibleRow.ID>? {
        _ = epoch  // Body dependency: scroll band revision.
        guard !mountsEveryTranscriptRow else { return nil }
        return TranscriptVirtualization.mountedRowIDs(
            rows: rows,
            viewportHeight: viewportHeight,
            buffer: viewportHeight * 1.5,
            isMeasured: { transcriptViewport.measuredHeight(for: $0.message.id) != nil },
            frame: { transcriptViewport.currentFrame(for: $0.message.id) },
            mustMount: mustMountTranscriptRow
        )
    }

    /// Exact measurement, history restoration and accessibility take priority
    /// over saving work; those paths need every row in the window mounted.
    private var mountsEveryTranscriptRow: Bool {
        if isAdjustingTranscriptScroll || historyLoadID != nil || historyAnchorRestoreTask != nil {
            return true
        }
        if isSessionTransitioning || isPreparingSessionPresentation {
            return true
        }
        return NSWorkspace.shared.isVoiceOverEnabled
    }

    /// Streaming content and non-terminal tool/thinking rows can change height
    /// without a scroll event, so they always stay mounted.
    private func mustMountTranscriptRow(_ row: TranscriptVisibleRow) -> Bool {
        if row.message.isStreaming { return true }
        if row.message.compaction?.status == .running { return true }
        for part in row.message.parts {
            switch part {
            case .tool(let tool):
                if !tool.state.isTerminal || tool.approval != nil { return true }
            case .thinking(let thinking):
                if thinking.state == .running { return true }
            case .text, .skill, .image:
                break
            }
        }
        return false
    }

    /// One identity for both the mounted and virtualized states. Geometry
    /// preferences live on this container, so a row switching between real
    /// content and a measured placeholder cannot report the same preference
    /// twice in one layout pass.
    private func transcriptRowContainer(
        _ row: TranscriptVisibleRow,
        isGrouped: Bool,
        isMounted: Bool
    ) -> some View {
        Group {
            if isMounted {
                transcriptRow(row.message, isGrouped: isGrouped)
            } else {
                virtualizedTranscriptRow(row)
            }
        }
        .background {
            GeometryReader { rowFrame in
                Color.clear.preference(
                    key: TranscriptRowFramesPreferenceKey.self,
                    value: [
                        row.message.id: rowFrame.frame(
                            in: .named(TranscriptLayout.documentCoordinateSpace)
                        )
                    ]
                )
            }
        }
        .background {
            if row.message.role == .user {
                GeometryReader { rowFrame in
                    Color.clear.preference(
                        key: PromptRowFramesPreferenceKey.self,
                        value: [
                            row.message.id: rowFrame.frame(
                                in: .named(TranscriptLayout.coordinateSpace)
                            )
                        ]
                    )
                }
            }
        }
    }

    /// Keeps the row/prompt geometry contract identical to a mounted row so the
    /// scroll anchor, history compensation and prompt rail keep working.
    private func virtualizedTranscriptRow(_ row: TranscriptVisibleRow) -> some View {
        let height = transcriptViewport.measuredHeight(for: row.message.id) ?? 1
        return Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            // Keep ScrollViewReader anchors available even while virtualized.
            .background {
                Color.clear
                    .id(row.message.id)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .accessibilityHidden(true)
    }

    private func transcriptRow(_ message: PiChatMessage, isGrouped: Bool) -> some View {
        TranscriptMessageSnapshotView(fallback: message, store: sessionStore,
            sessionID: presentedSessionID ?? "", isGrouped: isGrouped) { snapshot in
        ChatMessageRow(
            message: snapshot,
            loadedToolOutputs: loadedToolOutputs,
            loadingToolOutputIDs: loadingToolOutputIDs,
            onLoadToolOutput: loadToolOutput,
            canRetryCompaction: snapshot.compaction != nil && canCompact,
            onRetryCompaction: { compactContext(nil) },
            onResolve: { approval, decision in
                resolve(approval: approval, decision: decision)
            }
        )
        .equatable()
        }
        .background {
            if highlightedPromptID == message.id {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(AppPalette.accentBar.opacity(0.13))
                    .padding(.horizontal, -10)
                    .padding(.vertical, -6)
                    .transition(.opacity)
            }
        }
        .animation(accessibilityReduceMotion ? nil : .easeOut(duration: 0.3), value: highlightedPromptID == message.id)
        // Scroll identity is separate from row identity: merging tool groups
        // must not reset the retained controls, focus or expanded details.
        .background { Color.clear.id(message.id).allowsHitTesting(false).accessibilityHidden(true) }
    }

    /// Scrolling to an anchor alone leaves the reader wondering whether the jump
    /// worked, so the target turn flashes once and then gets out of the way.
    private func selectPrompt(_ entry: PromptRailEntry, using proxy: ScrollViewProxy) {
        promptJumpTask?.cancel()
        promptJumpTask = nil
        promptJumpID = nil
        jump(to: entry, using: proxy)
    }

    private func jump(to entry: PromptRailEntry, using proxy: ScrollViewProxy) {
        transcriptScrollTask?.cancel()
        transcriptScrollTask = nil
        transcriptScrollTaskID = nil
        isFollowingTranscriptTail = false
        isTranscriptAutoFollowPaused = true
        let window = messagePresentation
        transcriptNavigation.pin(in: window.sourceIDs)
        if !window.sourceIDs.contains(entry.id) {
            loadPromptAndJump(entry, using: proxy)
            return
        }
        isAdjustingTranscriptScroll = true
        if !window.messages.contains(where: { $0.id == entry.id }), window.sourceIDs.contains(entry.id) {
            transcriptNavigation.jump(to: entry.id, in: window.sourceIDs)
            transcriptMessageLimit = transcriptNavigation.count
            presentedMessageLimit = transcriptNavigation.count
            let sessionID = activeSessionId
            DispatchQueue.main.async {
                guard activeSessionId == sessionID else { return }
                jump(to: entry, using: proxy)
            }
            return
        }
        withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.3)) {
            proxy.scrollTo(entry.id, anchor: .top)
        }
        highlightedPromptID = entry.id
        promptHighlightTask?.cancel()
        promptHighlightTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            highlightedPromptID = nil
        }
        DispatchQueue.main.async {
            isAdjustingTranscriptScroll = false
        }
    }

    private func loadPromptAndJump(_ entry: PromptRailEntry, using proxy: ScrollViewProxy) {
        guard let sessionID = activeSessionId else {
            isAdjustingTranscriptScroll = false
            return
        }
        let taskID = UUID()
        promptJumpID = taskID
        isPromptJumping = true
        currentPromptID = entry.id
        promptJumpTask = Task { @MainActor in
            defer {
                if promptJumpID == taskID {
                    promptJumpID = nil
                    promptJumpTask = nil
                    isPromptJumping = false
                }
            }
            do {
                let found = try await sessionStore.loadEarlierMessages(
                    sessionId: sessionID,
                    untilMessageID: entry.id
                )
                guard !Task.isCancelled, activeSessionId == sessionID else { return }
                guard found else {
                    isAdjustingTranscriptScroll = false
                    actionFailure = AgentErrorPresentation(SessionStoreError.historyChanged(sessionID))
                    return
                }
                // Let the store publication reach the window projection before
                // placing the target at the top.
                try? await Task.sleep(nanoseconds: 16_000_000)
                guard !Task.isCancelled, activeSessionId == sessionID else { return }
                jump(to: entry, using: proxy)
            } catch is CancellationError {
                isAdjustingTranscriptScroll = false
            } catch {
                guard activeSessionId == sessionID else { return }
                isAdjustingTranscriptScroll = false
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func scheduleTranscriptScroll(using proxy: ScrollViewProxy) {
        guard transcriptScrollTask == nil else { return }
        let sessionID = activeSessionId
        let taskID = UUID()
        transcriptScrollTaskID = taskID
        transcriptScrollTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch { return }
            guard transcriptScrollTaskID == taskID else { return }
            transcriptScrollTask = nil
            transcriptScrollTaskID = nil
            guard !Task.isCancelled, activeSessionId == sessionID,
                  !isTranscriptAutoFollowPaused,
                  transcriptViewport.isNearBottom(threshold: TranscriptLayout.followThreshold) != true else { return }
            scrollToTranscriptTail(using: proxy)
        }
    }

    private func scrollToTranscriptTail(using proxy: ScrollViewProxy) {
        guard pendingSessionScrollRestore == nil else { return }
        transcriptScrollTask?.cancel()
        if transcriptNavigation.endID != nil {
            transcriptNavigation.revealLatest()
            transcriptMessageLimit = transcriptNavigation.count
            presentedMessageLimit = transcriptNavigation.count
            let sessionID = activeSessionId
            DispatchQueue.main.async {
                guard activeSessionId == sessionID else { return }
                scrollToTranscriptTail(using: proxy)
            }
            return
        }
        let sessionID = activeSessionId
        let taskID = UUID()
        transcriptScrollTaskID = taskID
        isTranscriptAutoFollowPaused = false
        isFollowingTranscriptTail = true
        isAdjustingTranscriptScroll = true
        proxy.scrollTo(TranscriptLayout.tailID, anchor: .bottom)

        // Markdown and tool rows can finish layout long after the first jump.
        // Keep correcting until the document height has been quiet for a few
        // frames; a user wheel/key event cancels the task and takes over.
        transcriptScrollTask = Task { @MainActor in
            defer {
                if transcriptScrollTaskID == taskID {
                    transcriptScrollTask = nil
                    transcriptScrollTaskID = nil
                    isAdjustingTranscriptScroll = false
                    isSessionScrollPending = false
                    if !isTranscriptAutoFollowPaused {
                        recordTranscriptScrollSnapshot(
                            messages: messagePresentation.messages,
                            hasNewerMessages: false,
                            isNearBottom: true
                        )
                    }
                }
            }
            let started = Date()
            var lastHeight = transcriptViewport.documentHeight() ?? -1
            var lastChange = started
            while Date().timeIntervalSince(started) < 2 {
                do {
                    try await Task.sleep(nanoseconds: 30_000_000)
                } catch { return }
                guard !Task.isCancelled, transcriptScrollTaskID == taskID,
                      activeSessionId == sessionID, !isTranscriptAutoFollowPaused else { return }
                proxy.scrollTo(TranscriptLayout.tailID, anchor: .bottom)
                if let height = transcriptViewport.documentHeight() {
                    if abs(height - lastHeight) > 0.5 {
                        lastHeight = height
                        lastChange = Date()
                    } else if Date().timeIntervalSince(lastChange) >= 0.15 {
                        return
                    }
                }
                await Task.yield()
            }
        }
    }

    private func loadEarlierMessages(
        messages: [PiChatMessage],
        using proxy: ScrollViewProxy
    ) {
        let window = messagePresentation
        let captured = transcriptViewport.captureVisibleAnchor(in: messages)
        let visibleSources = transcriptViewport.visibleSourceBounds(in: window)
        guard let anchor = captured?.message ?? messages.first, let record = presentedRecord,
              record.id == activeSessionId, !isSessionTransitioning, historyLoadID == nil,
              window.hasCachedEarlierMessages || record.hasEarlierMessages else { return }
        let sessionID = record.id
        let loadID = UUID()
        historyLoadID = loadID
        historyPrefetchCursor = nil // Explicit user input may retry a failed prefetch.
        actionFailure = nil
        transcriptScrollTask?.cancel()
        transcriptScrollTask = nil
        pauseTranscriptAutoFollow()
        isAdjustingTranscriptScroll = true
        Task { @MainActor in
            defer {
                if historyLoadID == loadID {
                    historyLoadID = nil
                    historyLoadRevision &+= 1
                    if historyAnchorRestoreID != loadID {
                        isAdjustingTranscriptScroll = false
                    }
                }
            }
            do {
                let additionalCount: Int
                if window.hasCachedEarlierMessages {
                    additionalCount = TranscriptWindow.batchSize
                } else {
                    additionalCount = try await sessionStore.loadEarlierMessages(sessionId: sessionID)
                }
                guard activeSessionId == sessionID, historyLoadID == loadID,
                      additionalCount > 0 || messagePresentation.hasCachedEarlierMessages else { return }
                transcriptNavigation.revealEarlier(in: messagePresentation.sourceIDs,
                    retainingThroughID: visibleSources?.lastID)
                transcriptMessageLimit = transcriptNavigation.count
                presentedMessageLimit = transcriptNavigation.count
                await Task.yield()
                guard activeSessionId == sessionID, historyLoadID == loadID else { return }
                restoreTranscriptAnchor(
                    anchor,
                    anchorPosition: .top,
                    viewportOffset: captured?.offset,
                    partID: captured?.partID,
                    sessionID: sessionID,
                    restorationID: loadID,
                    using: proxy
                )
                prefetchEarlierIfNeeded()
            } catch {
                guard activeSessionId == sessionID, historyLoadID == loadID else { return }
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    /// Fetch one page ahead without moving the pinned window or blocking cached
    /// navigation. A foreground load joins this Store request if it is still pending.
    private func prefetchEarlierIfNeeded() {
        let window = messagePresentation
        guard historyPrefetchTask == nil, !isSessionTransitioning,
              let record = presentedRecord, record.id == activeSessionId,
              record.hasEarlierMessages, let cursor = record.historyCursor,
              historyPrefetchCursor != cursor,
              window.sourceIDs.count >= TranscriptWindow.batchSize,
              window.sourceRange.lowerBound < TranscriptWindowNavigation.navigationStep else { return }
        let sessionID = record.id
        let id = UUID()
        historyPrefetchID = id; historyPrefetchCursor = cursor
        historyPrefetchTask = Task { @MainActor in
            defer {
                if historyPrefetchID == id { historyPrefetchTask = nil; historyPrefetchID = nil }
            }
            do {
                _ = try await sessionStore.loadEarlierMessages(sessionId: sessionID)
            } catch {
                // Preserve current history; an explicit wheel/click can retry.
            }
        }
    }

    private func loadNewerMessages(messages: [PiChatMessage], using proxy: ScrollViewProxy) {
        let window = messagePresentation
        guard let last = messages.last, let sessionID = activeSessionId,
              window.hasNewerMessages, historyLoadID == nil,
              !isSessionTransitioning, !isAdjustingTranscriptScroll else { return }
        let captured = transcriptViewport.captureVisibleAnchor(in: messages)
        var next = transcriptNavigation
        next.revealNewer(in: window.sourceIDs,
            retainingFromID: transcriptViewport.visibleSourceBounds(in: window)?.firstID)
        guard next != transcriptNavigation else {
            historyLoadRevision &+= 1 // Re-arm when a tall visible source must stay pinned.
            return
        }
        let loadID = UUID()
        historyLoadID = loadID
        pauseTranscriptAutoFollow()
        isAdjustingTranscriptScroll = true
        transcriptNavigation = next
        transcriptMessageLimit = transcriptNavigation.count
        presentedMessageLimit = transcriptNavigation.count
        let newIDs = Set(messagePresentation.messages.map(\.id))
        if captured?.partID == nil, transcriptViewport.removeLeadingRows(messages, retaining: newIDs) {
            DispatchQueue.main.async {
                guard activeSessionId == sessionID, historyLoadID == loadID else { return }
                historyLoadID = nil
                historyLoadRevision &+= 1
                isAdjustingTranscriptScroll = false
            }
        } else {
            restoreTranscriptAnchor(
                captured?.message ?? last,
                anchorPosition: captured == nil ? .bottom : .top,
                viewportOffset: captured?.offset,
                partID: captured?.partID,
                sessionID: sessionID,
                restorationID: loadID,
                using: proxy
            )
            historyLoadID = nil
            historyLoadRevision &+= 1
        }
    }

    private func restoreTranscriptAnchor(
        _ anchor: PiChatMessage,
        anchorPosition: UnitPoint,
        viewportOffset: CGFloat? = nil,
        partID: String? = nil,
        sessionID: String,
        restorationID: UUID,
        settlesSessionScroll: Bool = false,
        using proxy: ScrollViewProxy
    ) {
        historyAnchorRestoreTask?.cancel()
        historyAnchorRestoreID = restorationID
        let partIDs = Set(anchor.parts.map(\.id))
        let expectedRows = Set(messagePresentation.messages.map(\.id))
        let anchorID = partID ?? messagePresentation.messages.first {
            $0.id == anchor.id || $0.parts.contains { partIDs.contains($0.id) }
        }?.id ?? anchor.id
        proxy.scrollTo(anchorID, anchor: anchorPosition)

        // Keep restoration independent of the network/load gate so another
        // wheel gesture can cancel these retries instead of being blocked.
        historyAnchorRestoreTask = Task { @MainActor in
            defer {
                if historyAnchorRestoreID == restorationID {
                    historyAnchorRestoreTask = nil
                    historyAnchorRestoreID = nil
                    isAdjustingTranscriptScroll = false
                    if settlesSessionScroll {
                        isSessionScrollPending = false
                    }
                }
            }
            // Preference dictionaries can still describe the *old* window
            // after Task.yield, especially under layout or scheduler pressure.
            // Correcting against those coordinates can move to the wrong row.
            let deadline = ContinuousClock.now + .seconds(2)
            var stableSamples = 0
            while ContinuousClock.now < deadline {
                do { try await Task.sleep(nanoseconds: 30_000_000) } catch { return }
                guard !Task.isCancelled, historyAnchorRestoreID == restorationID,
                      activeSessionId == sessionID else { return }
                guard transcriptViewport.hasFrames(forExactly: expectedRows) else {
                    stableSamples = 0
                    continue
                }
                if let viewportOffset, let frame = transcriptViewport.currentFrame(for: anchorID) {
                    if abs(frame.minY - viewportOffset) <= 0.5 {
                        stableSamples += 1
                        if stableSamples >= 3 { return }
                    } else {
                        stableSamples = 0
                        transcriptViewport.restoreOffset(viewportOffset, for: anchorID)
                    }
                } else {
                    proxy.scrollTo(anchorID, anchor: anchorPosition)
                }
            }
        }
    }

    /// Restore a session snapshot after the transcript has mounted. The
    /// window was already re-centred around the anchor by the presentation
    /// task; this only has to place the same message at the same offset.
    private func restoreSessionScroll(
        _ restore: PendingSessionScrollRestore,
        using proxy: ScrollViewProxy
    ) {
        guard presentedRecord?.id == restore.sessionID,
              let anchor = messagePresentation.messages.first(
                where: { $0.id == restore.snapshot.anchorMessageID }
              ) else {
            pendingSessionScrollRestore = nil
            isSessionScrollPending = false
            scrollToTranscriptTail(using: proxy)
            return
        }
        pendingSessionScrollRestore = nil
        isTranscriptAutoFollowPaused = true
        isFollowingTranscriptTail = false
        isAdjustingTranscriptScroll = true
        restoreTranscriptAnchor(
            anchor,
            anchorPosition: .top,
            viewportOffset: restore.snapshot.anchorOffset,
            sessionID: restore.sessionID,
            restorationID: restore.restorationID,
            settlesSessionScroll: true,
            using: proxy
        )
    }

    private func recordTranscriptScrollSnapshot(
        messages: [PiChatMessage],
        hasNewerMessages: Bool,
        isNearBottom: Bool? = nil,
        now: Date = Date()
    ) {
        guard scrollSnapshotThrottle.shouldSample(now: now) else { return }
        guard let sessionID = presentedSessionID,
              sessionID == activeSessionId,
              !isSessionTransitioning,
              !isSessionScrollPending,
              !isAdjustingTranscriptScroll,
              !messages.isEmpty,
              let anchor = transcriptViewport.captureMessageAnchor(in: messages) else { return }
        let nearBottom = (isNearBottom
            ?? transcriptViewport.isNearBottom(threshold: TranscriptLayout.followThreshold)
            ?? false) && !hasNewerMessages
        transcriptScrollSnapshots.save(
            anchorMessageID: anchor.message.id,
            anchorOffset: anchor.offset,
            atBottom: nearBottom,
            for: sessionID,
            now: now
        )
    }

    private func pauseTranscriptAutoFollow() {
        transcriptScrollTask?.cancel()
        transcriptScrollTask = nil
        transcriptScrollTaskID = nil
        historyAnchorRestoreTask?.cancel()
        historyAnchorRestoreTask = nil
        historyAnchorRestoreID = nil
        isAdjustingTranscriptScroll = false
        isSessionScrollPending = false
        if transcriptNavigation.endID == nil {
            let sourceIDs = messagePresentation.sourceIDs
            if !sourceIDs.isEmpty { transcriptNavigation.pin(in: sourceIDs) }
        }
        guard !isTranscriptAutoFollowPaused else { return }
        isTranscriptAutoFollowPaused = true
        isFollowingTranscriptTail = false
    }

    private func updateTranscriptAutoFollowFromScrollView(isNearBottom: Bool) {
        // Bounds notifications can arrive while a programmatic jump is still
        // settling. The jump task owns state until its final retry; afterwards
        // the observer reports the real AppKit position, including a failed
        // jump that landed short of the tail.
        guard !isAdjustingTranscriptScroll, !isSessionScrollPending else { return }
        if isNearBottom, transcriptNavigation.endID != nil { transcriptNavigation.followTail() }
        if isTranscriptAutoFollowPaused == isNearBottom {
            isTranscriptAutoFollowPaused = !isNearBottom
        }
        if isFollowingTranscriptTail != isNearBottom {
            isFollowingTranscriptTail = isNearBottom
        }
    }

    private var emptySession: some View {
        ScrollView {
            VStack(spacing: 30) {
                VStack(spacing: 8) {
                    Text(L10n.string("chat.welcome"))
                        .font(.system(size: 34, weight: .regular))
                        .foregroundStyle(Color.primary.opacity(0.86))

                    Text(mode == .work
                        ? L10n.string("chat.work_subtitle")
                        : L10n.string("chat.chat_subtitle"))
                        .font(.system(size: 14))
                        .foregroundStyle(Color.primary.opacity(0.48))
                }

                HStack(spacing: 12) {
                    ForEach(SessionSuggestion.defaults) { suggestion in
                        Button {
                            draft = suggestion.prompt
                        } label: {
                            SessionSuggestionCard(suggestion: suggestion)
                        }
                        .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: AppCornerRadius.card))
                        .frame(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: 820)
            }
            .padding(.horizontal, 28)
            .padding(.top, 54)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
    }

    private struct SessionTranscriptLoadingMask: View {
        @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

        @State private var shimmerProgress: CGFloat = -0.35
        @State private var sweepsShimmer = true

        var body: some View {
            ZStack {
                AppPalette.windowGradient

                skeletonContent
                    .overlay {
                        if !accessibilityReduceMotion, sweepsShimmer {
                            GeometryReader { geometry in
                                LinearGradient(
                                    colors: [
                                        .clear,
                                        Color.primary.opacity(0.1),
                                        .clear
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: max(120, geometry.size.width * 0.24))
                                .offset(x: geometry.size.width * shimmerProgress)
                            }
                            .mask(skeletonContent)
                            .allowsHitTesting(false)
                        }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: .top)
            .clipped()
            .onAppear {
                guard !accessibilityReduceMotion else { return }
                shimmerProgress = -0.35
                withAnimation(
                    .linear(duration: 1.3)
                        .repeatForever(autoreverses: false)
                ) {
                    shimmerProgress = 1.35
                }
            }
            .task {
                // A swap settles in well under a second; a sweep that repeats
                // forever only keeps the main thread awake for a mask nobody
                // is waiting on. Let two passes through, then hold still.
                try? await Task.sleep(nanoseconds: 2_600_000_000)
                sweepsShimmer = false
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.string("chat.session_loading"))
        }

        private var skeletonContent: some View {
            VStack(alignment: .leading, spacing: 26) {
                HStack {
                    Spacer(minLength: 80)
                    VStack(alignment: .trailing, spacing: 8) {
                        SkeletonLine(relativeWidth: 0.72, height: 13)
                        SkeletonLine(relativeWidth: 0.46, height: 10)
                    }
                    .frame(maxWidth: 340)
                }

                VStack(alignment: .leading, spacing: 9) {
                    SkeletonLine(relativeWidth: 0.9, height: 13)
                    SkeletonLine(relativeWidth: 0.78, height: 13)
                    SkeletonLine(relativeWidth: 0.58, height: 13)
                    SkeletonLine(relativeWidth: 0.12, height: 8)
                        .padding(.top, 2)
                }

                HStack(spacing: 9) {
                    Circle()
                        .fill(Color.primary.opacity(0.075))
                        .frame(width: 16, height: 16)
                    SkeletonLine(relativeWidth: 0.31, height: 11)
                }
                .frame(maxWidth: 330, alignment: .leading)

                HStack {
                    Spacer(minLength: 120)
                    VStack(alignment: .trailing, spacing: 8) {
                        SkeletonLine(relativeWidth: 0.84, height: 13)
                        SkeletonLine(relativeWidth: 0.54, height: 10)
                    }
                    .frame(maxWidth: 390)
                }

                VStack(alignment: .leading, spacing: 9) {
                    SkeletonLine(relativeWidth: 0.86, height: 13)
                    SkeletonLine(relativeWidth: 0.94, height: 13)
                    SkeletonLine(relativeWidth: 0.69, height: 13)
                    SkeletonLine(relativeWidth: 0.42, height: 13)
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.top, 28)
            .padding(.bottom, 20)
            .blur(radius: 0.35)
        }
    }

    private struct SkeletonLine: View {
        let relativeWidth: CGFloat
        let height: CGFloat

        var body: some View {
            GeometryReader { geometry in
                RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                    .fill(Color.primary.opacity(0.075))
                    .frame(width: geometry.size.width * relativeWidth, height: height)
            }
            .frame(height: height)
        }
    }

    private func send() {
        let text = SessionComposerState.submissionText(
            draft: draft,
            selectedCommand: selectedSlashCommand
        )
        guard
            SessionComposerState.primaryAction(
                draft: text,
                hasAttachments: !imageAttachments.isEmpty,
                isExecuting: isExecuting
            ) == .send,
            canSend
        else { return }

        guard let sessionId = activeSessionId else { return }
        if sessionStore.supportsCompaction, let instructions = CompactionPresentation.instructions(in: text) {
            guard imageAttachments.isEmpty, canCompact else { return }
            compactContext(instructions.isEmpty ? nil : instructions)
            draft = ""
            selectedSlashCommand = nil
            return
        }
        let queued = isExecuting
        let draftKey = composerDraftKey
        let submitted = composerDrafts.draft(for: draftKey)
        let promptImages = submitted.attachments.map(\.promptImage)
        let behavior = RunningMessageBehavior.resolve(runningMessageBehavior)
        guard let submissionID = composerDrafts.beginSubmission(for: draftKey, awaitsRunning: !queued) else { return }
        isTranscriptAutoFollowPaused = false
        isFollowingTranscriptTail = true
        transcriptScrollRequest &+= 1
        actionFailure = nil
        Task {
            defer { composerDrafts.endSubmission(submissionID, for: draftKey) }
            do {
                if queued {
                    try await sessionStore.enqueueInput(sessionId: sessionId, text: text,
                                                        images: promptImages, behavior: behavior)
                } else {
                    try await sessionStore.submitPrompt(sessionId: sessionId, text: text, images: promptImages)
                }
                composerDrafts.clearIfUnchanged(submitted, for: draftKey)
            } catch {
                if activeSessionId == sessionId {
                    actionFailure = AgentErrorPresentation(error)
                }
                // The original draft is still present on failure. If the user
                // edited it during submission, retain the failed payload too.
                if composerDrafts.draft(for: draftKey).revision != submitted.revision {
                    sessionStore.recoverDraft(sessionId: sessionId, text: text, images: promptImages, behavior: behavior)
                }
            }
        }
    }

    @ViewBuilder
    private var inputQueue: some View {
        if let record = activeRecord, !record.queuedInputs.isEmpty || !record.recoveredInputs.isEmpty {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 6) {
                    if !record.queuedInputs.isEmpty {
                        HStack {
                            Text(L10n.string(record.compaction != nil ? "chat.compaction.queue" : "chat.input_queue.pending"))
                            Spacer()
                            Button(L10n.string("chat.input_queue.clear")) {
                                Task {
                                    do { try await sessionStore.clearInputQueue(sessionId: record.id) } catch { actionFailure = AgentErrorPresentation(error) }
                                }
                            }
                            .disabled(composerDrafts.isSubmitting(sessionID: record.id))
                        }
                        ForEach(record.queuedInputs) { input in
                            HStack {
                                Text(input.behavior.title).foregroundStyle(.secondary)
                                Text(input.text.isEmpty ? L10n.string("chat.input_queue.images") : input.text)
                                    .lineLimit(2)
                                if !input.images.isEmpty {
                                    Image(systemName: "photo")
                                    Text("\(input.images.count)")
                                }
                            }
                        }
                    }
                    ForEach(record.recoveredInputs) { input in
                        HStack {
                            Text(L10n.string("chat.input_queue.cancelled")).foregroundStyle(.secondary)
                            Text(input.text.isEmpty ? L10n.string("chat.input_queue.images") : input.text).lineLimit(1)
                            Spacer()
                            Button(L10n.string("chat.input_queue.restore")) {
                                do {
                                    let attachments = try ComposerImageProcessor.process(
                                        input.images.map { ComposerImageSource(data: $0.data) }, existingAttachments: [])
                                    draft = input.text
                                    selectedSlashCommand = nil
                                    imageAttachments = attachments
                                    sessionStore.removeRecoveredInput(input.id, sessionId: record.id)
                                } catch { actionFailure = AgentErrorPresentation(error) }
                            }
                            .disabled(!draft.isEmpty || !imageAttachments.isEmpty || selectedSlashCommand != nil
                                      || composerDrafts.isSubmitting(sessionID: record.id))
                        }
                    }
                }
                .font(.system(size: 12))
                .padding(10)
            }
            .frame(height: min(180, CGFloat(record.queuedInputs.count + record.recoveredInputs.count) * 36 + (record.queuedInputs.isEmpty ? 20 : 48)))
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
            .padding(.bottom, 8)
            .accessibilityIdentifier("session-input-queue")
        }
    }

    private func handlePasteboard(_ pasteboard: NSPasteboard) -> Bool {
        let sources = ComposerImagePasteboard.sources(from: pasteboard)
        guard !sources.isEmpty else { return false }
        addImageSources(sources)
        return true
    }

    private func pickImageAttachments() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        panel.prompt = L10n.string("chat.image.add")

        guard panel.runModal() == .OK else { return }
        let sources = panel.urls.compactMap { url -> ComposerImageSource? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return ComposerImageSource(data: data)
        }
        addImageSources(sources)
    }

    private func addImageSources(_ sources: [ComposerImageSource]) {
        guard !sources.isEmpty else { return }
        guard !isProcessingImageAttachments else {
            actionFailure = AgentErrorPresentation(informationalKey: "chat.image.error.processing")
            return
        }

        let draftKey = composerDraftKey
        let existingAttachments = imageAttachments
        guard let processingID = composerDrafts.beginImageProcessing(for: draftKey) else { return }
        actionFailure = nil

        Task { @MainActor in
            do {
                let attachments = try await Task.detached(priority: .userInitiated) {
                    try ComposerImageProcessor.process(
                        sources,
                        existingAttachments: existingAttachments
                    )
                }.value
                guard composerDrafts.finishImageProcessing(processingID, attachments: attachments, for: draftKey) else { return }
                if composerDraftKey == draftKey { actionFailure = nil }
            } catch {
                guard composerDrafts.finishImageProcessing(processingID, attachments: [], for: draftKey),
                      composerDraftKey == draftKey else { return }
                let key = (error as? ComposerImageAttachmentError)?.localizationKey
                    ?? "chat.image.error.unsupported"
                actionFailure = AgentErrorPresentation(informationalKey: key)
            }
        }
    }

    private func removeImageAttachment(_ id: UUID) {
        imageAttachments.removeAll { $0.id == id }
    }

    private func loadSlashCommands() async {
        guard mode == .work, let sessionId = activeSessionId, !isLoadingSession else {
            slashCommands = []
            return
        }
        do {
            slashCommands = try await sessionStore.slashCommands(sessionId: sessionId)
            commandsLoadedSessionID = sessionId
            actionFailure = nil
        } catch {
            slashCommands = []
            commandsLoadedSessionID = nil
            actionFailure = AgentErrorPresentation(error)
        }
    }

    private func loadGitBranches() async {
        guard mode == .work, let project = selectedProject else {
            gitBranches = .unavailable
            return
        }
        let sessionId = activeSessionId
        do {
            let result = try await sessionStore.gitBranches(cwd: project.path)
            guard selectedProject?.id == project.id, activeSessionId == sessionId else { return }
            gitBranches = result
            guard
                result.available,
                let sessionId,
                activeRecord?.messages.isEmpty == true,
                activeRecord?.gitBranch == nil,
                let currentBranch = result.currentBranch,
                result.branches.contains(currentBranch)
            else { return }
            try? await sessionStore.setGitBranch(currentBranch, sessionId: sessionId)
        } catch {
            guard selectedProject?.id == project.id, activeSessionId == sessionId else { return }
            gitBranches = .unavailable
        }
    }

    private func selectGitBranch(_ branch: String) {
        guard let sessionId = activeSessionId, activeRecord?.messages.isEmpty == true else {
            return
        }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.setGitBranch(branch, sessionId: sessionId)
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func selectModel(_ model: PiModelOption) {
        guard let sessionId = activeSessionId else { return }
        guard let hostModel = sessionStore.availableModels.first(where: {
            $0.provider == model.provider && $0.id == model.modelID
        }) else { return }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.selectModel(hostModel, sessionId: sessionId)
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func selectThinkingLevel(_ thinkingLevel: AgentHostThinkingLevel) {
        guard let sessionId = activeSessionId else { return }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.selectThinkingLevel(
                    thinkingLevel,
                    sessionId: sessionId
                )
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func selectModelOption(
        _ option: AgentHostModelOption,
        enabled: Bool
    ) {
        guard let sessionId = activeSessionId else { return }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.selectModelOption(
                    option,
                    enabled: enabled,
                    sessionId: sessionId
                )
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func selectConfigOption(
        _ option: AgentHostACPSetConfigOptionResult.ConfigOption,
        value: AgentHostACPSetConfigOptionResult.ConfigOption.Value
    ) {
        guard let sessionId = activeSessionId else { return }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.selectConfigOption(
                    option,
                    value: value,
                    sessionId: sessionId
                )
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func selectSessionMode(_ modeId: String) {
        guard let sessionId = activeSessionId else { return }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.selectSessionMode(modeId, sessionId: sessionId)
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func selectAccessMode(_ accessMode: AgentHostAccessMode) {
        guard let sessionId = activeSessionId else { return }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.selectAccessMode(accessMode, sessionId: sessionId)
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func resolve(
        approval: AgentHostApprovalRequest,
        decision: AgentHostApprovalDecision
    ) {
        guard let sessionId = activeSessionId else { return }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.resolveApproval(
                    sessionId: sessionId,
                    requestId: approval.id,
                    decision: decision
                )
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func resolve(
        elicitation: AgentHostACPElicitationRequest,
        response: AgentHostACPElicitationResponse
    ) {
        actionFailure = nil
        Task {
            do {
                try await sessionStore.resolveElicitation(
                    sessionId: elicitation.sessionId,
                    requestId: elicitation.id,
                    response: response
                )
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private func loadToolOutput(_ tool: SessionToolRecord) {
        guard tool.outputTruncated,
              loadedToolOutputs[tool.id] == nil,
              loadingToolOutputIDs.insert(tool.id).inserted,
              let sessionId = activeSessionId else {
            return
        }
        Task {
            defer { loadingToolOutputIDs.remove(tool.id) }
            do {
                let output = try await sessionStore.toolOutput(
                    sessionId: sessionId,
                    toolCallId: tool.id
                )
                guard activeSessionId == sessionId else { return }
                storeLoadedToolOutput(output, for: tool.id)
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    /// On-demand tool output can be large and is only needed while its details
    /// are open. Keep a small byte-bounded LRU instead of retaining everything
    /// opened during a session.
    private func storeLoadedToolOutput(_ output: String, for id: String) {
        if let previous = loadedToolOutputs[id] {
            loadedToolOutputBytes -= previous.utf8.count
            loadedToolOutputOrder.removeAll { $0 == id }
        }
        loadedToolOutputs[id] = output
        loadedToolOutputOrder.append(id)
        loadedToolOutputBytes += output.utf8.count
        while loadedToolOutputOrder.count > 16 || loadedToolOutputBytes > 2_000_000,
              let oldest = loadedToolOutputOrder.first {
            loadedToolOutputOrder.removeFirst()
            if let removed = loadedToolOutputs.removeValue(forKey: oldest) {
                loadedToolOutputBytes -= removed.utf8.count
            }
        }
    }

    private func stopGeneration() {
        guard let sessionId = activeSessionId else { return }
        actionFailure = nil
        Task {
            do {
                try await sessionStore.abortSession(sessionId: sessionId)
            } catch {
                actionFailure = AgentErrorPresentation(error)
            }
        }
    }

    private var activeSessionId: String? {
        switch mode {
        case .chat:
            return sessionStore.selectedChatSessionId
        case .work:
            guard let project = selectedProject else { return nil }
            return sessionStore.selectedWorkSessionIdByProjectPath[project.path]
        }
    }

    private var activeRecord: SessionRecord? {
        guard let sessionId = activeSessionId else { return nil }
        return sessionStore.records[sessionId]
    }

    private var elicitationBinding: Binding<AgentHostACPElicitationRequest?> {
        Binding(
            get: {
                activeRecord?.pendingElicitations.first
                    ?? sessionStore.pendingElicitations.first
            },
            set: { _ in }
        )
    }

    private var presentedRecord: SessionRecord? {
        guard let sessionId = presentedSessionID else { return nil }
        return sessionStore.records[sessionId]
    }

    private var gitBranchLoadID: String {
        "\(mode):\(selectedProject?.path ?? ""):\(activeSessionId ?? "")"
    }

    private var sessionPresentationID: String {
        "\(mode):\(activeSessionId ?? "unselected")"
    }

    private var isSessionTransitioning: Bool {
        isLoadingSession
            || isPreparingSessionPresentation
            || (activeSessionId != nil && readySessionPresentationID != sessionPresentationID)
    }

    /// Commits the attempt's session as presented and clears the in-flight
    /// marker.
    ///
    /// Idempotent, and a no-op once a newer attempt has taken ownership, so
    /// overlapping swaps cannot clear each other's state. Comparing attempts
    /// instead of the id string also covers A → B → A, where the string alone
    /// would let the cancelled first A finish the second A.
    private func finishSessionPresentation(_ attempt: Int) {
        guard attempt == presentationAttempt else { return }
        let presentationID = sessionPresentationID
        if readySessionPresentationID != presentationID {
            readySessionPresentationID = presentationID
        }
        isPreparingSessionPresentation = false
    }

    private var messagePresentation: TranscriptWindow {
        guard let record = presentedRecord else {
            return TranscriptWindow(messages: [], hiddenCount: 0)
        }
        return transcriptPresentation.project(record: record,
            structuralRevision: sessionStore.transcriptStructureRevision(sessionID: record.id),
            navigation: transcriptNavigation, limit: min(transcriptMessageLimit, presentedMessageLimit))
    }

    private func transcriptScrollToken(for messages: [PiChatMessage]) -> String {
        // Content height changes drive streaming follow; metadata/usage events do not.
        messages.last?.id ?? ""
    }

    private var canCompact: Bool {
        guard let record = activeRecord else { return false }
        return sessionStore.supportsCompaction && record.compaction == nil
            && !compactionRequests.contains(record.id)
            && (record.runState == .idle || record.runState == .failed)
            && !record.messages.isEmpty && !isSessionTransitioning
    }

    private var availableSlashCommands: [AgentHostSlashCommand] {
        guard sessionStore.supportsCompaction else { return slashCommands }
        return [AgentHostSlashCommand(name: "compact", description: L10n.string("chat.compaction.command"), source: .agent)]
            + slashCommands.filter { $0.name != "compact" }
    }

    private func compactContext(_ instructions: String?) {
        guard canCompact, let sessionId = activeSessionId else { return }
        compactionRequests.insert(sessionId)
        actionFailure = nil
        Task {
            defer { compactionRequests.remove(sessionId) }
            do {
                try await sessionStore.compact(sessionId: sessionId, instructions: instructions)
            } catch {
                if activeSessionId == sessionId { actionFailure = AgentErrorPresentation(error) }
            }
        }
    }

    private func cancelCompaction() {
        guard let sessionId = activeSessionId else { return }
        Task {
            do {
                try await sessionStore.cancelCompaction(sessionId: sessionId)
            } catch {
                if activeSessionId == sessionId { actionFailure = AgentErrorPresentation(error) }
            }
        }
    }

    private var isExecuting: Bool {
        switch activeRecord?.runState {
        case .submitting, .running, .stopping: return true
        default: return false
        }
    }

    private var canSend: Bool {
        let text = SessionComposerState.submissionText(draft: draft, selectedCommand: selectedSlashCommand)
        if sessionStore.supportsCompaction, CompactionPresentation.instructions(in: text) != nil {
            return canCompact && imageAttachments.isEmpty && !isProcessingImageAttachments
        }
        guard let record = activeRecord, let model = record.model,
              record.runState == .idle || record.runState == .failed || record.runState == .running,
              !composerDrafts.isSubmitting(sessionID: record.id) else { return false }
        if record.runState == .running && !sessionStore.supportsRunningInput { return false }
        let baseCanSend = sessionStore.availableModels.contains {
            $0.provider == model.provider && $0.id == model.id
        }
        return SessionComposerState.canSend(
            baseCanSend: baseCanSend,
            hasAttachments: !imageAttachments.isEmpty,
            isProcessingAttachments: isProcessingImageAttachments,
            selectedModelSupportsImages: selectedModelSupportsImages
        )
    }

    private var selectedModelSupportsImages: Bool {
        activeRecord?.model?.supportsImages == true
    }

    private var availableModels: [PiModelOption] {
        guard activeRecord != nil else { return [] }
        return sessionStore.availableModels.map(PiModelOption.init(model:))
    }

    private var selectedModel: PiModelOption? {
        return activeRecord?.model.map(PiModelOption.init(model:))
    }

    private var selectedModelName: String {
        selectedModel?.displayName ?? L10n.string("chat.select_model")
    }

    /// One failure surface for the conversation: an action the user just took
    /// wins over the turn's recorded failure, which wins over a host-level one.
    private var errorNotice: AgentErrorPresentation? {
        if let actionFailure { return actionFailure }
        if let recorded = activeRecord?.errorMessage, !recorded.isEmpty {
            return AgentErrorPresentation(rawMessage: recorded)
        }
        return hostError
    }

}

private enum TranscriptLayout {
    static let coordinateSpace = "transcript-scroll"
    static let documentCoordinateSpace = "transcript-document"
    static let tailID = "transcript-tail"
    static let rowSpacing: CGFloat = 12
    static let historyLoadThreshold: CGFloat = 160
    static let followThreshold: CGFloat = 72
    /// Reading line that decides which prompt the rail marks as current.
    static let promptReadingLine: CGFloat = 88
    /// Widest the transcript column gets before it stops growing.
    static let transcriptMaxWidth: CGFloat = 760
}

private struct SessionOpenFirstFrameReporter: View {
    let report: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear(perform: report)
    }
}

/// Prompt-rail entries are derived from every user turn and require whitespace
/// normalization. SwiftUI evaluates `ChatView.body` repeatedly during layout,
/// so cache the result until the presented session's transcript structure or
/// message identity changes.
@MainActor
final class PromptRailPresentationCache: ObservableObject {
    private struct Key: Equatable {
        let sessionID: String?
        let count: Int
        let structuralRevision: UInt64
        let firstID: String?
        let lastID: String?
        let promptCount: Int
        let firstPromptID: String?
        let lastPromptID: String?
    }

    private var key: Key?
    private var cached: [PromptRailEntry] = []

    func entries(
        record: SessionRecord?,
        fallbackMessages: [PiChatMessage],
        structuralRevision: UInt64
    ) -> [PromptRailEntry] {
        let sourceMessages: [PiChatMessage]
        let promptIndex: [AgentHostSessionPromptIndexEntry]
        if let record {
            sourceMessages = record.transcript
                .filter { $0.role == .user }
                .map { PiChatMessage(message: $0, isStreaming: false) }
            promptIndex = record.promptIndex
        } else {
            sourceMessages = fallbackMessages
            promptIndex = []
        }
        let nextKey = Key(
            sessionID: record?.id,
            count: sourceMessages.count,
            structuralRevision: structuralRevision,
            firstID: sourceMessages.first?.id,
            lastID: sourceMessages.last?.id,
            promptCount: promptIndex.count,
            firstPromptID: promptIndex.first?.id,
            lastPromptID: promptIndex.last?.id
        )
        if nextKey == key { return cached }
        let entries = PromptRailPresentation.entries(
            index: promptIndex,
            loadedMessages: sourceMessages
        )
        key = nextKey
        cached = entries
        return entries
    }
}

@MainActor final class TranscriptViewport {
    weak var scrollView: NSScrollView?
    private var absoluteFrames: [String: CGRect] = [:]
    private var absolutePartFrames: [String: CGRect] = [:]
    private var normalizedFrames: [String: CGRect] = [:]
    private var normalizedPartFrames: [String: CGRect] = [:]
    private var normalizedAt: CGFloat?
    private var partsNormalizedAt: CGFloat?

    // Preferences are measured in the document, not the moving viewport. This
    // makes an edge-wheel callback correct even before SwiftUI's next layout.
    // Normalized snapshots are cached for repeated reads at the same position.
    var frames: [String: CGRect] {
        get {
            let offset = scrollOffset
            if normalizedAt != offset {
                normalizedFrames = absoluteFrames.mapValues { $0.offsetBy(dx: 0, dy: -offset) }
                normalizedAt = offset
            }
            return normalizedFrames
        }
        set { absoluteFrames = newValue; normalizedAt = nil }
    }
    var partFrames: [String: CGRect] {
        get {
            let offset = scrollOffset
            if partsNormalizedAt != offset {
                normalizedPartFrames = absolutePartFrames.mapValues { $0.offsetBy(dx: 0, dy: -offset) }
                partsNormalizedAt = offset
            }
            return normalizedPartFrames
        }
        set { absolutePartFrames = newValue; partsNormalizedAt = nil }
    }
    private var scrollOffset: CGFloat {
        guard let scrollView, let document = scrollView.documentView else { return 0 }
        return TranscriptScrollPresentation.distances(documentBounds: document.bounds,
            visibleRect: scrollView.documentVisibleRect, isFlipped: document.isFlipped).fromTop
    }
    private func adjusted(_ frame: CGRect) -> CGRect { frame.offsetBy(dx: 0, dy: -scrollOffset) }

    func currentFrame(for id: String) -> CGRect? {
        (absolutePartFrames[id] ?? absoluteFrames[id]).map { adjusted($0) }
    }

    /// Whether a mounted row is at or near the viewport. One screen of buffer
    /// keeps scrolling smooth while avoiding Markdown work for rows the reader
    /// has scrolled away from. An unmeasured row renders normally.
    func isRowVisible(_ id: String) -> Bool {
        guard let scrollView else { return true }
        let height = scrollView.contentView.bounds.height
        guard height > 0, let raw = absoluteFrames[id] else { return true }
        return Self.isFrameVisible(adjusted(raw), viewportHeight: height, buffer: height)
    }

    nonisolated static func isFrameVisible(
        _ frame: CGRect,
        viewportHeight: CGFloat,
        buffer: CGFloat
    ) -> Bool {
        frame.maxY > -buffer && frame.minY < viewportHeight + buffer
    }

    func hasFrames(forExactly ids: Set<String>) -> Bool {
        absoluteFrames.count == ids.count && absoluteFrames.keys.allSatisfy(ids.contains)
    }

    // MARK: Virtualization heights

    private var virtualizationHeights: [String: CGFloat] = [:]

    func rememberMeasuredHeights(_ frames: [String: CGRect]) {
        for (id, frame) in frames where frame.height > 0 {
            virtualizationHeights[id] = frame.height
        }
    }

    func measuredHeight(for id: String) -> CGFloat? {
        virtualizationHeights[id]
    }

    /// A width change invalidates every cached height; the next pass mounts all
    /// rows and measures them at the new width before placeholders resume.
    func clearVirtualizationHeights() {
        virtualizationHeights.removeAll(keepingCapacity: true)
    }

    struct VisibleAnchor {
        let message: PiChatMessage
        let offset: CGFloat
        let partID: String?
    }

    func captureVisibleAnchor(in messages: [PiChatMessage]) -> VisibleAnchor? {
        guard let height = scrollView?.contentView.bounds.height else { return nil }
        for message in messages {
            guard let raw = absoluteFrames[message.id] else { continue }
            let frame = adjusted(raw)
            guard frame.maxY > 0, frame.minY < height else { continue }
            let parts = message.parts.compactMap { part -> (String, CGRect)? in
                guard let raw = absolutePartFrames[part.id] else { return nil }
                let rect = adjusted(raw)
                return rect.maxY > 0 && rect.minY < height ? (part.id, rect) : nil
            }
            if let part = parts.min(by: { $0.1.minY < $1.1.minY }) {
                return VisibleAnchor(message: message, offset: part.1.minY, partID: part.0)
            }
            return VisibleAnchor(message: message, offset: frame.minY, partID: nil)
        }
        return nil
    }

    /// Snapshot anchors use the message top instead of a part top: the row
    /// reported here survives tool grouping and part-id changes, and the
    /// restore loop can always resolve `currentFrame(for:)` for it.
    func captureMessageAnchor(in messages: [PiChatMessage]) -> (message: PiChatMessage, offset: CGFloat)? {
        guard let height = scrollView?.contentView.bounds.height else { return nil }
        for message in messages {
            guard let raw = absoluteFrames[message.id] else { continue }
            let frame = adjusted(raw)
            guard frame.maxY > 0, frame.minY < height else { continue }
            return (message, frame.minY)
        }
        return nil
    }

    func documentHeight() -> CGFloat? {
        scrollView?.documentView?.bounds.height
    }

    func isNearBottom(threshold: CGFloat) -> Bool? {
        guard let scrollView, let document = scrollView.documentView else { return nil }
        return TranscriptScrollPresentation.distances(
            documentBounds: document.bounds,
            visibleRect: scrollView.documentVisibleRect,
            isFlipped: document.isFlipped
        ).fromBottom <= threshold
    }

    /// Retain the source messages actually visible, including individual tools
    /// inside a tall merged group. Small/collapsed documents can page normally.
    func visibleSourceBounds(in window: TranscriptWindow) -> TranscriptRowSourceSpan? {
        guard let scrollView, let document = scrollView.documentView,
              document.bounds.height > scrollView.contentView.bounds.height + 1 else { return nil }
        let height = scrollView.contentView.bounds.height
        var ids: [String] = []
        for message in window.messages {
            guard let raw = absoluteFrames[message.id] else { continue }
            let frame = adjusted(raw)
            guard frame.maxY > 0, frame.minY < height else { continue }
            let visibleParts = message.parts.compactMap { part -> String? in
                guard let raw = absolutePartFrames[part.id] else { return nil }
                let rect = adjusted(raw)
                guard rect.maxY > 0, rect.minY < height else { return nil }
                return window.sourceMessageIDsByPartID[part.id]
            }
            if !visibleParts.isEmpty { ids += visibleParts } else if let span = window.sourceSpans[message.id] { ids += [span.firstID, span.lastID] }
        }
        let indices = ids.compactMap { window.sourcePositions[$0] ?? window.sourceIDs.firstIndex(of: $0) }
        guard let first = indices.min(), let last = indices.max() else { return nil }
        if first == window.sourceRange.lowerBound && last == window.sourceRange.upperBound - 1 { return nil }
        return TranscriptRowSourceSpan(firstID: window.sourceIDs[first], lastID: window.sourceIDs[last])
    }

    /// Removing rows changes the document origin. Compensate synchronously,
    /// before the next frame, so advancing the window neither skips nor repeats
    /// the content under the reader's pointer.
    func removeLeadingRows(_ oldRows: [PiChatMessage], retaining newIDs: Set<String>) -> Bool {
        guard let scrollView, let document = scrollView.documentView,
              let first = oldRows.first, let retained = oldRows.first(where: { newIDs.contains($0.id) }),
              let firstFrame = frames[first.id], let retainedFrame = frames[retained.id] else { return false }
        let removedHeight = retainedFrame.minY - firstFrame.minY
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin.y += document.isFlipped ? -removedHeight : removedHeight
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scrollView.reflectScrolledClipView(clip)
        return true
    }

    func restoreOffset(_ offset: CGFloat, for id: String) {
        guard let scrollView, let document = scrollView.documentView else { return }
        guard let frame = currentFrame(for: id) else { return }
        let delta = frame.minY - offset
        guard abs(delta) > 0.5 else { return }
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin.y += document.isFlipped ? delta : -delta
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scrollView.reflectScrolledClipView(clip)
    }
}

private struct TranscriptRowFramesPreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct TranscriptBottomPreferenceKey: PreferenceKey {
    static var defaultValue = CGFloat.infinity

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Where each user turn currently sits, in the transcript's own coordinate
/// space. Only user rows report, so the cost stays proportional to the number of
/// questions rather than the length of the conversation.
private struct PromptRowFramesPreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct TranscriptUserScrollObserver: NSViewRepresentable {
    let topThreshold: CGFloat
    let bottomThreshold: CGFloat
    let newerLoadThreshold: CGFloat
    let hasEarlierMessages: Bool
    let hasNewerMessages: Bool
    let viewport: TranscriptViewport
    let historyLoadRevision: Int
    let onUserScroll: () -> Void
    let onReachTop: () -> Void
    let onReachBottom: () -> Void
    let onScrollPositionChange: (Bool) -> Void
    let onVirtualizationWindowChange: () -> Void

    func makeNSView(context: Context) -> TranscriptUserScrollObserverView {
        let view = TranscriptUserScrollObserverView()
        view.topThreshold = topThreshold
        view.bottomThreshold = bottomThreshold
        view.newerLoadThreshold = newerLoadThreshold
        view.hasEarlierMessages = hasEarlierMessages
        view.hasNewerMessages = hasNewerMessages
        view.viewport = viewport
        view.historyLoadRevision = historyLoadRevision
        view.onUserScroll = onUserScroll
        view.onReachTop = onReachTop
        view.onReachBottom = onReachBottom
        view.onScrollPositionChange = onScrollPositionChange
        view.onVirtualizationWindowChange = onVirtualizationWindowChange
        return view
    }

    func updateNSView(_ nsView: TranscriptUserScrollObserverView, context: Context) {
        nsView.topThreshold = topThreshold
        nsView.bottomThreshold = bottomThreshold
        nsView.newerLoadThreshold = newerLoadThreshold
        nsView.hasEarlierMessages = hasEarlierMessages
        nsView.hasNewerMessages = hasNewerMessages
        nsView.viewport = viewport
        nsView.historyLoadRevision = historyLoadRevision
        nsView.onUserScroll = onUserScroll
        nsView.onReachTop = onReachTop
        nsView.onReachBottom = onReachBottom
        nsView.onScrollPositionChange = onScrollPositionChange
        nsView.onVirtualizationWindowChange = onVirtualizationWindowChange
    }
}

final class TranscriptUserScrollObserverView: NSView {
    var topThreshold: CGFloat = 0
    var bottomThreshold: CGFloat = 0
    var newerLoadThreshold: CGFloat = 0
    var hasEarlierMessages = false
    var hasNewerMessages = false
    var viewport: TranscriptViewport?
    var historyLoadRevision = 0 {
        didSet {
            guard oldValue != historyLoadRevision else { return }
            historyLoadTrigger.reset()
            newerLoadTrigger.reset()
            isUserScrolling = false
            scrollDirection = 0
            lastVirtualizationDistance = nil
            virtualizationChangePending = false
        }
    }
    var onUserScroll: () -> Void = {}
    var onReachTop: () -> Void = {}
    var onReachBottom: () -> Void = {}
    var onScrollPositionChange: (Bool) -> Void = { _ in }
    var onVirtualizationWindowChange: () -> Void = {}

    private weak var observedScrollView: NSScrollView?
    private var observers: [NSObjectProtocol] = []
    private var wheelMonitor: Any?
    private var keyMonitor: Any?
    private var scrollEndWork: DispatchWorkItem?
    private var positionCallbackWork: DispatchWorkItem?
    private var pendingReachedTop = false
    private var pendingReachedBottom = false
    private var pendingIsNearBottom: Bool?
    private var isUserScrolling = false
    private var scrollDirection = 0
    private var previousDistanceFromTop: CGFloat?
    private var lastVirtualizationDistance: CGFloat?
    private var virtualizationChangePending = false
    private var historyLoadTrigger = TranscriptHistoryLoadTrigger()
    private var newerLoadTrigger = TranscriptHistoryLoadTrigger()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeEnclosingScrollViewOnNextRunLoop()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        observeEnclosingScrollViewOnNextRunLoop()
    }

    deinit {
        removeObserver()
    }

    private func observeEnclosingScrollViewOnNextRunLoop() {
        DispatchQueue.main.async { [weak self] in
            self?.observeEnclosingScrollView()
        }
    }

    private func observeEnclosingScrollView() {
        let scrollView = enclosingScrollView
        guard observedScrollView !== scrollView else { return }
        removeObserver()
        guard let scrollView else { return }
        observedScrollView = scrollView
        viewport?.scrollView = scrollView
        scrollView.contentView.postsBoundsChangedNotifications = true
        // Discrete mouse wheels can have no gesture phase and emit no live-
        // scroll notifications. Observe their input before AppKit moves bounds.
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handleScrollWheel(event)
            return event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleScrollKey(event)
            return event
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.isUserScrolling = true
            self?.onUserScroll()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.reportScrollPosition()
            self?.isUserScrolling = false
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            self?.reportScrollPosition()
        })
        reportScrollPosition()
    }

    func handleScrollWheel(_ event: NSEvent) {
        guard event.type == .scrollWheel, event.scrollingDeltaY != 0,
              let scrollView = observedScrollView, let window = scrollView.window,
              event.window === window,
              scrollView.bounds.contains(scrollView.convert(event.locationInWindow, from: nil)) else { return }
        // Note the gesture before any early return: a wheel over the sidebar is
        // still a gesture, and the streaming reveal must hold for it too.
        ScrollActivity.note()
        if let content = window.contentView,
           isOverOtherScrollView(in: content, point: event.locationInWindow, excluding: scrollView) { return }
        beginUserScroll(direction: event.scrollingDeltaY > 0 ? -1 : 1, scrollView: scrollView)
    }

    func handleScrollKey(_ event: NSEvent) {
        guard event.type == .keyDown, let scrollView = observedScrollView,
              let window = scrollView.window, event.window === window else { return }
        if let textView = window.firstResponder as? NSTextView, textView.isEditable { return }
        if let responder = window.firstResponder as? NSView,
           responder !== scrollView, !responder.isDescendant(of: scrollView) { return }
        let direction: Int
        switch event.keyCode {
        case 125, 121, 119: direction = 1 // down, page down, end
        case 126, 116, 115: direction = -1 // up, page up, home
        default: return
        }
        beginUserScroll(direction: direction, scrollView: scrollView)
    }

    private func beginUserScroll(direction: Int, scrollView: NSScrollView) {
        if let document = scrollView.documentView {
            previousDistanceFromTop = TranscriptScrollPresentation.distances(
                documentBounds: document.bounds,
                visibleRect: scrollView.documentVisibleRect,
                isFlipped: document.isFlipped
            ).fromTop
        }
        isUserScrolling = true
        scrollDirection = direction
        if scrollDirection > 0 { pendingReachedTop = false } else { pendingReachedBottom = false }
        onUserScroll()
        reportScrollPosition()
        // Also sample after the wheel has actually moved the clip view, including
        // a wheel notch at the top where no bounds notification is emitted.
        DispatchQueue.main.async { [weak self] in self?.reportScrollPosition() }
        scrollEndWork?.cancel()
        let end = DispatchWorkItem { [weak self] in
            self?.reportScrollPosition()
            self?.isUserScrolling = false
        }
        scrollEndWork = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: end)
    }

    private func isOverOtherScrollView(in view: NSView, point: NSPoint, excluding transcript: NSScrollView) -> Bool {
        guard !view.isHiddenOrHasHiddenAncestor else { return false }
        // Only descend into views that contain the event point. Walking every
        // subview of the window on each wheel event was measurable in scroll
        // profiles; containment keeps this O(path to the point).
        let local = view.convert(point, from: nil)
        guard view.bounds.contains(local) else { return false }
        if let scroll = view as? NSScrollView, scroll !== transcript {
            if scroll.visibleRect.contains(local) { return true }
        }
        return view.subviews.contains { isOverOtherScrollView(in: $0, point: point, excluding: transcript) }
    }

    private func reportScrollPosition() {
        guard let scrollView = observedScrollView,
              let documentView = scrollView.documentView else { return }
        let distances = TranscriptScrollPresentation.distances(
            documentBounds: documentView.bounds,
            visibleRect: scrollView.documentVisibleRect,
            isFlipped: documentView.isFlipped
        )
        if isUserScrolling, let previousDistanceFromTop {
            let delta = distances.fromTop - previousDistanceFromTop
            if abs(delta) > 0.5 { scrollDirection = delta > 0 ? 1 : -1 }
        }
        previousDistanceFromTop = distances.fromTop
        if historyLoadTrigger.update(
            distanceFromTop: distances.fromTop,
            isUserScrolling: isUserScrolling && scrollDirection <= 0,
            hasEarlierMessages: hasEarlierMessages,
            threshold: topThreshold
        ) {
            pendingReachedTop = true
        }
        if newerLoadTrigger.update(
            distanceFromTop: distances.fromBottom,
            isUserScrolling: isUserScrolling && scrollDirection > 0,
            hasEarlierMessages: hasNewerMessages,
            threshold: newerLoadThreshold
        ) {
            pendingReachedBottom = true
        }
        // Always report the real position. A programmatic ScrollViewReader jump
        // can land short after lazy row estimates are replaced with real
        // heights; suppressing that `false` left the UI claiming it was at the
        // latest message and hid the recovery button.
        pendingIsNearBottom = distances.fromBottom <= bottomThreshold
        // Half a viewport is a cheap, allocation-free trigger for swapping
        // placeholders at a rate that cannot outrun the 1.5-screen buffer.
        let threshold = max(120, scrollView.contentView.bounds.height * 0.5)
        if lastVirtualizationDistance.map({ abs(distances.fromTop - $0) >= threshold }) ?? true {
            lastVirtualizationDistance = distances.fromTop
            virtualizationChangePending = true
        }
        schedulePositionCallbacks()
    }

    private func schedulePositionCallbacks() {
        guard positionCallbackWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.positionCallbackWork = nil
            let reachedTop = self.pendingReachedTop
            let reachedBottom = self.pendingReachedBottom
            let isNearBottom = self.pendingIsNearBottom
            self.pendingReachedTop = false
            self.pendingReachedBottom = false
            self.pendingIsNearBottom = nil
            // Never write SwiftUI state from AppKit's bounds notification. It
            // may be emitted inside HostingScrollView.updateValue(), where a
            // synchronous write causes an undefined update/layout feedback loop.
            if reachedTop { self.onReachTop() }
            if reachedBottom { self.onReachBottom() }
            if let isNearBottom { self.onScrollPositionChange(isNearBottom) }
            if self.virtualizationChangePending {
                self.virtualizationChangePending = false
                self.onVirtualizationWindowChange()
            }
        }
        positionCallbackWork = work
        DispatchQueue.main.async(execute: work)
    }

    private func removeObserver() {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        scrollEndWork?.cancel()
        scrollEndWork = nil
        positionCallbackWork?.cancel()
        positionCallbackWork = nil
        pendingReachedTop = false
        pendingReachedBottom = false
        pendingIsNearBottom = nil
        historyLoadTrigger.reset()
        newerLoadTrigger.reset()
        scrollDirection = 0
        previousDistanceFromTop = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        isUserScrolling = false
        observedScrollView = nil
    }
}

private struct SessionComposer: View {
    let sessionIdentity: String
    let mode: SidebarTab
    let projects: [PiProject]
    @Binding var selectedProject: PiProject?
    @Binding var draft: String
    @Binding var selectedSlashCommand: AgentHostSlashCommand?
    let slashCommands: [AgentHostSlashCommand]
    let promptHistory: [String]
    let imageAttachments: [ComposerImageAttachment]
    let isProcessingImageAttachments: Bool
    let selectedModelSupportsImages: Bool
    let isExecuting: Bool
    let isSubmittingInput: Bool
    let runningMessageBehavior: RunningMessageBehavior
    let canSend: Bool
    let availableModels: [PiModelOption]
    let selectedModel: PiModelOption?
    let selectedModelName: String
    let contextUsage: AgentHostContextUsage?
    let plan: [AgentHostACPPlanEntry]
    let extensionStatuses: [String: String]
    let extensionWidgets: [String: AgentHostExtensionWidget]
    let cost: AgentHostACPSessionCost?
    var responseModel: String?
    var compaction: AgentHostCompaction?
    var canCompact = false
    var onCompact: ((String?) -> Void)?
    var onCancelCompaction: (() -> Void)?
    let selectedThinkingLevel: AgentHostThinkingLevel?
    let availableThinkingLevels: [AgentHostThinkingLevel]
    let modelOptions: AgentHostModelOptions
    let genericConfigOptions: [AgentHostACPSetConfigOptionResult.ConfigOption]
    let genericModeState: AgentHostACPSessionModeState?
    let selectedAccessMode: AgentHostAccessMode?
    let gitBranches: [String]
    let isGitAvailable: Bool
    let selectedGitBranch: String?
    let canSelectGitBranch: Bool
    let onAddFolder: () -> Void
    let onSelectProject: (PiProject) -> Void
    let onSelectGitBranch: (String) -> Void
    let onSelectModel: (PiModelOption) -> Void
    let onSelectThinkingLevel: (AgentHostThinkingLevel) -> Void
    let onSelectModelOption: (AgentHostModelOption, Bool) -> Void
    let onSelectConfigOption: (
        AgentHostACPSetConfigOptionResult.ConfigOption,
        AgentHostACPSetConfigOptionResult.ConfigOption.Value
    ) -> Void
    let onSelectSessionMode: (String) -> Void
    let onSelectAccessMode: (AgentHostAccessMode) -> Void
    let onPasteboard: (NSPasteboard) -> Bool
    let onPickImages: () -> Void
    let onRemoveImage: (UUID) -> Void
    let onSend: () -> Void
    let onStop: () -> Void
    var computerUseStore: ComputerUseStore?

    private let cornerRadius = AppCornerRadius.panel

    @State private var editorHeight = SessionComposerState.minimumEditorHeight
    @State private var isComposerHovering = false
    @State private var isProjectPickerPresented = false
    @State private var isGitBranchPickerPresented = false
    @State private var gitBranchSearchQuery = ""
    @FocusState private var isGitBranchSearchFocused: Bool
    @State private var isModelPickerPresented = false
    @State private var modelSearchQuery = ""
    @FocusState private var isModelSearchFocused: Bool
    @State private var thinkingSliderValue = 0.0
    @State private var isAccessPickerPresented = false
    @State private var highlightedSlashCommandIndex = 0
    @State private var isSlashCommandPanelDismissed = false
    @State private var editorFocusRequest = 0
    @State private var promptHistoryNavigation = SessionComposerPromptHistoryNavigation()
    @State private var previewedImageAttachment: ComposerImageAttachment?
    @State private var isInputMethodComposing = false
    @State private var isActivityExpanded = false

    var body: some View {
        VStack(spacing: 9) {
            if let compaction {
                CompactionActivityView(compaction: compaction, onCancel: onCancelCompaction)
            }
            SessionActivityPanel(
                plan: plan,
                statuses: extensionStatuses,
                widgets: extensionWidgets,
                isExpanded: $isActivityExpanded
            )
            .frame(maxWidth: .infinity)

            if isSlashCommandPanelPresented {
                slashCommandPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            composerSurface
        }
        .animation(.easeOut(duration: 0.16), value: isSlashCommandPanelPresented)
        .onChange(of: draft) { _ in
            highlightedSlashCommandIndex = 0
            isSlashCommandPanelDismissed = false
        }
        .onChange(of: slashCommands.map(\.id)) { _ in
            highlightedSlashCommandIndex = 0
        }
        .onChange(of: sessionIdentity) { _ in
            isProjectPickerPresented = false
            isGitBranchPickerPresented = false
            gitBranchSearchQuery = ""
            isGitBranchSearchFocused = false
            isModelPickerPresented = false
            modelSearchQuery = ""
            isModelSearchFocused = false
            isAccessPickerPresented = false
            highlightedSlashCommandIndex = 0
            isSlashCommandPanelDismissed = false
            promptHistoryNavigation = SessionComposerPromptHistoryNavigation()
            previewedImageAttachment = nil
            isInputMethodComposing = false
            isActivityExpanded = false
        }
        .sheet(item: $previewedImageAttachment) { attachment in
            ComposerImagePreview(data: attachment.data)
        }
        // Lets outside clicks (transcript/sidebar/title bar) resign the caret.
        .background {
            ComposerSurfaceMarker()
        }
    }

    @ViewBuilder
    private var composerSurface: some View {
        Group {
            if mode.showsProjectSelection {
                VStack(spacing: 0) {
                    projectBar
                    editor
                        .background(AppPalette.raisedSurface)
                        .adaptiveCornerRadius(cornerRadius)
                }
                .containerShape(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .background(Color.primary.opacity(0.045))
                .adaptiveCornerRadius(cornerRadius)
                .overlay(
                    adaptiveRoundedShape(cornerRadius: cornerRadius)
                        .stroke(composerBorderColor, lineWidth: composerBorderWidth)
                )
                .shadow(color: AppPalette.raisedShadow, radius: 16, y: 5)
            } else {
                editor
                    .containerShape(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    )
                    .background(AppPalette.raisedSurface)
                    .adaptiveCornerRadius(cornerRadius)
                    .overlay(
                        adaptiveRoundedShape(cornerRadius: cornerRadius)
                            .stroke(composerBorderColor, lineWidth: composerBorderWidth)
                    )
                    .shadow(color: AppPalette.raisedShadow, radius: 16, y: 5)
            }
        }
        .onHover { isComposerHovering = $0 }
    }

    private var slashCommandQuery: String? {
        guard selectedSlashCommand == nil, !isSlashCommandPanelDismissed else { return nil }
        return SessionComposerState.slashQuery(in: draft, mode: mode)
    }

    private var filteredSlashCommands: [AgentHostSlashCommand] {
        guard let slashCommandQuery else { return [] }
        return SessionComposerState.filteredSlashCommands(
            slashCommands,
            query: slashCommandQuery
        )
    }

    private var isSlashCommandPanelPresented: Bool {
        slashCommandQuery != nil
    }

    private var slashCommandPanelHeight: CGFloat {
        guard !filteredSlashCommands.isEmpty else { return 58 }
        return CGFloat(min(filteredSlashCommands.count, 5) * 44 + 14)
    }

    private var slashCommandPanel: some View {
        Group {
            if filteredSlashCommands.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    Text(L10n.string("chat.slash.no_matches"))
                }
                .font(.system(size: 13))
                .foregroundStyle(Color.primary.opacity(0.48))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredSlashCommands.indices, id: \.self) { index in
                            slashCommandRow(filteredSlashCommands[index], index: index)
                        }
                    }
                    .padding(7)
                }
            }
        }
        .frame(height: slashCommandPanelHeight)
        .containerShape(
            RoundedRectangle(cornerRadius: AppCornerRadius.panel, style: .continuous)
        )
        .background(AppPalette.raisedSurface)
        .adaptiveCornerRadius(AppCornerRadius.panel)
        .overlay(
            adaptiveRoundedShape(cornerRadius: AppCornerRadius.panel)
                .stroke(Color.primary.opacity(0.10), lineWidth: 0.5)
        )
        .shadow(color: AppPalette.raisedShadow, radius: 14, y: 5)
        .accessibilityIdentifier("slash-command-menu")
    }

    private func slashCommandRow(
        _ command: AgentHostSlashCommand,
        index: Int
    ) -> some View {
        Button {
            selectSlashCommand(command)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: command.source.composerIcon)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20)

                Text(command.displayName)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)

                Spacer(minLength: 12)

                if let description = command.description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.primary.opacity(0.46))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Text(command.source.composerKindTitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.38))
                    .fixedSize()
            }
            .foregroundStyle(Color.primary.opacity(0.78))
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        }
        .buttonStyle(
            RoundedInteractionButtonStyle(
                cornerRadius: 10,
                isSelected: highlightedSlashCommandIndex == index
            )
        )
        .onHover { hovering in
            if hovering { highlightedSlashCommandIndex = index }
        }
        .accessibilityLabel(
            "\(command.displayName), \(command.source.composerKindTitle)"
        )
        .accessibilityIdentifier("slash-command-\(command.id)")
    }

    private func selectSlashCommand(_ command: AgentHostSlashCommand) {
        draft = SessionComposerState.draftAfterSelectingSlashCommand(from: draft)
        selectedSlashCommand = command
        isSlashCommandPanelDismissed = true
        editorFocusRequest += 1
    }

    private func removeSelectedSlashCommand() {
        guard selectedSlashCommand != nil else { return }
        selectedSlashCommand = nil
        draft = draft.isEmpty ? "/" : "/ \(draft)"
        editorFocusRequest += 1
    }

    private func handleEditorCommand(_ command: SessionComposerEditorCommand) -> Bool {
        switch command {
        case .confirmSuggestion:
            guard isSlashCommandPanelPresented,
                  filteredSlashCommands.indices.contains(highlightedSlashCommandIndex)
            else { return false }
            selectSlashCommand(filteredSlashCommands[highlightedSlashCommandIndex])
            return true
        case .selectPreviousSuggestion:
            guard isSlashCommandPanelPresented, !filteredSlashCommands.isEmpty else {
                return false
            }
            highlightedSlashCommandIndex = (
                highlightedSlashCommandIndex - 1 + filteredSlashCommands.count
            ) % filteredSlashCommands.count
            return true
        case .selectNextSuggestion:
            guard isSlashCommandPanelPresented, !filteredSlashCommands.isEmpty else {
                return false
            }
            highlightedSlashCommandIndex = (
                highlightedSlashCommandIndex + 1
            ) % filteredSlashCommands.count
            return true
        case .dismissSuggestions:
            if isSlashCommandPanelPresented {
                isSlashCommandPanelDismissed = true
                return true
            }
            if compaction != nil, let onCancelCompaction {
                onCancelCompaction()
                return true
            }
            return false
        case .deleteSelectedCommand:
            guard selectedSlashCommand != nil else { return false }
            removeSelectedSlashCommand()
            return true
        case .recallPreviousPrompt:
            let currentDraft = SessionComposerState.submissionText(
                draft: draft,
                selectedCommand: selectedSlashCommand
            )
            guard let prompt = promptHistoryNavigation.previous(
                in: promptHistory,
                currentDraft: currentDraft
            ) else { return false }
            applyRecalledPrompt(prompt)
            return true
        case .recallNextPrompt:
            guard let prompt = promptHistoryNavigation.next(in: promptHistory) else {
                return false
            }
            applyRecalledPrompt(prompt)
            return true
        }
    }

    private func applyRecalledPrompt(_ prompt: String) {
        let recalled = SessionComposerState.recalledPrompt(prompt, commands: slashCommands)
        selectedSlashCommand = recalled.selectedCommand
        draft = recalled.draft
    }

    private func submitPrompt() {
        promptHistoryNavigation.reset()
        onSend()
    }

    private var projectBar: some View {
        GeometryReader { geometry in
            HStack(spacing: 16) {
                projectPicker

                if selectedProject != nil {
                    gitBranchControl
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(width: geometry.size.width, height: 38)
            .popover(
                isPresented: $isProjectPickerPresented,
                attachmentAnchor: .point(
                    UnitPoint(
                        x: SessionComposerState.projectPickerPopoverAnchorX(
                            composerWidth: geometry.size.width
                        ),
                        y: 0
                    )
                ),
                arrowEdge: .top
            ) {
                projectPickerContent
            }
        }
        .frame(height: 38)
    }

    @ViewBuilder
    private var gitBranchControl: some View {
        if canSelectGitBranch {
            Button {
                gitBranchSearchQuery = ""
                isGitBranchPickerPresented.toggle()
            } label: {
                gitBranchLabel(opacity: isGitBranchPickerEnabled ? 0.82 : 0.28)
            }
            .buttonStyle(
                RoundedInteractionButtonStyle(
                    cornerRadius: 9,
                    isSelected: isGitBranchPickerPresented
                )
            )
            .disabled(!isGitBranchPickerEnabled)
            .accessibilityLabel(L10n.string("chat.select_branch"))
            .accessibilityIdentifier("git-branch-picker")
            .popover(isPresented: $isGitBranchPickerPresented, arrowEdge: .top) {
                gitBranchPickerContent
            }
        } else {
            gitBranchLabel(opacity: selectedGitBranch == nil ? 0.28 : 0.72)
                .help(L10n.string("chat.branch_read_only"))
                .accessibilityLabel(selectedGitBranch ?? L10n.string("chat.select_branch"))
                .accessibilityIdentifier("git-branch-picker")
        }
    }

    private func gitBranchLabel(opacity: Double) -> some View {
        HStack(spacing: 7) {
            GitBranchIcon()
            Text(selectedGitBranch ?? L10n.string("chat.select_branch"))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.system(size: 14))
        .foregroundStyle(Color.primary)
        .opacity(opacity)
        .padding(.horizontal, 9)
        .frame(height: 32)
        .background(
            adaptiveRoundedShape(cornerRadius: 9)
                .fill(Color.primary.opacity(0.045))
        )
    }

    private var gitBranchPickerContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Color.primary.opacity(0.42))
                TextField(L10n.string("chat.search_branches"), text: $gitBranchSearchQuery)
                    .textFieldStyle(.plain)
                    .focused($isGitBranchSearchFocused)
                    .accessibilityIdentifier("branch-picker-search")
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .frame(height: 42)

            Divider()

            ScrollView(.vertical) {
                if filteredGitBranches.isEmpty {
                    Text(L10n.string("chat.no_branches"))
                        .font(.system(size: 13))
                        .foregroundStyle(Color.primary.opacity(0.46))
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .padding(6)
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredGitBranches, id: \.self) { branch in
                            gitBranchPickerRow(branch)
                        }
                    }
                    .padding(6)
                }
            }
            .frame(height: gitBranchPickerListHeight)
            .accessibilityIdentifier("branch-picker-scroll-view")
        }
        .frame(width: 310)
        .onAppear {
            DispatchQueue.main.async {
                isGitBranchSearchFocused = true
            }
        }
    }

    private func gitBranchPickerRow(_ branch: String) -> some View {
        Button {
            onSelectGitBranch(branch)
            isGitBranchPickerPresented = false
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(branch == selectedGitBranch ? 1 : 0)
                    .frame(width: 14)
                GitBranchIcon()
                    .opacity(0.68)
                Text(branch)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
            }
            .font(.system(size: 13))
            .foregroundStyle(Color.primary.opacity(0.84))
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        }
        .buttonStyle(
            RoundedInteractionButtonStyle(
                cornerRadius: 8,
                isSelected: branch == selectedGitBranch
            )
        )
        .accessibilityIdentifier("git-branch-\(branch)")
    }

    private var filteredGitBranches: [String] {
        SessionComposerState.filteredGitBranches(
            gitBranches,
            query: gitBranchSearchQuery
        )
    }

    private var gitBranchPickerListHeight: CGFloat {
        let rowCount = max(
            SessionComposerState.visibleGitBranchRowCount(
                resultCount: filteredGitBranches.count
            ),
            1
        )
        return CGFloat(rowCount * 42 + 10)
    }

    private var isGitBranchPickerEnabled: Bool {
        isGitAvailable && !gitBranches.isEmpty
    }

    private var projectPicker: some View {
        Button {
            isProjectPickerPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text(selectedProject?.name ?? L10n.string("chat.select_project"))
                    .lineLimit(1)
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.42))
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Color.primary.opacity(selectedProject == nil ? 0.48 : 0.82))
            .padding(.horizontal, 8)
            .frame(height: 32)
        }
        .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: 9))
        .fixedSize()
        .accessibilityLabel(L10n.string("chat.select_project"))
    }

    private var projectPickerContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(projects) { project in
                Button {
                    onSelectProject(project)
                    isProjectPickerPresented = false
                } label: {
                    HStack(spacing: 8) {
                        Label(project.name, systemImage: "folder")
                            .lineLimit(1)
                        Spacer(minLength: 16)
                        if selectedProject?.id == project.id {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(Color.primary.opacity(0.82))
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                }
                .buttonStyle(
                    RoundedInteractionButtonStyle(
                        cornerRadius: 8,
                        isSelected: selectedProject?.id == project.id
                    )
                )
            }

            if !projects.isEmpty {
                Divider()
                    .padding(.vertical, 4)
            }

            Button {
                isProjectPickerPresented = false
                DispatchQueue.main.async {
                    onAddFolder()
                }
            } label: {
                Label(L10n.string("chat.add_project"), systemImage: "plus")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.primary.opacity(0.82))
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            }
            .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: 8))
        }
        .padding(8)
        .frame(width: SessionComposerState.projectPickerPopoverWidth)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !imageAttachments.isEmpty || isProcessingImageAttachments {
                imageAttachmentStrip
                    .disabled(isSubmittingInput)
            }

            if !imageAttachments.isEmpty, !selectedModelSupportsImages {
                Label(
                    L10n.string("chat.image.model_unsupported"),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .accessibilityIdentifier("image-model-unsupported")
            }

            ZStack(alignment: .topLeading) {
                GrowingTextEditor(
                    text: $draft,
                    height: $editorHeight,
                    leadingExclusionWidth: selectedSlashCommandTokenWidth,
                    focusRequest: editorFocusRequest,
                    onEditorCommand: handleEditorCommand,
                    onPasteboard: onPasteboard,
                    onCompositionChange: { isInputMethodComposing = $0 },
                    onSubmit: submitPrompt
                )
                .frame(height: editorHeight)
                .accessibilityIdentifier("session-composer-input")

                selectedSlashCommandToken

                if draft.isEmpty, selectedSlashCommand == nil, !isInputMethodComposing {
                    Text(L10n.string("chat.input_placeholder"))
                        .font(.system(size: 15))
                        .foregroundStyle(Color.primary.opacity(0.42))
                        .padding(.leading, 1)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: editorHeight)
            .disabled(isSubmittingInput)

            HStack(spacing: 10) {
                Button(action: onPickImages) {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.72))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: 9))
                .disabled(isSubmittingInput || isProcessingImageAttachments)
                .opacity(isSubmittingInput || isProcessingImageAttachments ? 0.45 : 1)
                .help(L10n.string("chat.image.add"))
                .accessibilityLabel(L10n.string("chat.image.add"))
                .accessibilityIdentifier("add-image-attachment")

                if mode == .work, let selectedAccessMode {
                    accessModeMenu(selectedAccessMode)
                }
                Spacer(minLength: 0)
                if contextUsage != nil || cost != nil {
                    ContextUsageIndicator(usage: contextUsage, cost: cost, responseModel: responseModel,
                                          canCompact: canCompact, onCompact: onCompact)
                }
                if genericModeState != nil || !genericConfigOptions.isEmpty {
                    genericConfigMenu
                }
                modelEffortPicker

                if isExecuting && primaryAction != .stop {
                    primaryButton(icon: "stop.fill", accessibilityLabel: L10n.string("chat.stop"),
                                  isActive: true, action: onStop)
                        .accessibilityIdentifier("stop-session")
                }
                primaryActionButton
            }
            .frame(height: 42)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var imageAttachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(imageAttachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        Button {
                            previewedImageAttachment = attachment
                        } label: {
                            Group {
                                if let preview = NSImage(data: attachment.data) {
                                    Image(nsImage: preview)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Image(systemName: "photo")
                                        .foregroundStyle(Color.secondary)
                                }
                            }
                            .frame(width: 54, height: 54)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(L10n.string("chat.image.preview"))
                        .accessibilityLabel(L10n.string("chat.image.preview"))
                        .accessibilityIdentifier("preview-image-\(attachment.id.uuidString)")

                        Button {
                            onRemoveImage(attachment.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(Color.primary.opacity(0.8))
                                .frame(width: 18, height: 18)
                                .background(.regularMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: 5, y: -5)
                        .help(L10n.string("chat.image.remove"))
                        .accessibilityLabel(L10n.string("chat.image.remove"))
                        .accessibilityIdentifier("remove-image-\(attachment.id.uuidString)")
                    }
                    .padding(.top, 5)
                    .padding(.trailing, 5)
                }

                if isProcessingImageAttachments {
                    VStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L10n.string("chat.image.processing"))
                            .font(.system(size: 10))
                            .foregroundStyle(Color.secondary)
                    }
                    .frame(width: 64, height: 54)
                    .accessibilityIdentifier("processing-image-attachments")
                }
            }
        }
        .frame(height: 64)
    }

    private var selectedSlashCommandTokenWidth: CGFloat {
        guard let command = selectedSlashCommand else { return 0 }
        let font = NSFont.systemFont(ofSize: 15, weight: .medium)
        let textWidth = (command.displayName as NSString).size(
            withAttributes: [.font: font]
        ).width
        return ceil(17 + 5 + textWidth)
    }

    @ViewBuilder
    private var selectedSlashCommandToken: some View {
        if let command = selectedSlashCommand {
            Button {
                removeSelectedSlashCommand()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: command.source.composerIcon)
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 17)
                    Text(command.displayName)
                        .font(.system(size: 15, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(Color.accentColor)
                .frame(height: 18)
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .help(L10n.format("chat.slash.remove", command.displayName))
            .accessibilityLabel(L10n.format("chat.slash.remove", command.displayName))
        }
    }

    private var isFastModeEnabled: Bool {
        selectedModel?.supportsFastMode == true && modelOptions.fastMode.enabled
    }

    /// Model and reasoning effort share one chip and one popover: they describe
    /// the same decision (which brain, thinking how hard), and splitting them
    /// into two pills made the composer read as three unrelated settings.
    private var modelEffortPicker: some View {
        Button {
            modelSearchQuery = ""
            if let selectedThinkingLevel {
                thinkingSliderValue = Double(
                    availableThinkingLevels.firstIndex(of: selectedThinkingLevel) ?? 0
                )
            }
            isModelPickerPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                if isFastModeEnabled {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.orange)
                        .accessibilityHidden(true)
                }

                Text(selectedModelName)
                    .lineLimit(1)

                if let selectedThinkingLevel {
                    Text(selectedThinkingLevel.composerTitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.primary.opacity(isFastModeEnabled ? 0.48 : 0.44))
                        .lineLimit(1)
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.42))
            }
            .font(.system(size: 14))
            .foregroundStyle(Color.primary.opacity(0.82))
            .padding(.horizontal, 8)
            .frame(height: 32)
        }
        .buttonStyle(
            RoundedInteractionButtonStyle(
                cornerRadius: 9,
                isSelected: isModelPickerPresented
            )
        )
        .fixedSize(horizontal: false, vertical: true)
        .disabled(availableModels.isEmpty)
        .help(composerModelSummary)
        .accessibilityLabel(composerModelSummary)
        .accessibilityIdentifier("session-model-effort")
        .popover(isPresented: $isModelPickerPresented, arrowEdge: .top) {
            modelPickerContent
        }
    }

    private var composerModelSummary: String {
        let parts = [selectedModelName, selectedThinkingLevel?.composerTitle, isFastModeEnabled ? L10n.string("chat.fast_mode") : nil]
        return parts.compactMap { $0 }.joined(separator: " · ")
    }

    private var genericConfigMenu: some View {
        Menu {
            if let genericModeState {
                Section(L10n.string("chat.agent_mode")) {
                    ForEach(genericModeState.availableModes) { mode in
                        Button {
                            onSelectSessionMode(mode.id)
                        } label: {
                            HStack {
                                Text(mode.name)
                                if mode.id == genericModeState.currentModeId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        .help(mode.description ?? mode.name)
                    }
                }
            }

            ForEach(genericConfigOptions, id: \.id) { option in
                genericConfigControl(option)
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.72))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.string("chat.agent_settings"))
        .accessibilityLabel(L10n.string("chat.agent_settings"))
        .accessibilityIdentifier("agent-config-menu")
    }

    @ViewBuilder
    private func genericConfigControl(
        _ option: AgentHostACPSetConfigOptionResult.ConfigOption
    ) -> some View {
        switch option.currentValue {
        case .boolean(let enabled):
            Toggle(
                option.name,
                isOn: Binding(
                    get: { enabled },
                    set: { onSelectConfigOption(option, .boolean($0)) }
                )
            )
        case .string(let currentValue):
            Menu(option.name) {
                ForEach(option.options ?? [], id: \.value) { choice in
                    Button {
                        onSelectConfigOption(option, .string(choice.value))
                    } label: {
                        HStack {
                            Text(choice.name)
                            if choice.value == currentValue {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
    }

    private var modelPickerContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Color.primary.opacity(0.42))
                TextField(L10n.string("chat.search_models"), text: $modelSearchQuery)
                    .textFieldStyle(.plain)
                    .focused($isModelSearchFocused)
                    .accessibilityIdentifier("model-picker-search")
            }
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
            )
            .padding(6)

            ScrollView(.vertical) {
                if filteredModels.isEmpty {
                    Text(L10n.string("chat.no_models"))
                        .font(.system(size: 13))
                        .foregroundStyle(Color.primary.opacity(0.46))
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .padding(6)
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredModels) { model in
                            modelPickerRow(model)
                        }
                    }
                    .padding(6)
                }
            }
            .frame(height: modelPickerListHeight)
            .accessibilityIdentifier("model-picker-scroll-view")

            Divider()
                .padding(.horizontal, 12)

            effortSection

            Divider()
                .padding(.horizontal, 12)

            VStack(spacing: 0) {
                modelOptionRow(
                    title: L10n.string("chat.fast_mode"),
                    detail: L10n.string(
                        modelOptions.fastMode.supported
                            ? "chat.fast_mode_detail"
                            : "chat.fast_unsupported"
                    ),
                    option: .fastMode,
                    state: modelOptions.fastMode,
                    accessibilityIdentifier: "fast-mode-toggle"
                )

                modelOptionRow(
                    title: L10n.string("chat.one_million_context"),
                    detail: nil,
                    option: .oneMillionContext,
                    state: modelOptions.oneMillionContext,
                    accessibilityIdentifier: "one-million-context-toggle"
                )
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .frame(width: 288)
        .onAppear {
            DispatchQueue.main.async {
                isModelSearchFocused = true
            }
        }
    }

    /// The reasoning slider lives in the same popover as the model list, directly
    /// under the row that opens it.
    @ViewBuilder
    private var effortSection: some View {
        if selectedThinkingLevel != nil, availableThinkingLevels.count > 1 {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Text(L10n.string("chat.effort"))
                        .foregroundStyle(Color.primary.opacity(0.48))
                    Text(pendingThinkingLevel?.composerTitle ?? selectedThinkingLevel?.composerTitle ?? "")
                        .foregroundStyle(Color.primary.opacity(0.82))
                    Spacer(minLength: 0)
                }
                .font(.system(size: 12.5, weight: .medium))

                HStack {
                    Text(L10n.string("chat.faster"))
                    Spacer(minLength: 0)
                    Text(L10n.string("chat.smarter"))
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Color.primary.opacity(0.44))

                ZStack {
                    HStack(spacing: 0) {
                        ForEach(availableThinkingLevels.indices, id: \.self) { index in
                            Circle()
                                .fill(Color.primary.opacity(0.25))
                                .frame(width: 4, height: 4)
                            if index < availableThinkingLevels.count - 1 {
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .allowsHitTesting(false)

                    Slider(
                        value: $thinkingSliderValue,
                        in: 0...Double(max(availableThinkingLevels.count - 1, 1)),
                        step: 1,
                        onEditingChanged: { isEditing in
                            guard !isEditing,
                                  let level = pendingThinkingLevel,
                                  level != selectedThinkingLevel else { return }
                            onSelectThinkingLevel(level)
                        }
                    )
                    .tint(Color.primary.opacity(0.20))
                    .accessibilityLabel(L10n.string("chat.thinking_accessibility"))
                    .accessibilityValue(
                        pendingThinkingLevel?.composerTitle ?? selectedThinkingLevel?.composerTitle ?? ""
                    )
                    .accessibilityIdentifier("thinking-level-slider")
                }
                .padding(.horizontal, 6)
                .frame(height: 32)
                .background(
                    adaptiveRoundedShape(cornerRadius: 10)
                        .fill(Color.primary.opacity(0.06))
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private func modelPickerRow(_ model: PiModelOption) -> some View {
        Button {
            onSelectModel(model)
            isModelPickerPresented = false
        } label: {
            HStack(spacing: 8) {
                ModelProviderIcon(model: model)
                Text(model.displayName)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if model.supportsFastMode {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(
                            Color.orange.opacity(model == selectedModel && isFastModeEnabled ? 1 : 0.35)
                        )
                        .help(L10n.string("chat.fast_mode"))
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(model == selectedModel ? 1 : 0)
                    .frame(width: 14)
            }
            .font(.system(size: 13))
            .foregroundStyle(Color.primary.opacity(0.84))
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        }
        .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: 7))
        .frame(maxWidth: .infinity)
    }

    private var filteredModels: [PiModelOption] {
        SessionComposerState.filteredModels(
            availableModels,
            query: modelSearchQuery
        )
    }

    private var modelPickerListHeight: CGFloat {
        let rowCount = max(
            SessionComposerState.visibleModelRowCount(
                resultCount: filteredModels.count
            ),
            1
        )
        return CGFloat(rowCount * 36 + 10)
    }

    private func modelOptionRow(
        title: String,
        detail: String?,
        option: AgentHostModelOption,
        state: AgentHostModelOptionState,
        accessibilityIdentifier: String
    ) -> some View {
        Toggle(
            isOn: Binding(
                get: { state.enabled },
                set: { onSelectModelOption(option, $0) }
            )
        ) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(state.supported ? 0.82 : 0.34))

                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.primary.opacity(state.supported ? 0.42 : 0.28))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(!state.supported)
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private var pendingThinkingLevel: AgentHostThinkingLevel? {
        SessionComposerState.thinkingLevel(
            forSliderValue: thinkingSliderValue,
            availableLevels: availableThinkingLevels
        )
    }

    private func accessModeMenu(_ selectedAccessMode: AgentHostAccessMode) -> some View {
        Button {
            isAccessPickerPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: selectedAccessMode.composerIcon)
                    .font(.system(size: 13))
                Text(selectedAccessMode.composerTitle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.42))
            }
            .font(.system(size: 14))
            .foregroundStyle(
                selectedAccessMode == .full
                    ? Color.orange
                    : Color.primary.opacity(0.82)
            )
            .padding(.horizontal, 8)
            .frame(height: 32)
        }
        .buttonStyle(
            RoundedInteractionButtonStyle(
                cornerRadius: 9,
                isSelected: isAccessPickerPresented
            )
        )
        .fixedSize()
        .help(selectedAccessMode.composerDescription)
        .accessibilityLabel(L10n.format("chat.access_help", selectedAccessMode.composerTitle))
        .accessibilityIdentifier("session-access-mode")
        .popover(isPresented: $isAccessPickerPresented, arrowEdge: .top) {
            accessModePickerContent(selectedAccessMode)
        }
    }

    private func accessModePickerContent(
        _ selectedAccessMode: AgentHostAccessMode
    ) -> some View {
        VStack(spacing: 2) {
            ForEach(AgentHostAccessMode.workChoices) { accessMode in
                Button {
                    onSelectAccessMode(accessMode)
                    isAccessPickerPresented = false
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: accessMode.composerIcon)
                            .frame(width: 16)
                        Text(accessMode.composerTitle)
                        Spacer(minLength: 8)
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .opacity(accessMode == selectedAccessMode ? 1 : 0)
                            .frame(width: 14)
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(
                        accessMode == .full
                            ? Color.orange
                            : Color.primary.opacity(0.84)
                    )
                    .padding(.horizontal, 9)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                }
                .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: 7))
                .help(accessMode.composerDescription)
            }
        }
        .padding(5)
        .frame(width: 184)
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        switch primaryAction {
        case .none:
            primaryButton(
                icon: "arrow.up",
                accessibilityLabel: L10n.string("chat.send"),
                isActive: false,
                action: submitPrompt
            )
                .disabled(true)
                .accessibilityIdentifier("send-session")
        case .send:
            primaryButton(
                icon: "arrow.up",
                accessibilityLabel: L10n.string("chat.send"),
                isActive: canSend,
                action: submitPrompt
            )
                .disabled(!canSend)
                .help(isExecuting ? runningMessageBehavior.title : L10n.string("chat.send"))
                .accessibilityIdentifier("send-session")
        case .stop:
            primaryButton(
                icon: "stop.fill",
                accessibilityLabel: L10n.string("chat.stop"),
                isActive: true,
                action: onStop
            )
                .accessibilityIdentifier("stop-session")
        }
    }

    private var primaryAction: SessionComposerPrimaryAction {
        SessionComposerState.primaryAction(
            draft: SessionComposerState.submissionText(
                draft: draft,
                selectedCommand: selectedSlashCommand
            ),
            hasAttachments: !imageAttachments.isEmpty,
            isExecuting: isExecuting
        )
    }

    private func primaryButton(
        icon: String,
        accessibilityLabel: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: icon == "stop.fill" ? 10 : 15, weight: .medium))
                .foregroundStyle(
                    isActive ? AppPalette.raisedSurface : Color.secondary.opacity(0.9)
                )
                .frame(width: 34, height: 34)
                .background(
                    Circle().fill(
                        isActive ? Color.primary.opacity(0.92) : Color.primary.opacity(0.16)
                    )
                )
        }
        .buttonStyle(RoundedInteractionButtonStyle(cornerRadius: 17))
        .accessibilityLabel(accessibilityLabel)
    }

    private var composerBorderColor: Color {
        Color.primary.opacity(
            SessionComposerState.borderOpacity(isHovering: isComposerHovering)
        )
    }

    private var composerBorderWidth: CGFloat {
        SessionComposerState.borderWidth
    }
}

struct SessionActivityPanel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let plan: [AgentHostACPPlanEntry]
    let statuses: [String: String]
    let widgets: [String: AgentHostExtensionWidget]
    @Binding var isExpanded: Bool

    var body: some View {
        let activity = SessionActivityPresentation(plan: plan, statuses: statuses, widgets: widgets)
        let expanded = isExpanded && activity.canExpand
        if activity.hasContent {
            VStack(spacing: 0) {
                if activity.canExpand {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        header(activity, expanded: expanded)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.string(expanded ? "chat.activity.collapse" : "chat.activity.expand"))
                    .accessibilityValue(activity.summary)
                    .accessibilityIdentifier("session-activity-toggle")
                } else {
                    header(activity, expanded: false)
                }

                if expanded {
                    Divider().padding(.horizontal, 12)
                    ViewThatFits(in: .vertical) {
                        details(activity).padding(12)
                            .fixedSize(horizontal: false, vertical: true)
                        ScrollView(.vertical) {
                            details(activity)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxHeight: 220)
                    .accessibilityIdentifier("session-activity-details")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.primary.opacity(0.035))
            .adaptiveCornerRadius(expanded ? 12 : 14)
            .frame(maxWidth: expanded ? 440 : 320)
            .accessibilityIdentifier("session-activity-panel")
        }
    }

    private func header(_ activity: SessionActivityPresentation, expanded: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "list.bullet")
                .foregroundStyle(.secondary)
            Text(verbatim: expanded ? L10n.string("chat.activity.title") : activity.summary)
                .font(.system(size: 12, weight: expanded ? .medium : .regular))
                .lineLimit(1)
                .frame(maxWidth: activity.canExpand ? .infinity : nil, alignment: .leading)
            if !plan.isEmpty {
                Text("\(plan.filter { $0.status == .completed }.count)/\(plan.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if activity.items.count > 1 {
                Text("\(activity.items.count)").foregroundStyle(.secondary)
            }
            if activity.canExpand {
                Image(systemName: expanded ? "chevron.down" : "chevron.up")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .contentShape(Rectangle())
        .help(activity.summary)
    }

    private func details(_ activity: SessionActivityPresentation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !plan.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.string("chat.session_plan"))
                        .font(.system(size: 12, weight: .semibold))
                    ForEach(plan.indices, id: \.self) { index in
                        let entry = plan[index]
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: iconName(for: entry.status))
                                .foregroundStyle(iconColor(for: entry.status))
                            Text(entry.content)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 12))
                    }
                }
            }
            ForEach(activity.items) { item in
                if item.id != activity.items.first?.id || !plan.isEmpty { Divider() }
                VStack(alignment: .leading, spacing: 4) {
                    if let status = item.status {
                        Text(verbatim: status)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !item.lines.isEmpty {
                        Text(verbatim: item.lines.joined(separator: "\n"))
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(item.id)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(item.id)
                .accessibilityValue(item.text)
            }
        }
    }

    private func iconName(for status: AgentHostACPPlanStatus) -> String {
        switch status {
        case .pending: "circle"
        case .inProgress: "arrow.triangle.2.circlepath"
        case .completed: "checkmark.circle.fill"
        }
    }

    private func iconColor(for status: AgentHostACPPlanStatus) -> Color {
        switch status {
        case .pending: Color.secondary
        case .inProgress: Color.accentColor
        case .completed: Color.green
        }
    }
}

private struct ContextUsageIndicator: View {
    let usage: AgentHostContextUsage?
    let cost: AgentHostACPSessionCost?
    var responseModel: String?
    var canCompact = false
    var onCompact: ((String?) -> Void)?
    @State private var isContextUsagePresented = false

    private var presentation: ContextUsagePresentation? {
        usage.map(ContextUsagePresentation.init)
    }

    var body: some View {
        Button {
            isContextUsagePresented.toggle()
        } label: {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.12), lineWidth: 3)

                if let presentation {
                    Circle()
                        .trim(from: 0, to: presentation.progress)
                        .stroke(
                            Color.primary.opacity(0.58),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 17, height: 17)
            .frame(width: 28, height: 32)
        }
        .buttonStyle(
            RoundedInteractionButtonStyle(
                cornerRadius: 9,
                isSelected: isContextUsagePresented
            )
        )
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("context-usage-indicator")
        .onHover { if $0 { isContextUsagePresented = true } }
        .popover(isPresented: $isContextUsagePresented, arrowEdge: .top) {
            ContextUsagePopover(presentation: presentation, cost: cost, responseModel: responseModel,
                                canCompact: canCompact, onCompact: onCompact.map { action in
                { instructions in
                    isContextUsagePresented = false
                    action(instructions)
                }
            })
        }
    }

    private var accessibilityLabel: String {
        [
            presentation?.accessibilityLabel ?? L10n.string("context.recalculating"),
            costText.map { "\(L10n.string("chat.session_cost")): \($0)" }
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }

    private var costText: String? {
        guard let cost else { return nil }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.locale = L10n.currentLanguage.locale
        formatter.currencyCode = cost.currency.uppercased()
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 6
        return formatter.string(from: NSNumber(value: cost.amount))
            ?? "\(cost.amount) \(cost.currency.uppercased())"
    }
}

private struct ComposerImagePreview: View {
    @Environment(\.dismiss) private var dismiss

    let data: Data

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.88)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { dismiss() }

            Group {
                if let image = NSImage(data: data) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.white.opacity(0.7))
                }
            }
            .padding(36)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel(L10n.string("chat.image.preview"))

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.black.opacity(0.55), in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help(L10n.string("common.done"))
            .accessibilityLabel(L10n.string("common.done"))
            .padding(16)
        }
        .frame(
            minWidth: 560,
            idealWidth: 800,
            maxWidth: 1_000,
            minHeight: 420,
            idealHeight: 600,
            maxHeight: 800
        )
        .accessibilityIdentifier("image-attachment-preview")
    }
}

private struct ModelProviderIcon: View {
    let model: PiModelOption

    var body: some View {
        Image(model.providerIconAssetName)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(Color.primary)
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

private struct ComposerSurfaceMarker: NSViewRepresentable {
    func makeNSView(context: Context) -> ComposerSurfaceView {
        ComposerSurfaceView()
    }

    func updateNSView(_ nsView: ComposerSurfaceView, context: Context) {}
}

private struct GrowingTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let leadingExclusionWidth: CGFloat
    let focusRequest: Int
    let onEditorCommand: (SessionComposerEditorCommand) -> Bool
    let onPasteboard: (NSPasteboard) -> Bool
    let onCompositionChange: (Bool) -> Void
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = ComposerTextView(frame: NSRect(
            x: 0,
            y: 0,
            width: 1,
            height: SessionComposerState.minimumEditorHeight
        ))
        textView.delegate = context.coordinator
        textView.string = text
        textView.font = .systemFont(ofSize: 15)
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: SessionComposerState.minimumEditorHeight)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        let coordinator = context.coordinator
        textView.onPasteboard = { [weak coordinator] pasteboard in
            coordinator?.parent.onPasteboard(pasteboard) == true
        }
        textView.onMarkedTextChange = { [weak coordinator] isComposing in
            coordinator?.parent.onCompositionChange(isComposing)
        }

        scrollView.documentView = textView
        context.coordinator.updateExclusionPath(in: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }

        if !textView.hasMarkedText(), textView.string != text {
            textView.string = text
            textView.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        }

        context.coordinator.updateExclusionPath(in: textView)

        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }

        DispatchQueue.main.async {
            context.coordinator.updateLayout(in: scrollView)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GrowingTextEditor
        var lastFocusRequest = 0

        init(parent: GrowingTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard
                let textView = notification.object as? NSTextView,
                let scrollView = textView.enclosingScrollView
            else { return }

            parent.text = textView.string
            parent.onCompositionChange(textView.hasMarkedText())
            updateLayout(in: scrollView)
            textView.scrollRangeToVisible(textView.selectedRange())
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.onCompositionChange(false)
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                guard !textView.hasMarkedText() else { return false }
                if parent.onEditorCommand(.selectPreviousSuggestion) { return true }
                guard SessionComposerState.shouldNavigatePromptHistory(
                    .previous,
                    in: textView.string,
                    selection: textView.selectedRange(),
                    hasMarkedText: textView.hasMarkedText()
                ) else { return false }
                return parent.onEditorCommand(.recallPreviousPrompt)
            case #selector(NSResponder.moveDown(_:)):
                guard !textView.hasMarkedText() else { return false }
                if parent.onEditorCommand(.selectNextSuggestion) { return true }
                guard SessionComposerState.shouldNavigatePromptHistory(
                    .next,
                    in: textView.string,
                    selection: textView.selectedRange(),
                    hasMarkedText: textView.hasMarkedText()
                ) else { return false }
                return parent.onEditorCommand(.recallNextPrompt)
            case #selector(NSResponder.cancelOperation(_:)):
                guard !textView.hasMarkedText() else { return false }
                return parent.onEditorCommand(.dismissSuggestions)
            case #selector(NSResponder.deleteBackward(_:)):
                let selection = textView.selectedRange()
                guard selection.location == 0, selection.length == 0 else { return false }
                return parent.onEditorCommand(.deleteSelectedCommand)
            case #selector(NSResponder.insertNewline(_:)):
                break
            default:
                return false
            }

            let action = SessionComposerState.returnKeyAction(
                isShiftPressed: NSApp.currentEvent?.modifierFlags.contains(.shift) == true,
                hasMarkedText: textView.hasMarkedText()
            )

            switch action {
            case .submit:
                if parent.onEditorCommand(.confirmSuggestion) { return true }
                parent.onSubmit()
                return true
            case .insertNewline:
                textView.insertText("\n", replacementRange: textView.selectedRange())
                return true
            case .deferToInputMethod:
                return false
            }
        }

        func updateExclusionPath(in textView: NSTextView) {
            guard
                let textContainer = textView.textContainer,
                let layoutManager = textView.layoutManager,
                let font = textView.font
            else { return }

            let rect = SessionComposerState.slashTokenExclusionRect(
                tokenWidth: parent.leadingExclusionWidth,
                lineHeight: layoutManager.defaultLineHeight(for: font)
            )
            let currentRect = textContainer.exclusionPaths.first?.bounds ?? .zero
            guard currentRect != rect else { return }
            textContainer.exclusionPaths = rect.isEmpty ? [] : [NSBezierPath(rect: rect)]
        }

        func updateLayout(in scrollView: NSScrollView) {
            guard
                let textView = scrollView.documentView as? NSTextView,
                let textContainer = textView.textContainer,
                let layoutManager = textView.layoutManager
            else { return }

            let availableWidth = max(scrollView.contentSize.width, 1)
            textContainer.containerSize = NSSize(
                width: availableWidth,
                height: CGFloat.greatestFiniteMagnitude
            )
            textView.setFrameSize(NSSize(width: availableWidth, height: max(parent.height, 1)))
            layoutManager.ensureLayout(for: textContainer)

            let contentHeight = ceil(
                layoutManager.usedRect(for: textContainer).height
                    + textView.textContainerInset.height * 2
            )
            let targetHeight = SessionComposerState.editorHeight(for: contentHeight)
            let documentHeight = max(targetHeight, contentHeight)

            textView.setFrameSize(NSSize(width: availableWidth, height: documentHeight))
            scrollView.hasVerticalScroller = SessionComposerState.editorShouldScroll(
                contentHeight: contentHeight
            )

            if abs(parent.height - targetHeight) > 0.5 {
                DispatchQueue.main.async {
                    self.parent.height = targetHeight
                }
            }
        }
    }
}

private struct SessionSuggestion: Identifiable {
    let id = UUID()
    let icon: String
    let title: String
    let prompt: String
    let color: Color

    static var defaults: [SessionSuggestion] {
        [
            SessionSuggestion(
                icon: "binoculars",
                title: L10n.string("chat.suggestion.explore.title"),
                prompt: L10n.string("chat.suggestion.explore.prompt"),
                color: .blue
            ),
            SessionSuggestion(
                icon: "hammer",
                title: L10n.string("chat.suggestion.build.title"),
                prompt: L10n.string("chat.suggestion.build.prompt"),
                color: .purple
            ),
            SessionSuggestion(
                icon: "arrow.triangle.2.circlepath",
                title: L10n.string("chat.suggestion.review.title"),
                prompt: L10n.string("chat.suggestion.review.prompt"),
                color: .green
            ),
            SessionSuggestion(
                icon: "ladybug",
                title: L10n.string("chat.suggestion.fix.title"),
                prompt: L10n.string("chat.suggestion.fix.prompt"),
                color: .orange
            )
        ]
    }
}

private struct SessionSuggestionCard: View {
    let suggestion: SessionSuggestion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: suggestion.icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(suggestion.color)

            Spacer(minLength: 0)

            Text(suggestion.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.88))
                .multilineTextAlignment(.leading)
                .lineLimit(3)
        }
        .padding(16)
        .frame(height: 104)
        .frame(maxWidth: .infinity, alignment: .leading)
        .containerShape(
            RoundedRectangle(cornerRadius: AppCornerRadius.card, style: .continuous)
        )
        .background(AppPalette.translucentSurface)
        .adaptiveCornerRadius(AppCornerRadius.card)
        .overlay(
            adaptiveRoundedShape(cornerRadius: AppCornerRadius.card)
                .stroke(Color.primary.opacity(0.11), lineWidth: 0.5)
        )
        .contentShape(adaptiveRoundedShape(cornerRadius: AppCornerRadius.card))
    }
}

private struct GitBranchIcon: View {
    var body: some View {
        GitBranchIconShape()
            .stroke(
                Color.primary,
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

private struct GitBranchIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let scaleX = rect.width / 16
        let scaleY = rect.height / 16
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: x * scaleX, y: y * scaleY)
        }

        var path = Path()
        path.addEllipse(
            in: CGRect(x: 2.5 * scaleX, y: scaleY, width: 3 * scaleX, height: 3 * scaleY)
        )
        path.addEllipse(
            in: CGRect(
                x: 10.5 * scaleX,
                y: 3.5 * scaleY,
                width: 3 * scaleX,
                height: 3 * scaleY
            )
        )
        path.addEllipse(
            in: CGRect(x: 2.5 * scaleX, y: 12 * scaleY, width: 3 * scaleX, height: 3 * scaleY)
        )
        path.move(to: point(4, 4))
        path.addLine(to: point(4, 12))
        path.move(to: point(12, 6.5))
        path.addCurve(
            to: point(5.5, 13.5),
            control1: point(12, 10.5),
            control2: point(9.5, 13.5)
        )
        return path
    }
}

private let assistantMarkdownTheme = Theme.gitHub
    .text {
        ForegroundColor(.primary)
        BackgroundColor(nil)
        FontSize(14)
    }
    .code {
        FontFamilyVariant(.monospaced)
        FontSize(.em(0.85))
        BackgroundColor(Color.primary.opacity(0.07))
    }
    .codeBlock { configuration in
        // macOS 14+ gets a native diagram; everything else — Ventura, parse
        // failures, oversized sources — keeps the plain code block.
        if #available(macOS 14, *),
           let diagram = MermaidDiagramFactory.makeBlock(
               language: configuration.language,
               source: configuration.content
           ) {
            diagram.markdownMargin(top: 0, bottom: 16)
        } else {
            assistantCodeBlock(configuration)
        }
    }
    .table { configuration in
        configuration.label
            .fixedSize(horizontal: false, vertical: true)
            .markdownTableBorderStyle(
                .init(color: Color.primary.opacity(0.10))
            )
            .markdownTableBackgroundStyle(
                .alternatingRows(
                    Color.primary.opacity(0.055),
                    Color.primary.opacity(0.025),
                    header: Color.primary.opacity(0.075)
                )
            )
            .markdownMargin(top: 0, bottom: 16)
    }
    .thematicBreak {
        Color.primary.opacity(0.12)
            .frame(height: 1)
            .markdownMargin(top: 14, bottom: 14)
    }

/// The GitHub theme's default code block, reproduced because overriding
/// `.codeBlock` for Mermaid replaces it wholesale. Colors match MarkdownUI's
/// GitHub palette (its own helpers are fileprivate).
private let assistantCodeBlockBackground = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? NSColor(srgbRed: 0x25 / 255, green: 0x26 / 255, blue: 0x2A / 255, alpha: 1)
        : NSColor(srgbRed: 0xF7 / 255, green: 0xF7 / 255, blue: 0xF9 / 255, alpha: 1)
})

@ViewBuilder
private func assistantCodeBlock(_ configuration: CodeBlockConfiguration) -> some View {
    ScrollView(.horizontal) {
        configuration.label
            .fixedSize(horizontal: false, vertical: true)
            .relativeLineSpacing(.em(0.225))
            .markdownTextStyle {
                FontFamilyVariant(.monospaced)
                FontSize(.em(0.85))
            }
            .padding(16)
    }
    .background(assistantCodeBlockBackground)
    .clipShape(RoundedRectangle(cornerRadius: 6))
    // Belt and braces: the text-selection layer can size to the unwrapped line
    // width. In the reported transcript it escaped the card and painted over
    // the gutter, so clip at the card's bounds as well as its rounded shape.
    .clipped()
    .markdownMargin(top: 0, bottom: 16)
}

private struct ChatMessageRow: View, Equatable {
    @Environment(\.transcriptToolExpansion) private var expansionState
    @Environment(\.transcriptMessagePresentation) private var snapshotSource

    static func == (lhs: Self, rhs: Self) -> Bool {
        // An executing row owns mutable presentation state. Equality is only a
        // reuse boundary for static rows, never a gate on live/terminal delivery.
        if lhs.message.isStreaming || rhs.message.isStreaming { return false }
        return lhs.message == rhs.message
            && lhs.loadedToolOutputs == rhs.loadedToolOutputs
            && lhs.loadingToolOutputIDs == rhs.loadingToolOutputIDs
            && lhs.canRetryCompaction == rhs.canRetryCompaction
    }

    let message: PiChatMessage
    let loadedToolOutputs: [String: String]
    let loadingToolOutputIDs: Set<String>
    let onLoadToolOutput: (SessionToolRecord) -> Void
    var canRetryCompaction = false
    var onRetryCompaction: (() -> Void)?
    let onResolve: (AgentHostApprovalRequest, AgentHostApprovalDecision) -> Void

    @State private var isMessageCopied = false
    @State private var isAssistantMetadataHovered = false
    @State private var isUserMetadataHovered = false
    @State private var isCopyButtonHovered = false
    @State private var copyFeedbackResetTask: Task<Void, Never>?
    @State private var previewedMessageImage: PiChatImageAttachment?

    var body: some View {
        switch message.role {
        case .user:
            HStack(alignment: .top) {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 7) {
                    if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(message.text)
                                .font(.system(size: 14))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(AppPalette.translucentSurface)
                                .adaptiveCornerRadius(14)
                                .shadow(color: AppPalette.subtleShadow, radius: 4, y: 1)

                            if message.hasCopyableText {
                                userMetadata
                            }
                        }
                        .onHover { hovering in
                            isUserMetadataHovered = hovering
                            if !hovering {
                                isCopyButtonHovered = false
                            }
                        }
                    }

                    if !message.imageAttachments.isEmpty {
                        sentImageAttachments
                    }

                    ForEach(message.usedSkills) { skill in
                        SkillUsageRow(skill: skill)
                    }
                }
            }
            .sheet(item: $previewedMessageImage) { image in
                ComposerImagePreview(data: image.data)
            }
        case .assistant:
            let blocks = assistantBlocks
            let anchorID = AssistantTranscriptPresentation.metadataAnchorID(in: blocks)
            HStack(alignment: .top) {
                assistantTimeline(blocks, metadataAnchorID: anchorID)
                Spacer(minLength: 60)
            }
        case .tool:
            let blocks = assistantBlocks
            let anchorID = AssistantTranscriptPresentation.metadataAnchorID(in: blocks)
            VStack(alignment: .leading, spacing: 11) {
                ForEach(blocks) { block in
                    assistantBlock(block, metadataAnchorID: anchorID)
                }
            }
        case .system:
            if let compaction = message.compaction {
                CompactionRecordView(compaction: compaction,
                    onRetry: canRetryCompaction ? onRetryCompaction : nil)
            } else {
                Text(message.text)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.primary.opacity(0.5))
            }
        }
    }

    private var sentImageAttachments: some View {
        HStack(spacing: 8) {
            ForEach(message.imageAttachments) { image in
                Button {
                    previewedMessageImage = image
                } label: {
                    Group {
                        if let preview = MessageImageThumbnailCache.image(
                            for: image,
                            maxPixelSize: sentImageThumbnailPixelSize
                        ) {
                            Image(nsImage: preview)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image(systemName: "photo")
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .frame(
                        width: sentImageThumbnailSize.width,
                        height: sentImageThumbnailSize.height
                    )
                    .background(Color.primary.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .help(L10n.string("chat.image.preview"))
                .accessibilityLabel(L10n.string("chat.image.preview"))
                .accessibilityIdentifier("message-image-\(image.id)")
            }
        }
        .frame(maxWidth: 360, alignment: .trailing)
    }

    private var sentImageThumbnailSize: CGSize {
        message.imageAttachments.count == 1
            ? CGSize(width: 180, height: 112)
            : CGSize(width: 64, height: 64)
    }

    /// Retina-sized decode target; the cache stores only this downsample.
    private var sentImageThumbnailPixelSize: Int {
        let size = sentImageThumbnailSize
        return Int(max(size.width, size.height) * 2)
    }

    private var currentMessageForActions: PiChatMessage {
        guard let current = snapshotSource?.message, current.id == message.id else { return message }
        return current
    }

    private func assistantTimeline(
        _ blocks: [AssistantTranscriptBlock],
        metadataAnchorID: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 11) {
                ForEach(blocks) { block in
                    assistantBlock(block, metadataAnchorID: metadataAnchorID)
                }
                if blocks.isEmpty, message.isStreaming {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
        .onDisappear {
            copyFeedbackResetTask?.cancel()
        }
    }

    /// Resolved once per body pass. Group identity is applied here so `ForEach`
    /// keeps stable keys across merges; metadata is derived from the same array
    /// instead of re-running the block scan for every row.
    private var assistantBlocks: [AssistantTranscriptBlock] {
        AssistantTranscriptPresentation.blocks(from: message.parts).map { block in
            guard case .tools(let group) = block,
                  let identity = expansionState?.groupIdentity(for: group.tools) else { return block }
            return .tools(AssistantToolGroup(id: identity, tools: group.tools))
        }
    }

    private var assistantMetadata: some View {
        HStack(spacing: 8) {
            Button(action: copyMessage) {
                Image(systemName: MessageCopyFeedback.iconName(isCopied: isMessageCopied))
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 24, height: 22)
                    .background(
                        adaptiveRoundedShape(cornerRadius: 7)
                            .fill(Color.primary.opacity(isCopyButtonHovered ? 0.08 : 0))
                    )
                    .shadow(
                        color: isCopyButtonHovered ? AppPalette.subtleShadow : Color.clear,
                        radius: 4,
                        y: 1
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.secondary)
            .help(copyMessageLabel)
            .accessibilityLabel(copyMessageLabel)
            .onHover { isCopyButtonHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isCopyButtonHovered)

            if let timestamp = message.timestamp {
                Text(timestamp, style: .time)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .monospacedDigit()
            }

            Spacer(minLength: 8)
        }
        .opacity(isAssistantMetadataHovered ? 1 : 0)
        .allowsHitTesting(isAssistantMetadataHovered)
        .accessibilityHidden(!isAssistantMetadataHovered)
    }

    private var userMetadata: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 8)

            Button(action: copyMessage) {
                Image(systemName: MessageCopyFeedback.iconName(isCopied: isMessageCopied))
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 24, height: 22)
                    .background(
                        adaptiveRoundedShape(cornerRadius: 7)
                            .fill(Color.primary.opacity(isCopyButtonHovered ? 0.08 : 0))
                    )
                    .shadow(
                        color: isCopyButtonHovered ? AppPalette.subtleShadow : Color.clear,
                        radius: 4,
                        y: 1
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.secondary)
            .help(copyMessageLabel)
            .accessibilityLabel(copyMessageLabel)
            .onHover { isCopyButtonHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isCopyButtonHovered)

            if let timestamp = message.timestamp {
                Text(timestamp, style: .time)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .monospacedDigit()
            }
        }
        .opacity(isUserMetadataHovered ? 1 : 0)
        .allowsHitTesting(isUserMetadataHovered)
        .accessibilityHidden(!isUserMetadataHovered)
    }

    private var copyMessageLabel: String {
        if isMessageCopied {
            return L10n.string("chat.message.copied")
        }
        return L10n.string("chat.message.copy")
    }

    private func copyMessage() {
        guard MessageClipboard.copy(currentMessageForActions.copyableText) else { return }
        copyFeedbackResetTask?.cancel()
        withAnimation(.easeOut(duration: 0.12)) {
            isMessageCopied = true
        }
        copyFeedbackResetTask = Task { @MainActor in
            do {
                try await Task.sleep(
                    nanoseconds: MessageCopyFeedback.resetDelayNanoseconds
                )
            } catch {
                return
            }
            withAnimation(.easeOut(duration: 0.12)) {
                isMessageCopied = false
            }
        }
    }

    @ViewBuilder
    private func assistantBlock(
        _ block: AssistantTranscriptBlock,
        metadataAnchorID: String?
    ) -> some View {
        switch block {
        case .text(let id, let text):
            VStack(alignment: .leading, spacing: 4) {
                AssistantMarkdownView(text: text, isStreaming: message.isStreaming, blockID: id, messageID: message.id)
                    .markdownTheme(assistantMarkdownTheme)
                    .textSelection(.enabled)
                if id == metadataAnchorID {
                    assistantMetadata
                }
            }
            .padding(.leading, 6)
            .contentShape(Rectangle())
            .onHover { hovering in
                guard id == metadataAnchorID else { return }
                isAssistantMetadataHovered = hovering
                if !hovering {
                    isCopyButtonHovered = false
                }
            }
        case .thinking(let thinking):
            AssistantThinkingView(thinking: thinking)
        case .image(let id, let mimeType, let data):
            if let data,
               let preview = MessageImageThumbnailCache.image(
                   for: PiChatImageAttachment(id: id, mimeType: mimeType, data: data),
                   maxPixelSize: 1040
               ) {
                Image(nsImage: preview)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 520, maxHeight: 360, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
                    )
                    .accessibilityLabel(L10n.format("chat.image_attachment", mimeType))
            } else {
                Label(L10n.format("chat.image_attachment", mimeType), systemImage: "photo")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)
            }
        case .tools(let group):
            AssistantToolGroupView(
                group: group,
                loadedToolOutputs: loadedToolOutputs,
                loadingToolOutputIDs: loadingToolOutputIDs,
                onLoadToolOutput: onLoadToolOutput,
                onResolve: onResolve
            )
        }
    }
}

private struct SkillUsageRow: View {
    let skill: SessionSkillRecord

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.text")
                .font(.system(size: 11.5, weight: .medium))

            Text(L10n.format("chat.skill.used", skill.name))
                .lineLimit(1)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Color.primary.opacity(0.5))
        .accessibilityElement(children: .combine)
    }
}

private struct AssistantThinkingView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    let thinking: SessionThinkingRecord

    @State private var isExpanded: Bool
    @State private var isHeaderHovered = false
    @StateObject private var reveal = ThinkingRevealPresentation()

    init(thinking: SessionThinkingRecord) {
        self.thinking = thinking
        _isExpanded = State(initialValue: thinking.state == .running)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggleExpansion) {
                HStack(spacing: 8) {
                    statusIcon

                    Text(L10n.string("chat.thinking.title"))
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.62))

                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.36))
                        .rotationEffect(.degrees(isExpanded ? 0 : -90))
                        .animation(
                            accessibilityReduceMotion ? nil : .easeOut(duration: 0.16),
                            value: isExpanded
                        )
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(isHeaderHovered ? 0.045 : 0))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHeaderHovered = $0 }
            .accessibilityLabel(L10n.string("chat.thinking.title"))
            .accessibilityValue(
                thinking.state == .running
                    ? L10n.string("chat.thinking.running")
                    : ""
            )
            .accessibilityHint(
                L10n.string(
                    isExpanded
                        ? "chat.thinking.collapse"
                        : "chat.thinking.expand"
                )
            )

            if isExpanded,
               !thinking.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(reveal.displayed)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.primary.opacity(0.62))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.primary.opacity(0.045))
                    )
                    .padding(.top, 7)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: updateReveal)
        .onChange(of: thinking.text) { _ in updateReveal() }
        .onChange(of: thinking.state) { _ in updateReveal() }
        .onChange(of: isExpanded) { _ in updateReveal() }
        .onDisappear { reveal.cancel() }
    }

    private func updateReveal() {
        guard isExpanded else {
            reveal.cancel()
            return
        }
        reveal.update(text: thinking.text, isStreaming: thinking.state == .running)
    }

    @ViewBuilder
    private var statusIcon: some View {
        if thinking.state == .running {
            StatusSpinner()
        } else {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.32))
                .frame(width: 16, height: 16)
        }
    }

    /// Reasoning arrives as light markdown (`**step**`, inline code, links).
    /// Inline-only parsing keeps the paragraph structure while rendering the
    /// emphasis markers instead of showing them literally.

    private func toggleExpansion() {
        isExpanded.toggle()
    }
}

private struct AssistantToolGroupView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.transcriptToolExpansion) private var expansionState

    let group: AssistantToolGroup
    let loadedToolOutputs: [String: String]
    let loadingToolOutputIDs: Set<String>
    let onLoadToolOutput: (SessionToolRecord) -> Void
    let onResolve: (AgentHostApprovalRequest, AgentHostApprovalDecision) -> Void

    @State private var manualExpansion: Bool?
    @State private var isHeaderHovered = false
    @FocusState private var isHeaderFocused: Bool

    init(
        group: AssistantToolGroup,
        loadedToolOutputs: [String: String],
        loadingToolOutputIDs: Set<String>,
        onLoadToolOutput: @escaping (SessionToolRecord) -> Void,
        onResolve: @escaping (AgentHostApprovalRequest, AgentHostApprovalDecision) -> Void
    ) {
        self.group = group
        self.loadedToolOutputs = loadedToolOutputs
        self.loadingToolOutputIDs = loadingToolOutputIDs
        self.onLoadToolOutput = onLoadToolOutput
        self.onResolve = onResolve
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard canToggleExpansion else { return }
                let next = !isExpanded
                manualExpansion = next
                expansionState?.set(next, for: group.tools)
            } label: {
                HStack(spacing: 8) {
                    statusIcon

                    Text(statusText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.58))

                    if canToggleExpansion {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.36))
                            .rotationEffect(.degrees(isExpanded ? 0 : -90))
                            .animation(
                                accessibilityReduceMotion ? nil : .easeOut(duration: 0.14),
                                value: isExpanded
                            )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(
                            Color.primary.opacity(
                                isHeaderHovered || isHeaderFocused ? 0.045 : 0
                            )
                        )
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($isHeaderFocused)
            .onHover { isHeaderHovered = $0 }
            .accessibilityLabel(statusText)
            .accessibilityHint(
                canToggleExpansion
                    ? L10n.string(isExpanded ? "chat.steps.collapse" : "chat.steps.expand")
                    : ""
            )

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(group.tools) { tool in
                        AssistantToolStepRow(
                            tool: tool,
                            loadedOutput: loadedToolOutputs[tool.id],
                            isLoadingFullOutput: loadingToolOutputIDs.contains(tool.id),
                            onLoadFullOutput: { onLoadToolOutput(tool) },
                            onResolve: onResolve
                        )
                        .id("tool:\(tool.id)")
                        .background {
                            GeometryReader { part in
                                Color.clear.preference(key: TranscriptPartFramesPreferenceKey.self,
                                    value: ["tool:\(tool.id)": part.frame(in: .named(TranscriptLayout.documentCoordinateSpace))])
                            }
                        }
                    }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.1))
                        .frame(width: 1)
                }
                .padding(.leading, 13)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var isExpanded: Bool {
        group.status.isExpanded(manualSelection: expansionState?.selection(for: group.tools) ?? manualExpansion)
    }

    private var canToggleExpansion: Bool {
        group.status != .approvalRequired
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch group.status {
        case .running:
            StatusSpinner()
        case .approvalRequired:
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.orange)
                .frame(width: 16, height: 16)
        case .failed, .completed:
            Image(systemName: "checkmark.circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.32))
                .frame(width: 16, height: 16)
        case .cancelled:
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color.primary.opacity(0.32))
                .frame(width: 16, height: 16)
        }
    }

    private var statusText: String {
        switch group.status {
        case .running(let completed, let total):
            return L10n.format("chat.steps.running", completed, total)
        case .approvalRequired:
            return L10n.string("chat.steps.approval_required")
        case .failed(let total, _):
            return L10n.format("chat.steps.completed", total)
        case .completed(let total):
            return L10n.format("chat.steps.completed", total)
        case .cancelled(let total):
            return L10n.format("chat.steps.cancelled", total)
        }
    }
}

private struct AssistantToolStepRow: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.transcriptToolExpansion) private var expansionState

    let tool: SessionToolRecord
    let loadedOutput: String?
    let isLoadingFullOutput: Bool
    let onLoadFullOutput: () -> Void
    let onResolve: (AgentHostApprovalRequest, AgentHostApprovalDecision) -> Void

    @StateObject private var inputCache = ToolInputPresentationCache()
    @State private var isDetailExpanded: Bool?
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard hasDetails else { return }
                let next = !(expansionState?.detailSelection(for: tool.id) ?? isDetailExpanded ?? false)
                isDetailExpanded = next
                expansionState?.setDetail(next, for: tool.id)
                if next, tool.outputTruncated, loadedOutput == nil {
                    onLoadFullOutput()
                }
            } label: {
                HStack(spacing: 8) {
                    statusIcon

                    Text(presentation.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.68))

                    if !presentation.summary.isEmpty {
                        Text(presentation.summary)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.primary.opacity(0.38))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    if let edit = editPresentation {
                        let diff = edit.diffSummary
                        HStack(spacing: 4) {
                            Text("+\(diff.additions)")
                                .foregroundStyle(Color.green)
                            Text("−\(diff.deletions)")
                                .foregroundStyle(Color.red)
                        }
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .fixedSize()
                    } else if let lineCount = presentation.writtenLineCount {
                        Text("+\(lineCount)")
                            .foregroundStyle(Color.green)
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .fixedSize()
                    }

                    if hasDetails {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.28))
                            .rotationEffect(.degrees(showsDetails ? 90 : 0))
                            .animation(
                                accessibilityReduceMotion ? nil : .easeOut(duration: 0.14),
                                value: showsDetails
                            )
                    }

                    Spacer(minLength: 8)

                    if let duration = tool.durationText {
                        Text(duration)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color.secondary)
                    }
                    if showsExceptionalStatus {
                        Text(statusText)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(statusColor)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(isHovered || isFocused ? 0.04 : 0))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($isFocused)
            .onHover { isHovered = $0 }
            .accessibilityLabel("\(presentation.title), \(statusText)")
            .accessibilityHint(
                hasDetails
                    ? L10n.string(showsDetails ? "chat.steps.collapse" : "chat.steps.expand")
                    : ""
            )

            if showsDetails {
                VStack(alignment: .leading, spacing: 4) {
                    if let edit = editPresentation {
                        ForEach(edit.changes.indices, id: \.self) { index in
                            let change = edit.changes[index]
                            ToolDiffBlock(path: change.path, oldText: change.oldText, newText: change.newText, prepared: edit.diffs[index])
                        }
                    } else if tool.rawInput != nil || !tool.summary.isEmpty {
                        ToolDetailBlock(
                            title: nil,
                            text: presentation.formattedInput,
                            wrapping: presentation.isBash ? .enabled : .disabled
                        )
                    }
                    if hasOutputDetails {
                        ToolDetailBlock(
                            title: nil,
                            text: loadedOutput ?? outputForDisplay,
                            wrapping: presentation.isBash ? .toggleable : .disabled
                        )
                    }
                    if !tool.content.isEmpty {
                        ToolStructuredContentView(contents: tool.content)
                    }
                    if isLoadingFullOutput {
                        ProgressView()
                            .controlSize(.small)
                    }
                    if let approval = tool.approval {
                        InlineApprovalActions(approval: approval) { decision in
                            onResolve(approval, decision)
                        }
                    }
                }
                .padding(.leading, 7)
                .padding(.trailing, 4)
                .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            if showsDetails, tool.outputTruncated, loadedOutput == nil {
                onLoadFullOutput()
            }
        }
    }

    private var showsDetails: Bool {
        tool.state == .awaitingApproval
            || (expansionState?.detailSelection(for: tool.id) ?? isDetailExpanded ?? false)
    }

    private var hasDetails: Bool {
        !tool.summary.isEmpty || !tool.output.isEmpty || !tool.content.isEmpty
            || tool.rawInput != nil || tool.rawOutput != nil || tool.approval != nil
    }

    private var hasOutputDetails: Bool {
        !outputForDisplay.isEmpty || loadedOutput != nil
    }

    private var outputForDisplay: String {
        toolOutputForDisplay(output: tool.output, rawOutput: tool.rawOutput)
    }

    private var showsExceptionalStatus: Bool {
        tool.state == .awaitingApproval
    }

    private var statusIcon: some View {
        Image(systemName: presentation.iconName)
            .font(.system(size: 12))
            .foregroundStyle(statusColor)
            .frame(width: 14, height: 14)
    }

    private var statusText: String {
        switch tool.state {
        case .running:
            return L10n.string("chat.tool.running")
        case .awaitingApproval:
            return L10n.string("chat.tool.awaiting_approval")
        case .completed:
            return L10n.string(tool.isError == true ? "chat.tool.failed" : "chat.tool.completed")
        case .cancelled:
            return L10n.string("chat.tool.cancelled")
        }
    }

    private var statusColor: Color {
        if tool.state == .awaitingApproval { return .orange }
        if tool.isError == true { return .red }
        return Color.primary.opacity(0.34)
    }

    private var editPresentation: ToolEditPresentation? {
        inputCache.value(for: tool).edit
    }

    private var presentation: ToolCallPresentation {
        inputCache.value(for: tool).call
    }
}

private struct ToolStructuredContentView: View {
    let contents: [AgentHostACPToolCallContent]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(contents.indices, id: \.self) { index in
                contentView(contents[index])
            }
        }
    }

    @ViewBuilder
    private func contentView(_ content: AgentHostACPToolCallContent) -> some View {
        switch content {
        case .content(.text):
            EmptyView()
        case .content(.image(let mimeType, let data, let uri)):
            ToolImageBlock(mimeType: mimeType, data: data, uri: uri)
        case .content(.audio(let mimeType, _)):
            Label(
                "\(L10n.string("chat.tool.audio")) · \(mimeType)",
                systemImage: "waveform"
            )
            .font(.system(size: 12))
            .foregroundStyle(Color.secondary)
        case .content(
            .resourceLink(
                let name,
                let uri,
                let title,
                let description,
                let mimeType
            )
        ):
            ToolResourceLinkBlock(
                name: name,
                uri: uri,
                title: title,
                description: description,
                mimeType: mimeType
            )
        case .content(.resource(let uri, let mimeType, let text, let data)):
            if let text {
                ToolDetailBlock(title: uri, text: text)
            } else if let mimeType, mimeType.hasPrefix("image/") {
                ToolImageBlock(mimeType: mimeType, data: data, uri: uri)
            } else {
                Label(uri, systemImage: "doc")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)
                    .textSelection(.enabled)
            }
        case .content(.unsupported(let type)), .unsupported(let type):
            Label(
                "\(L10n.string("chat.tool.unsupported_content")): \(type)",
                systemImage: "questionmark.square.dashed"
            )
            .font(.system(size: 12))
            .foregroundStyle(Color.secondary)
        case .diff(let path, let oldText, let newText):
            ToolDiffBlock(path: path, oldText: oldText, newText: newText)
        case .terminal(let id):
            Label(
                "\(L10n.string("chat.tool.terminal_reference")): \(id)",
                systemImage: "terminal"
            )
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(Color.secondary)
            .textSelection(.enabled)
        }
    }
}

private struct ToolImageBlock: View {
    let mimeType: String
    let data: Data?
    let uri: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.string("chat.tool.image"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .textCase(.uppercase)

            if let data, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 520, maxHeight: 320, alignment: .leading)
                    .adaptiveCornerRadius(8)
                    .accessibilityIdentifier("tool-structured-image")
            } else {
                Label(uri ?? mimeType, systemImage: "photo")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)
            }
        }
    }
}

private struct ToolResourceLinkBlock: View {
    let name: String
    let uri: String
    let title: String?
    let description: String?
    let mimeType: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let url = URL(string: uri) {
                Link(destination: url) {
                    Label(title ?? name, systemImage: "link")
                }
            } else {
                Label(title ?? name, systemImage: "link")
            }

            if let description, !description.isEmpty {
                Text(description)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)
            }

            Text([mimeType, uri].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.secondary)
                .textSelection(.enabled)
        }
    }
}

private struct ToolDiffBlock: View {
    let path: String
    let oldText: String?
    let newText: String
    var prepared: ToolDiffPresentation?

    @StateObject private var diffCache = ToolDiffPresentationCache()
    @State private var isHovered = false

    var body: some View {
        let diff = prepared ?? diffCache.value(oldText: oldText, newText: newText)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text((path as NSString).lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                Text("+\(diff.additions)")
                    .foregroundStyle(Color.green)
                Text("−\(diff.deletions)")
                    .foregroundStyle(Color.red)
                Spacer(minLength: 4)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(newText, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.string("chat.tool.copy"))
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.035))

            Divider()
            GeometryReader { geometry in
                ScrollView([.horizontal, .vertical], showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(diff.lines.indices, id: \.self) { index in
                            let line = diff.lines[index]
                            let color: Color = line.kind == .removed ? .red : .green
                            HStack(alignment: .top, spacing: 0) {
                                Rectangle()
                                    .fill(line.kind == .context ? Color.clear : color)
                                    .frame(width: 3)
                                Text(line.kind == .context ? " " : line.kind == .removed ? "−" : "+")
                                    .foregroundStyle(color)
                                    .frame(width: 25)
                                Text(line.text.isEmpty ? " " : line.text)
                                    .textSelection(.enabled)
                                    .padding(.trailing, 12)
                            }
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(height: 19, alignment: .leading)
                            .frame(minWidth: geometry.size.width, alignment: .leading)
                            .background(line.kind == .context ? Color.clear : color.opacity(0.10))
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(height: min(300, CGFloat(max(1, diff.lines.count)) * 19))
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.65))
        .adaptiveCornerRadius(9)
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

struct ACPElicitationFormState {
    let request: AgentHostACPElicitationRequest
    var textValues: [String: String] = [:]
    var booleanValues: [String: Bool] = [:]
    var selectionValues: [String: Set<String>] = [:]

    init(request: AgentHostACPElicitationRequest) {
        self.request = request
        for (key, property) in request.schema.properties {
            switch property.type {
            case .string:
                if case .string(let value) = property.defaultValue {
                    textValues[key] = value
                } else {
                    textValues[key] = property.options.first?.value ?? ""
                }
            case .integer:
                if case .integer(let value) = property.defaultValue {
                    textValues[key] = String(value)
                } else {
                    textValues[key] = ""
                }
            case .number:
                if case .number(let value) = property.defaultValue {
                    textValues[key] = String(value)
                } else if case .integer(let value) = property.defaultValue {
                    textValues[key] = String(value)
                } else {
                    textValues[key] = ""
                }
            case .boolean:
                if case .boolean(let value) = property.defaultValue {
                    booleanValues[key] = value
                } else {
                    booleanValues[key] = false
                }
            case .array:
                if case .stringArray(let values) = property.defaultValue {
                    selectionValues[key] = Set(values)
                } else {
                    selectionValues[key] = []
                }
            }
        }
    }

    var content: [String: AgentHostACPElicitationValue]? {
        var result: [String: AgentHostACPElicitationValue] = [:]
        let required = Set(request.schema.required)
        for (key, property) in request.schema.properties {
            switch property.type {
            case .string:
                let value = textValues[key] ?? ""
                if required.contains(key) || !value.isEmpty {
                    guard isValidString(value, property: property) else { return nil }
                    result[key] = .string(value)
                }
            case .integer:
                let rawValue = textValues[key] ?? ""
                guard !rawValue.isEmpty || !required.contains(key) else { return nil }
                guard !rawValue.isEmpty else { continue }
                guard let value = Int(rawValue), isWithinBounds(Double(value), property: property) else {
                    return nil
                }
                result[key] = .integer(value)
            case .number:
                let rawValue = textValues[key] ?? ""
                guard !rawValue.isEmpty || !required.contains(key) else { return nil }
                guard !rawValue.isEmpty else { continue }
                guard let value = Double(rawValue), value.isFinite,
                      isWithinBounds(value, property: property) else {
                    return nil
                }
                result[key] = .number(value)
            case .boolean:
                result[key] = .boolean(booleanValues[key] ?? false)
            case .array:
                let values = selectionValues[key, default: []].sorted()
                if let minimum = property.minItems, values.count < minimum { return nil }
                if let maximum = property.maxItems, values.count > maximum { return nil }
                if required.contains(key) || !values.isEmpty {
                    result[key] = .stringArray(values)
                }
            }
        }
        return result
    }

    private func isWithinBounds(
        _ value: Double,
        property: AgentHostACPElicitationProperty
    ) -> Bool {
        if let minimum = property.minimum, value < minimum { return false }
        if let maximum = property.maximum, value > maximum { return false }
        return true
    }

    private func isValidString(
        _ value: String,
        property: AgentHostACPElicitationProperty
    ) -> Bool {
        if let minimum = property.minLength, value.count < minimum { return false }
        if let maximum = property.maxLength, value.count > maximum { return false }
        if let pattern = property.pattern,
           value.range(of: pattern, options: .regularExpression) == nil {
            return false
        }
        switch property.format {
        case .email:
            return value.range(
                of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#,
                options: .regularExpression
            ) != nil
        case .uri:
            return URLComponents(string: value)?.scheme?.isEmpty == false
        case .date:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            formatter.isLenient = false
            guard let date = formatter.date(from: value) else { return false }
            return formatter.string(from: date) == value
        case .dateTime:
            return ISO8601DateFormatter().date(from: value) != nil
        case nil:
            return true
        }
    }
}

private struct ACPElicitationFormView: View {
    let request: AgentHostACPElicitationRequest
    let onRespond: (AgentHostACPElicitationResponse) -> Void

    @State private var state: ACPElicitationFormState

    init(
        request: AgentHostACPElicitationRequest,
        onRespond: @escaping (AgentHostACPElicitationResponse) -> Void
    ) {
        self.request = request
        self.onRespond = onRespond
        _state = State(initialValue: ACPElicitationFormState(request: request))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(request.schema.title ?? request.message)
                    .font(.system(size: 18, weight: .semibold))
                if request.schema.title != nil {
                    Text(request.message)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                if let description = request.schema.description {
                    Text(description)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(request.schema.properties.keys.sorted(), id: \.self) { key in
                        if let property = request.schema.properties[key] {
                            field(key: key, property: property)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if state.content == nil {
                Text(L10n.string("chat.elicitation.invalid"))
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }

            HStack {
                Button(L10n.string("common.cancel")) {
                    onRespond(.cancel)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(L10n.string("chat.elicitation.decline")) {
                    onRespond(.decline)
                }

                Button(L10n.string("chat.elicitation.submit")) {
                    if let content = state.content {
                        onRespond(.accept(content))
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.content == nil)
            }
        }
        .padding(24)
        .frame(minWidth: 440, idealWidth: 500, minHeight: 260, maxHeight: 640)
        .accessibilityIdentifier("acp-elicitation-form")
    }

    @ViewBuilder
    private func field(
        key: String,
        property: AgentHostACPElicitationProperty
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(fieldTitle(key: key, property: property))
                .font(.system(size: 12, weight: .semibold))
            if let description = property.description {
                Text(description)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            switch property.type {
            case .string where !property.options.isEmpty:
                Picker("", selection: textBinding(for: key)) {
                    ForEach(property.options) { option in
                        Text(option.title).tag(option.value)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
            case .string, .integer, .number:
                TextField("", text: textBinding(for: key), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...8)
            case .boolean:
                Toggle(isOn: booleanBinding(for: key)) {
                    Text(L10n.string("chat.enabled"))
                }
            case .array:
                ForEach(property.options) { option in
                    Toggle(isOn: selectionBinding(for: key, value: option.value)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.title)
                            if let description = option.description {
                                Text(description)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
    }

    private func fieldTitle(
        key: String,
        property: AgentHostACPElicitationProperty
    ) -> String {
        let title = property.title ?? key
        return request.schema.required.contains(key) ? "\(title) *" : title
    }

    private func textBinding(for key: String) -> Binding<String> {
        Binding(
            get: { state.textValues[key] ?? "" },
            set: { state.textValues[key] = $0 }
        )
    }

    private func booleanBinding(for key: String) -> Binding<Bool> {
        Binding(
            get: { state.booleanValues[key] ?? false },
            set: { state.booleanValues[key] = $0 }
        )
    }

    private func selectionBinding(for key: String, value: String) -> Binding<Bool> {
        Binding(
            get: { state.selectionValues[key, default: []].contains(value) },
            set: { isSelected in
                if isSelected {
                    state.selectionValues[key, default: []].insert(value)
                } else {
                    state.selectionValues[key, default: []].remove(value)
                }
            }
        )
    }
}

private struct InlineApprovalActions: View {
    let approval: AgentHostApprovalRequest
    let onResolve: (AgentHostApprovalDecision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L10n.string("chat.approval.title"), systemImage: "hand.raised.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.orange)

            HStack {
                Spacer(minLength: 0)

                ForEach(options) { option in
                    Button(option.name) {
                        onResolve(option.kind.decision)
                    }
                    .buttonStyle(.bordered)
                    .tint(option.kind.isAllow ? Color.accentColor : Color.red)
                    .accessibilityIdentifier("approval-\(option.kind.rawValue)")
                }
            }
        }
    }

    private var options: [AgentHostApprovalOption] {
        if !approval.options.isEmpty { return approval.options }
        return [
            AgentHostApprovalOption(
                optionId: "reject-once",
                name: L10n.string("chat.approval.deny"),
                kind: .rejectOnce
            ),
            AgentHostApprovalOption(
                optionId: "allow-once",
                name: L10n.string("chat.approval.allow_once"),
                kind: .allowOnce
            )
        ]
    }
}
