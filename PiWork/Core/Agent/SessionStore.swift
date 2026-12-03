import Foundation
import Combine

enum SessionRecordRunState: Equatable {
    case opening
    case idle
    case submitting
    case running
    case stopping
    case failed

    var preventsAppUpdate: Bool {
        switch self {
        case .opening, .submitting, .running, .stopping: return true
        case .idle, .failed: return false
        }
    }

    var showsSidebarActivity: Bool {
        switch self {
        case .submitting, .running, .stopping:
            return true
        case .opening, .idle, .failed:
            return false
        }
    }
}

enum SessionToolRunState: Equatable {
    case running
    case awaitingApproval
    case completed
    case cancelled

    var isTerminal: Bool {
        self == .completed || self == .cancelled
    }
}

struct SessionToolRecord: Equatable, Identifiable {
    let id: String
    let name: String
    let summary: String
    let output: String
    let content: [AgentHostACPToolCallContent]
    let rawInput: AgentHostJSONValue?
    let rawOutput: AgentHostJSONValue?
    let outputTruncated: Bool
    let outputByteCount: Int?
    let state: SessionToolRunState
    let isError: Bool?
    let approval: AgentHostApprovalRequest?

    init(
        id: String,
        name: String,
        summary: String,
        output: String = "",
        content: [AgentHostACPToolCallContent] = [],
        rawInput: AgentHostJSONValue? = nil,
        rawOutput: AgentHostJSONValue? = nil,
        outputTruncated: Bool = false,
        outputByteCount: Int? = nil,
        state: SessionToolRunState,
        isError: Bool?,
        approval: AgentHostApprovalRequest? = nil
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.output = output
        self.content = content
        self.rawInput = rawInput
        self.rawOutput = rawOutput
        self.outputTruncated = outputTruncated
        self.outputByteCount = outputByteCount
        self.state = state
        self.isError = isError
        self.approval = approval
    }
}

enum SessionThinkingRunState: Equatable {
    case running
    case completed
}

struct SessionThinkingRecord: Equatable, Identifiable {
    let id: String
    let text: String
    let state: SessionThinkingRunState
    let redacted: Bool
}

struct SessionSkillRecord: Equatable, Identifiable {
    let id: String
    let name: String
}

enum SessionTranscriptPart: Equatable, Identifiable {
    case text(id: String, text: String)
    case skill(SessionSkillRecord)
    case thinking(SessionThinkingRecord)
    case image(id: String, mimeType: String, data: Data?)
    case tool(SessionToolRecord)

    var id: String {
        switch self {
        case .text(let id, _), .image(let id, _, _):
            return id
        case .skill(let skill):
            return skill.id
        case .thinking(let thinking):
            return thinking.id
        case .tool(let tool):
            return "tool:\(tool.id)"
        }
    }
}

struct SessionTranscriptMessage: Equatable, Identifiable {
    let id: String
    let role: AgentHostSessionMessageRole
    var parts: [SessionTranscriptPart]
    let timestamp: String
    var compaction: AgentHostCompaction?
}

enum SessionAttachmentState: Equatable {
    case attached
    case attaching
    case failed(String)

    var isAttaching: Bool {
        if case .attaching = self { return true }
        return false
    }
}

struct SessionRecord: Equatable, Identifiable {
    var id: String { descriptor.id }

    var descriptor: AgentHostSessionDescriptor
    let profile: AgentHostSessionProfile
    let sessionDirectory: String?
    var messages: [AgentHostSessionMessage]
    var tools: [SessionToolRecord]
    var transcript: [SessionTranscriptMessage]
    /// Stable, render-independent list of every user prompt on the active branch.
    var promptIndex: [AgentHostSessionPromptIndexEntry]
    var historyCursor: String?
    var historyRevision: String?
    var hasEarlierMessages: Bool
    var runState: SessionRecordRunState
    var lastSequence: Int
    var activeTurnId: String?
    var gitBranch: String?
    var model: AgentHostModel?
    var contextUsage: AgentHostContextUsage?
    var thinkingLevel: AgentHostThinkingLevel
    var availableThinkingLevels: [AgentHostThinkingLevel]
    var modelOptions: AgentHostModelOptions
    var accessMode: AgentHostAccessMode
    var pendingApprovals: [AgentHostApprovalRequest]
    var pendingElicitations: [AgentHostACPElicitationRequest] = []
    // Prompt responses and streamed events are consumed by different tasks.
    // Preserve terminal decisions while already-queued content is drained.
    var settledTurnIds: Set<String> = []
    var errorMessage: String?
    var acpState: AgentHostACPSessionState
    var queuedInputs: [AgentHostQueuedInput] = []
    var recoveredInputs: [AgentHostQueuedInput] = []
    var compaction: AgentHostCompaction?
    var attachmentState: SessionAttachmentState = .attached
    /// True when the last turn stopped without closing every running row (Host
    /// exit, app crash, explicit stop). Sidebar rows use it to replace the
    /// activity spinner with a neutral dash.
    var lastRunWasInterrupted = false
}

enum SessionStoreEffect: Equatable {
    case requestSnapshot(sessionId: String)
    case renameSession(sessionId: String, title: String)
}

struct SessionStoreReducer {
    private(set) var records: [String: SessionRecord] = [:]

    /// Streaming text arrives token by token. Materializing it per event copied
    /// the whole accumulated string (plus the duplicate `messages` copy), which
    /// made a long reply quadratic in characters copied and allocator churn.
    /// Deltas are appended to this per-part buffer instead and written into the
    /// record at the Store's publication boundary or before a structural event.
    private struct StreamingTextKey: Hashable {
        let sessionID: String
        let messageID: String
        let partID: String
        let syncsMessageSnapshot: Bool
    }

    private struct StreamingTextValue {
        var text: String
        let timestamp: String
    }

    private var pendingStreamingText: [StreamingTextKey: StreamingTextValue] = [:]

    /// Materialize every pending delta. The Store calls this at its fixed
    /// publication boundary so the published snapshot is never stale.
    mutating func flushStreamingText() {
        guard !pendingStreamingText.isEmpty else { return }
        let pending = pendingStreamingText
        pendingStreamingText.removeAll(keepingCapacity: true)
        for (key, value) in pending {
            guard !value.text.isEmpty, var record = records[key.sessionID] else { continue }
            Self.materializeStreamingText(
                value.text,
                timestamp: value.timestamp,
                key: key,
                in: &record
            )
            records[key.sessionID] = record
        }
    }

    private mutating func flushStreamingText(sessionId: String) {
        let keys = pendingStreamingText.keys.filter { $0.sessionID == sessionId }
        guard !keys.isEmpty else { return }
        guard var record = records[sessionId] else {
            for key in keys { pendingStreamingText.removeValue(forKey: key) }
            return
        }
        for key in keys {
            guard let value = pendingStreamingText.removeValue(forKey: key),
                  !value.text.isEmpty else { continue }
            Self.materializeStreamingText(
                value.text,
                timestamp: value.timestamp,
                key: key,
                in: &record
            )
        }
        records[sessionId] = record
    }

    private mutating func discardStreamingText(sessionId: String) {
        pendingStreamingText = pendingStreamingText.filter { $0.key.sessionID != sessionId }
    }

    private mutating func accumulateStreamingText(
        _ delta: String,
        sessionID: String,
        messageID: String,
        partID: String,
        timestamp: String,
        syncsMessageSnapshot: Bool,
        in record: inout SessionRecord
    ) {
        guard !delta.isEmpty else { return }
        let key = StreamingTextKey(
            sessionID: sessionID,
            messageID: messageID,
            partID: partID,
            syncsMessageSnapshot: syncsMessageSnapshot
        )
        Self.ensureStreamingContainers(
            key: key,
            timestamp: timestamp,
            model: record.model,
            in: &record
        )
        pendingStreamingText[key, default: StreamingTextValue(text: "", timestamp: timestamp)]
            .text.append(delta)
    }

    /// Create the row/part eagerly so identity checks, emptiness checks and
    /// incremental publication keep working while the text itself is buffered.
    private static func ensureStreamingContainers(
        key: StreamingTextKey,
        timestamp: String,
        model: AgentHostModel?,
        in record: inout SessionRecord
    ) {
        if let messageIndex = record.transcript.firstIndex(where: { $0.id == key.messageID }) {
            if !record.transcript[messageIndex].parts.contains(where: { $0.id == key.partID }) {
                record.transcript[messageIndex].parts.append(.text(id: key.partID, text: ""))
            }
        } else {
            record.transcript.append(
                SessionTranscriptMessage(
                    id: key.messageID,
                    role: .assistant,
                    parts: [.text(id: key.partID, text: "")],
                    timestamp: timestamp
                )
            )
        }
        guard key.syncsMessageSnapshot,
              !record.messages.contains(where: { $0.id == key.messageID }) else { return }
        record.messages.append(
            AgentHostSessionMessage(
                id: key.messageID,
                role: .assistant,
                content: [.text("")],
                timestamp: timestamp,
                provider: model?.provider,
                model: model?.id,
                stopReason: nil,
                errorMessage: nil,
                toolCallId: nil,
                toolName: nil,
                isError: nil
            )
        )
    }

    private static func materializeStreamingText(
        _ delta: String,
        timestamp: String,
        key: StreamingTextKey,
        in record: inout SessionRecord
    ) {
        if let messageIndex = record.transcript.firstIndex(where: { $0.id == key.messageID }) {
            if let partIndex = record.transcript[messageIndex].parts.firstIndex(where: { $0.id == key.partID }),
               case .text(let id, let text) = record.transcript[messageIndex].parts[partIndex] {
                record.transcript[messageIndex].parts[partIndex] = .text(id: id, text: text + delta)
            } else {
                record.transcript[messageIndex].parts.append(.text(id: key.partID, text: delta))
            }
        } else {
            record.transcript.append(
                SessionTranscriptMessage(
                    id: key.messageID,
                    role: .assistant,
                    parts: [.text(id: key.partID, text: delta)],
                    timestamp: timestamp
                )
            )
        }
        guard key.syncsMessageSnapshot,
              let messageIndex = record.messages.firstIndex(where: { $0.id == key.messageID }) else { return }
        let message = record.messages[messageIndex]
        let existingText = message.content.reduce(into: "") { result, content in
            if case .text(let text) = content { result += text }
        }
        record.messages[messageIndex] = AgentHostSessionMessage(
            id: message.id,
            role: .assistant,
            content: [.text(existingText + delta)],
            timestamp: message.timestamp,
            provider: message.provider,
            model: message.model,
            stopReason: message.stopReason,
            errorMessage: message.errorMessage,
            toolCallId: nil,
            toolName: nil,
            isError: nil
        )
    }

    mutating func apply(
        snapshot: AgentHostSessionSnapshotResult,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?
    ) {
        apply(Self.project(
            snapshot: snapshot,
            profile: profile,
            sessionDirectory: sessionDirectory
        ))
    }

    mutating func apply(_ record: SessionRecord) {
        // A snapshot is authoritative. Never let an older buffered delta land
        // on top of it after the projection has been applied.
        discardStreamingText(sessionId: record.id)
        var record = record
        record.recoveredInputs = records[record.id]?.recoveredInputs ?? []
        records[record.id] = record
    }

    mutating func recoverInputs(_ inputs: [AgentHostQueuedInput], sessionId: String) {
        guard var record = records[sessionId] else { return }
        for input in inputs where !record.recoveredInputs.contains(where: { $0.id == input.id }) {
            record.recoveredInputs.append(input)
        }
        records[sessionId] = record
    }

    mutating func removeRecoveredInput(_ id: String, sessionId: String) {
        records[sessionId]?.recoveredInputs.removeAll { $0.id == id }
    }

    mutating func applyACPState(
        _ state: AgentHostACPSessionState,
        sessionId: String
    ) {
        guard var record = records[sessionId] else { return }
        if let modes = state.modes {
            record.acpState.modes = modes
        }
        record.acpState.configOptions = state.configOptions
        if let cost = state.cost {
            record.acpState.cost = cost
        }
        if let responseModel = state.responseModel { record.acpState.responseModel = responseModel }
        if let availableCommands = state.availableCommands {
            record.acpState.availableCommands = availableCommands
        }
        if let plan = state.plan {
            record.acpState.plan = plan
        }
        if !state.extensionStatuses.isEmpty {
            record.acpState.extensionStatuses.merge(state.extensionStatuses) { _, latest in latest }
        }
        if !state.extensionWidgets.isEmpty {
            record.acpState.extensionWidgets.merge(state.extensionWidgets) { _, latest in latest }
        }
        if let updatedAt = state.updatedAt {
            record.acpState.updatedAt = updatedAt
        }
        record.acpState.supportsImages = state.supportsImages
        if let model = record.acpState.model, record.model != model {
            record.model = model
        }
        record.thinkingLevel = record.acpState.thinkingLevel ?? record.thinkingLevel
        record.availableThinkingLevels = record.acpState.availableThinkingLevels
        record.modelOptions = record.acpState.modelOptions
        record.accessMode = record.acpState.accessMode ?? record.accessMode
        records[sessionId] = record
    }

    static func project(
        snapshot: AgentHostSessionSnapshotResult,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?
    ) -> SessionRecord {
        let transcript = makeTranscript(
            from: snapshot.messages,
            pendingApprovals: snapshot.pendingApprovals,
            sessionState: snapshot.state
        )
        let tools: [SessionToolRecord] = transcript.flatMap(\.parts).compactMap { part -> SessionToolRecord? in
            guard case .tool(let tool) = part else { return nil }
            return tool
        }
        // A snapshot can only contain a synthetic `.cancelled` tool when its
        // call had no persisted result. That is the on-disk evidence of a turn
        // the Host stopped before it could finish.
        let lastRunWasInterrupted = snapshot.state != .running && transcript.contains { message in
            message.parts.contains { part in
                guard case .tool(let tool) = part else { return false }
                return tool.state == .cancelled
            }
        }
        return SessionRecord(
            descriptor: snapshot.session,
            profile: profile,
            sessionDirectory: sessionDirectory,
            messages: snapshot.messages,
            tools: tools,
            transcript: transcript,
            promptIndex: snapshot.promptIndex ?? [],
            historyCursor: snapshot.history?.nextCursor,
            historyRevision: snapshot.history?.revision,
            hasEarlierMessages: snapshot.history?.hasMore == true,
            runState: snapshot.state == .running ? .running : .idle,
            lastSequence: snapshot.sequence,
            activeTurnId: snapshot.turnId,
            gitBranch: snapshot.gitBranch,
            model: snapshot.model,
            contextUsage: snapshot.contextUsage,
            thinkingLevel: snapshot.thinkingLevel,
            availableThinkingLevels: snapshot.availableThinkingLevels,
            modelOptions: snapshot.modelOptions,
            accessMode: snapshot.accessMode,
            pendingApprovals: snapshot.pendingApprovals,
            errorMessage: nil,
            acpState: AgentHostACPSessionState(
                cost: snapshot.usage?.cost,
                responseModel: snapshot.usage?.responseModel,
                plan: snapshot.plan,
                extensionStatuses: snapshot.extensionStatuses ?? [:],
                extensionWidgets: snapshot.extensionWidgets ?? [:]
            ),
            queuedInputs: snapshot.queuedInputs ?? [],
            compaction: snapshot.compaction,
            lastRunWasInterrupted: lastRunWasInterrupted
        )
    }

    static func project(
        summary: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?,
        acpState: AgentHostACPSessionState = .empty
    ) -> SessionRecord {
        SessionRecord(
            descriptor: AgentHostSessionDescriptor(
                id: summary.id,
                path: summary.path,
                cwd: summary.cwd,
                title: summary.title
            ),
            profile: profile,
            sessionDirectory: sessionDirectory,
            messages: [],
            tools: [],
            transcript: [],
            promptIndex: [],
            historyCursor: nil,
            historyRevision: nil,
            hasEarlierMessages: false,
            runState: .idle,
            lastSequence: 0,
            activeTurnId: nil,
            gitBranch: nil,
            model: acpState.model,
            contextUsage: nil,
            thinkingLevel: acpState.thinkingLevel ?? .off,
            availableThinkingLevels: acpState.availableThinkingLevels,
            modelOptions: acpState.modelOptions,
            accessMode: acpState.accessMode ?? (profile == .chat ? .none : .ask),
            pendingApprovals: [],
            errorMessage: nil,
            acpState: acpState
        )
    }

    mutating func prependTranscriptPage(_ page: AgentHostSessionTranscriptPageResult) -> Int {
        flushStreamingText(sessionId: page.sessionId)
        guard var record = records[page.sessionId] else { return 0 }
        let existingIDs = Set(record.messages.map(\.id))
        let earlierMessages = page.messages.filter { !existingIDs.contains($0.id) }
        record.messages = earlierMessages + record.messages
        // Live tool and thinking events can exist only in the transcript, not in
        // messages. Rebuilding the whole transcript here would discard them.
        // Project against all messages so tool results across the page boundary
        // are still available, but prepend only rows from the new page.
        let earlierIDs = Set(earlierMessages.map(\.id))
        let earlierTranscript = Self.makeTranscript(
            from: record.messages,
            pendingApprovals: [],
            sessionState: record.runState == .running ? .running : .idle
        ).filter { earlierIDs.contains($0.id) }
        record.transcript = earlierTranscript + record.transcript
        let earlierTools: [SessionToolRecord] = earlierTranscript.flatMap(\.parts).compactMap { part in
            guard case .tool(let tool) = part else { return nil }
            return tool
        }
        let existingToolIDs = Set(record.tools.map(\.id))
        record.tools = earlierTools.filter { !existingToolIDs.contains($0.id) } + record.tools
        record.historyCursor = page.nextCursor
        record.historyRevision = page.revision
        record.hasEarlierMessages = page.hasMore
        records[page.sessionId] = record
        return earlierMessages.count
    }

    mutating func submitPrompt(
        sessionId: String,
        turnId: String,
        text: String,
        images: [AgentHostPromptImage] = [],
        timestamp: String
    ) -> [SessionStoreEffect] {
        guard var record = records[sessionId],
              record.runState == .idle || record.runState == .failed else {
            return []
        }

        let messageID = "turn:\(turnId):user"
        let invocation = skillInvocation(in: text)
        let visibleText = invocation?.userText ?? text
        let textContent: [AgentHostSessionMessageContent] = if let invocation {
            [.skill(name: invocation.name)]
                + (visibleText.isEmpty ? [] : [.text(visibleText)])
        } else {
            text.isEmpty ? [] : [.text(text)]
        }
        let textParts: [SessionTranscriptPart] = if let invocation {
            [
                .skill(
                    SessionSkillRecord(
                        id: "\(messageID):skill:0",
                        name: invocation.name
                    )
                )
            ] + (visibleText.isEmpty
                ? []
                : [.text(id: "\(messageID):text:0", text: visibleText)])
        } else {
            text.isEmpty ? [] : [.text(id: "\(messageID):text:0", text: text)]
        }
        let messageContent = textContent + images.map {
            AgentHostSessionMessageContent.image(mimeType: $0.mimeType, data: $0.data)
        }
        let transcriptParts = textParts + images.enumerated().map { index, image in
            SessionTranscriptPart.image(
                id: "\(messageID):image:\(index)",
                mimeType: image.mimeType,
                data: image.data
            )
        }

        record.messages.append(
            AgentHostSessionMessage(
                id: messageID,
                role: .user,
                content: messageContent,
                timestamp: timestamp,
                provider: nil,
                model: nil,
                stopReason: nil,
                errorMessage: nil,
                toolCallId: nil,
                toolName: nil,
                isError: nil
            )
        )
        record.transcript.append(
            SessionTranscriptMessage(
                id: messageID,
                role: .user,
                parts: transcriptParts,
                timestamp: timestamp
            )
        )
        record.runState = .submitting
        record.activeTurnId = turnId
        record.errorMessage = nil

        var effects: [SessionStoreEffect] = []
        if record.descriptor.title == "New Session",
           let title = makeSessionTitle(from: text) {
            record.descriptor = AgentHostSessionDescriptor(
                id: record.descriptor.id,
                path: record.descriptor.path,
                cwd: record.descriptor.cwd,
                title: title
            )
            effects.append(.renameSession(sessionId: sessionId, title: title))
        }
        record.lastRunWasInterrupted = false
        records[sessionId] = record
        return effects
    }

    mutating func promptAccepted(sessionId: String, turnId: String) {
        guard var record = records[sessionId], record.activeTurnId == turnId else { return }
        if record.runState == .submitting {
            record.runState = .running
        }
        records[sessionId] = record
    }

    mutating func promptCompleted(sessionId: String, turnId: String) {
        guard var record = records[sessionId], record.activeTurnId == turnId else { return }
        record.settledTurnIds.insert(turnId)
        record.lastRunWasInterrupted = hasUnfinishedWork(in: record)
        finishUnfinishedTools(in: &record, state: .cancelled)
        finishUnfinishedThinking(in: &record)
        record.runState = .idle
        record.activeTurnId = nil
        record.pendingApprovals = []
        records[sessionId] = record
    }

    mutating func promptFailed(sessionId: String, turnId: String, message: String) {
        guard var record = records[sessionId], record.activeTurnId == turnId else { return }
        record.settledTurnIds.insert(turnId)
        // A failed turn is a terminal boundary too. Leaving running rows open
        // would keep their spinner alive after the Host stopped responding.
        record.lastRunWasInterrupted = true
        finishUnfinishedTools(in: &record, state: .cancelled)
        finishUnfinishedThinking(in: &record)
        record.compaction = nil
        record.runState = .failed
        record.activeTurnId = nil
        record.pendingApprovals = []
        record.errorMessage = message
        records[sessionId] = record
    }

    mutating func requestAbort(sessionId: String) {
        guard var record = records[sessionId],
              record.runState == .running || record.runState == .submitting else {
            return
        }
        record.runState = .stopping
        records[sessionId] = record
    }

    mutating func selectModel(
        sessionId: String,
        model: AgentHostModel,
        contextUsage: AgentHostContextUsage?,
        thinkingLevel: AgentHostThinkingLevel,
        availableThinkingLevels: [AgentHostThinkingLevel],
        modelOptions: AgentHostModelOptions
    ) {
        guard var record = records[sessionId] else { return }
        record.model = model
        record.contextUsage = contextUsage
        record.thinkingLevel = thinkingLevel
        record.availableThinkingLevels = availableThinkingLevels
        record.modelOptions = modelOptions
        records[sessionId] = record
    }

    mutating func setGitBranch(sessionId: String, branch: String) {
        guard var record = records[sessionId] else { return }
        record.gitBranch = branch
        records[sessionId] = record
    }

    mutating func selectModelOption(
        sessionId: String,
        model: AgentHostModel,
        contextUsage: AgentHostContextUsage?,
        modelOptions: AgentHostModelOptions
    ) {
        guard var record = records[sessionId] else { return }
        record.model = model
        record.contextUsage = contextUsage
        record.modelOptions = modelOptions
        records[sessionId] = record
    }

    mutating func selectThinkingLevel(
        sessionId: String,
        thinkingLevel: AgentHostThinkingLevel,
        availableThinkingLevels: [AgentHostThinkingLevel]
    ) {
        guard var record = records[sessionId] else { return }
        record.thinkingLevel = thinkingLevel
        record.availableThinkingLevels = availableThinkingLevels
        records[sessionId] = record
    }

    mutating func selectAccessMode(
        sessionId: String,
        accessMode: AgentHostAccessMode
    ) {
        guard var record = records[sessionId] else { return }
        record.accessMode = accessMode
        if accessMode != .ask {
            let toolCallIds = Set(record.pendingApprovals.map(\.toolCallId))
            for toolCallId in toolCallIds {
                updateTool(toolCallId: toolCallId, in: &record) { tool in
                    SessionToolRecord(
                        id: tool.id,
                        name: tool.name,
                        summary: tool.summary,
                        output: tool.output,
                        content: tool.content,
                        rawInput: tool.rawInput,
                        rawOutput: tool.rawOutput,
                        state: .running,
                        isError: nil
                    )
                }
            }
            record.pendingApprovals = []
        }
        records[sessionId] = record
    }

    mutating func selectSessionMode(sessionId: String, modeId: String) {
        guard var record = records[sessionId], var modes = record.acpState.modes else { return }
        modes.currentModeId = modeId
        record.acpState.modes = modes
        if let accessMode = AgentHostAccessMode(rawValue: modeId) {
            record.accessMode = accessMode
        }
        records[sessionId] = record
    }

    mutating func resolveApproval(sessionId: String, requestId: String) {
        guard var record = records[sessionId] else { return }
        let request = record.pendingApprovals.first { $0.id == requestId }
        record.pendingApprovals.removeAll { $0.id == requestId }
        if let toolCallId = request?.toolCallId {
            updateTool(toolCallId: toolCallId, in: &record) { tool in
                SessionToolRecord(
                    id: tool.id,
                    name: tool.name,
                    summary: tool.summary,
                    output: tool.output,
                    content: tool.content,
                    rawInput: tool.rawInput,
                    rawOutput: tool.rawOutput,
                    state: .running,
                    isError: nil
                )
            }
        }
        records[sessionId] = record
    }

    mutating func resolveElicitation(sessionId: String, requestId: String) {
        guard var record = records[sessionId] else { return }
        record.pendingElicitations.removeAll { $0.id == requestId }
        records[sessionId] = record
    }

    mutating func remove(sessionId: String) {
        discardStreamingText(sessionId: sessionId)
        records.removeValue(forKey: sessionId)
    }

    /// Only token deltas may stay buffered. Everything else is a structural
    /// boundary and must see the accumulated text first.
    private static func isAppendableTextDelta(_ event: AgentHostServerEvent) -> Bool {
        switch event {
        case .sessionMessageDelta(let payload):
            return !payload.delta.isEmpty
        case .sessionAssistantContent(let payload):
            return payload.phase == .delta
                && payload.contentType == .text
                && !(payload.delta ?? "").isEmpty
        default:
            return false
        }
    }

    mutating func receive(
        _ event: AgentHostServerEvent,
        timestamp: String
    ) -> [SessionStoreEffect] {
        if case .elicitationRequested(let request) = event,
           let sessionId = request.sessionId {
            guard var record = records[sessionId] else {
                return [.requestSnapshot(sessionId: sessionId)]
            }
            if let index = record.pendingElicitations.firstIndex(where: { $0.id == request.id }) {
                record.pendingElicitations[index] = request
            } else {
                record.pendingElicitations.append(request)
            }
            records[sessionId] = record
            return []
        }
        guard let identity = eventIdentity(event) else { return [] }
        guard let existing = records[identity.sessionId] else {
            return [.requestSnapshot(sessionId: identity.sessionId)]
        }
        if identity.sequence <= existing.lastSequence {
            return []
        }
        guard identity.sequence == existing.lastSequence + 1 else {
            return [.requestSnapshot(sessionId: identity.sessionId)]
        }
        // Every non-delta event is a structural boundary: materialize the text
        // first so tools, thinking and terminal updates observe the same order
        // the Host produced.
        if !Self.isAppendableTextDelta(event) {
            flushStreamingText(sessionId: identity.sessionId)
        }
        guard var record = records[identity.sessionId] else {
            return [.requestSnapshot(sessionId: identity.sessionId)]
        }

        record.lastSequence = identity.sequence
        switch event {
        case .sessionStateChanged(let payload):
            if let contextUsage = payload.contextUsage {
                record.contextUsage = contextUsage
            }
            if record.settledTurnIds.contains(payload.turnId) {
                break
            } else if payload.state == .running {
                record.runState = .running
                record.activeTurnId = payload.turnId
            } else {
                record.lastRunWasInterrupted = hasUnfinishedWork(in: record)
                finishUnfinishedTools(in: &record, state: .cancelled)
                finishUnfinishedThinking(in: &record)
                record.runState = .idle
                record.activeTurnId = nil
                record.pendingApprovals = []
            }
        case .sessionMessageDelta(let payload):
            if !record.settledTurnIds.contains(payload.turnId) {
                record.runState = .running
                record.activeTurnId = payload.turnId
            }
            append(
                delta: payload.delta,
                turnId: payload.turnId,
                sessionID: identity.sessionId,
                timestamp: timestamp,
                to: &record
            )
        case .sessionCompactionChanged(let payload):
            record.compaction = payload.compaction.status == .running ? payload.compaction : nil
            if let usage = payload.contextUsage { record.contextUsage = usage }
            if payload.compaction.status != .running {
                let outcome = payload.compaction
                if !record.messages.contains(where: { $0.id == outcome.id }) {
                    var message = AgentHostSessionMessage(id: outcome.id, role: .system, content: [],
                        timestamp: outcome.timestamp, provider: nil, model: nil, stopReason: nil,
                        errorMessage: nil, toolCallId: nil, toolName: nil, isError: nil)
                    message.compaction = outcome
                    record.messages.append(message)
                    record.transcript.append(SessionTranscriptMessage(id: outcome.id, role: .system,
                        parts: [], timestamp: outcome.timestamp, compaction: outcome))
                }
            }
        case .sessionInputQueueChanged(let payload):
            record.queuedInputs = payload.inputs
            for input in payload.recoveredInputs ?? [] where !record.recoveredInputs.contains(where: { $0.id == input.id }) {
                record.recoveredInputs.append(input)
            }
        case .sessionInputDelivered(let payload):
            let input = payload.input
            record.recoveredInputs.removeAll { $0.id == input.id }
            record.queuedInputs.removeAll { $0.id == input.id }
            let message = AgentHostSessionMessage(
                id: "input:\(input.id):user", role: .user,
                content: (input.text.isEmpty ? [] : [.text(input.text)]) + input.images.map {
                    .image(mimeType: $0.mimeType, data: $0.data)
                },
                timestamp: timestamp, provider: nil, model: nil, stopReason: nil,
                errorMessage: nil, toolCallId: nil, toolName: nil, isError: nil)
            if !record.messages.contains(where: { $0.id == message.id }) {
                record.messages.append(message)
                record.transcript += Self.makeTranscript(from: [message], pendingApprovals: [], sessionState: .running)
            }
        case .sessionUserContent(let payload):
            appendUserContent(payload, timestamp: timestamp, to: &record)
        case .sessionAssistantContent(let payload):
            if !record.settledTurnIds.contains(payload.turnId) {
                record.runState = .running
                record.activeTurnId = payload.turnId
            }
            applyAssistantContent(payload, timestamp: timestamp, to: &record)
        case .sessionToolStarted(let payload):
            let existing = record.tools.first { $0.id == payload.toolCallId }
            let tool = SessionToolRecord(
                id: payload.toolCallId,
                name: payload.toolName,
                summary: payload.summary,
                output: existing?.output ?? "",
                content: payload.content ?? existing?.content ?? [],
                rawInput: payload.rawInput ?? existing?.rawInput,
                rawOutput: existing?.rawOutput,
                state: .running,
                isError: nil
            )
            replaceOrAppend(tool, in: &record.tools)
            replaceOrAppend(tool, turnId: payload.turnId, timestamp: timestamp, in: &record.transcript)
        case .sessionToolUpdated(let payload):
            let existing = record.tools.first { $0.id == payload.toolCallId }
            let tool = SessionToolRecord(
                id: payload.toolCallId,
                name: payload.toolName,
                summary: existing?.summary ?? "",
                output: payload.content == nil && payload.output.isEmpty
                    ? existing?.output ?? ""
                    : payload.output,
                content: payload.content ?? existing?.content ?? [],
                rawInput: existing?.rawInput,
                rawOutput: payload.rawOutput ?? existing?.rawOutput,
                state: .running,
                isError: nil
            )
            replaceOrAppend(tool, in: &record.tools)
            replaceOrAppend(tool, turnId: payload.turnId, timestamp: timestamp, in: &record.transcript)
        case .sessionToolCompleted(let payload):
            let existing = record.tools.first { $0.id == payload.toolCallId }
            let tool = SessionToolRecord(
                id: payload.toolCallId,
                name: payload.toolName,
                summary: existing?.summary ?? "",
                output: payload.content == nil && payload.output.isEmpty
                    ? existing?.output ?? ""
                    : payload.output,
                content: payload.content ?? existing?.content ?? [],
                rawInput: existing?.rawInput,
                rawOutput: payload.rawOutput ?? existing?.rawOutput,
                state: .completed,
                isError: payload.isError
            )
            replaceOrAppend(tool, in: &record.tools)
            replaceOrAppend(tool, turnId: payload.turnId, timestamp: timestamp, in: &record.transcript)
        case .sessionApprovalRequested(let payload):
            replaceOrAppend(payload.approval, in: &record.pendingApprovals)
            let existing = record.tools.first { $0.id == payload.toolCallId }
            let summary = existing.flatMap { $0.summary.isEmpty ? nil : $0.summary }
                ?? payload.summary
            let tool = SessionToolRecord(
                id: payload.toolCallId,
                name: payload.toolName,
                summary: summary,
                output: existing?.output ?? "",
                content: existing?.content ?? [],
                rawInput: existing?.rawInput,
                rawOutput: existing?.rawOutput,
                state: .awaitingApproval,
                isError: nil,
                approval: payload.approval
            )
            replaceOrAppend(tool, in: &record.tools)
            replaceOrAppend(tool, turnId: payload.turnId, timestamp: timestamp, in: &record.transcript)
        case .sessionError(let payload):
            record.lastRunWasInterrupted = true
            finishUnfinishedTools(
                in: &record,
                state: .completed,
                errorMessage: payload.message
            )
            finishUnfinishedThinking(in: &record)
            record.compaction = nil
            record.runState = .failed
            record.activeTurnId = nil
            record.pendingApprovals = []
            record.errorMessage = payload.message
        case .sessionModeChanged(let payload):
            if var modes = record.acpState.modes {
                modes.currentModeId = payload.currentModeId
                record.acpState.modes = modes
            } else {
                record.acpState.modes = AgentHostACPSessionModeState(
                    currentModeId: payload.currentModeId,
                    availableModes: []
                )
            }
            if let accessMode = AgentHostAccessMode(rawValue: payload.currentModeId) {
                record.accessMode = accessMode
            }
        case .sessionConfigOptionsChanged(let payload):
            record.acpState.configOptions = payload.configOptions
            if let model = record.acpState.model {
                if record.model?.provider != model.provider || record.model?.id != model.id {
                    record.model = model
                }
            }
            record.thinkingLevel = record.acpState.thinkingLevel ?? record.thinkingLevel
            record.availableThinkingLevels = record.acpState.availableThinkingLevels
            record.modelOptions = record.acpState.modelOptions
        case .sessionInfoChanged(let payload):
            if let title = payload.title {
                record.descriptor = AgentHostSessionDescriptor(
                    id: record.descriptor.id,
                    path: record.descriptor.path,
                    cwd: record.descriptor.cwd,
                    title: title
                )
            }
            if let updatedAt = payload.updatedAt {
                record.acpState.updatedAt = updatedAt
            }
        case .sessionUsageChanged(let payload):
            record.contextUsage = payload.contextUsage ?? AgentHostContextUsage(
                tokens: payload.used,
                contextWindow: payload.size,
                percent: payload.size > 0
                    ? Double(payload.used) / Double(payload.size) * 100
                    : nil
            )
            if let model = record.model, payload.size > 0 {
                record.model = AgentHostModel(
                    provider: model.provider,
                    id: model.id,
                    name: model.name,
                    contextWindow: payload.size,
                    maxTokens: model.maxTokens,
                    reasoning: model.reasoning,
                    supportsImages: model.supportsImages,
                    supportsFastMode: model.supportsFastMode
                )
            }
            record.acpState.cost = payload.cost
            record.acpState.responseModel = payload.responseModel
        case .sessionAvailableCommandsChanged(let payload):
            record.acpState.availableCommands = payload.availableCommands
        case .sessionPlanChanged(let payload):
            record.acpState.plan = payload.entries
        case .sessionExtensionStatusChanged(let payload):
            if let text = payload.text {
                record.acpState.extensionStatuses[payload.key] = text
            } else {
                record.acpState.extensionStatuses[payload.key] = nil
            }
        case .sessionExtensionWidgetChanged(let payload):
            record.acpState.extensionWidgets[payload.key] = payload.widget
        case .hostHello,
             .authPrompt,
             .authPromptCancelled,
             .authNotice,
             .authFinished,
             .modelsChanged,
             .elicitationRequested,
             .unknown:
            break
        }

        records[identity.sessionId] = record
        return []
    }

    // Also used by the Store to conservatively route presentation invalidations.
    func eventIdentity(_ event: AgentHostServerEvent) -> (sessionId: String, sequence: Int)? {
        switch event {
        case .sessionStateChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionMessageDelta(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionCompactionChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionInputQueueChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionInputDelivered(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionUserContent(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionAssistantContent(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionToolStarted(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionToolUpdated(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionToolCompleted(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionApprovalRequested(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionError(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionModeChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionConfigOptionsChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionInfoChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionUsageChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionAvailableCommandsChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionPlanChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionExtensionStatusChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .sessionExtensionWidgetChanged(let payload):
            return (payload.sessionId, payload.sequence)
        case .hostHello,
             .authPrompt,
             .authPromptCancelled,
             .authNotice,
             .authFinished,
             .modelsChanged,
             .elicitationRequested,
             .unknown:
            return nil
        }
    }

    private mutating func append(
        delta: String,
        turnId: String,
        sessionID: String,
        timestamp: String,
        to record: inout SessionRecord
    ) {
        let messageID = "turn:\(turnId):assistant"
        // Match the previous destination exactly: append to the last text part
        // when it exists, otherwise add a new part after any tools.
        let partID: String
        if let message = record.transcript.first(where: { $0.id == messageID }),
           let last = message.parts.last,
           case .text(let id, _) = last {
            partID = id
        } else {
            let partCount = record.transcript.first(where: { $0.id == messageID })?.parts.count ?? 0
            partID = "\(messageID):text:\(partCount)"
        }
        accumulateStreamingText(
            delta,
            sessionID: sessionID,
            messageID: messageID,
            partID: partID,
            timestamp: timestamp,
            syncsMessageSnapshot: true,
            in: &record
        )
    }

    private func appendUserContent(
        _ payload: AgentHostSessionUserContentPayload,
        timestamp: String,
        to record: inout SessionRecord
    ) {
        let messageID = "message:\(payload.messageId):user"
        if let messageIndex = record.messages.firstIndex(where: { $0.id == messageID }) {
            let message = record.messages[messageIndex]
            let text = message.content.reduce(into: "") { result, content in
                if case .text(let value) = content { result += value }
            }
            record.messages[messageIndex] = AgentHostSessionMessage(
                id: message.id,
                role: .user,
                content: [.text(text + payload.text)],
                timestamp: message.timestamp,
                provider: nil,
                model: nil,
                stopReason: nil,
                errorMessage: nil,
                toolCallId: nil,
                toolName: nil,
                isError: nil
            )
        } else {
            record.messages.append(
                AgentHostSessionMessage(
                    id: messageID,
                    role: .user,
                    content: [.text(payload.text)],
                    timestamp: timestamp,
                    provider: nil,
                    model: nil,
                    stopReason: nil,
                    errorMessage: nil,
                    toolCallId: nil,
                    toolName: nil,
                    isError: nil
                )
            )
        }

        if let transcriptIndex = record.transcript.firstIndex(where: { $0.id == messageID }),
           let partIndex = record.transcript[transcriptIndex].parts.indices.last,
           case .text(let partID, let text) = record.transcript[transcriptIndex].parts[partIndex] {
            record.transcript[transcriptIndex].parts[partIndex] = .text(
                id: partID,
                text: text + payload.text
            )
        } else {
            record.transcript.append(
                SessionTranscriptMessage(
                    id: messageID,
                    role: .user,
                    parts: [.text(id: "\(messageID):text:0", text: payload.text)],
                    timestamp: timestamp
                )
            )
        }
    }

    private mutating func applyAssistantContent(
        _ payload: AgentHostSessionAssistantContentPayload,
        timestamp: String,
        to record: inout SessionRecord
    ) {
        let messageID = "turn:\(payload.turnId):assistant:\(payload.generationIndex)"
        let partID = "\(messageID):content:\(payload.generationIndex):\(payload.contentIndex)"
        let messageIndex: Int
        if let existingIndex = record.transcript.firstIndex(where: { $0.id == messageID }) {
            messageIndex = existingIndex
        } else {
            record.transcript.append(
                SessionTranscriptMessage(
                    id: messageID,
                    role: .assistant,
                    parts: [],
                    timestamp: timestamp
                )
            )
            messageIndex = record.transcript.index(before: record.transcript.endIndex)
        }

        switch payload.contentType {
        case .text:
            let textIndex = record.transcript[messageIndex].parts.firstIndex { $0.id == partID }
            switch payload.phase {
            case .start:
                if textIndex == nil {
                    record.transcript[messageIndex].parts.append(.text(id: partID, text: ""))
                }
            case .delta:
                accumulateStreamingText(
                    payload.delta ?? "",
                    sessionID: record.id,
                    messageID: messageID,
                    partID: partID,
                    timestamp: timestamp,
                    syncsMessageSnapshot: false,
                    in: &record
                )
            case .end:
                if let content = payload.content {
                    if let textIndex {
                        record.transcript[messageIndex].parts[textIndex] = .text(
                            id: partID,
                            text: content
                        )
                    } else {
                        record.transcript[messageIndex].parts.append(.text(id: partID, text: content))
                    }
                }
            }
        case .thinking:
            let existing: SessionThinkingRecord? = record.transcript[messageIndex].parts
                .compactMap { part in
                    guard case .thinking(let thinking) = part, thinking.id == partID else {
                        return nil
                    }
                    return thinking
                }
                .first
            let state: SessionThinkingRunState = payload.phase == .end ? .completed : .running
            let text: String
            switch payload.phase {
            case .start:
                text = existing?.text ?? ""
            case .delta:
                text = (existing?.text ?? "") + (payload.delta ?? "")
            case .end:
                if let content = payload.content, !content.isEmpty {
                    text = content
                } else {
                    text = existing?.text ?? ""
                }
            }
            let thinking = SessionThinkingRecord(
                id: partID,
                text: text,
                state: state,
                redacted: existing?.redacted ?? false
            )
            if let partIndex = record.transcript[messageIndex].parts.firstIndex(where: { $0.id == partID }) {
                record.transcript[messageIndex].parts[partIndex] = .thinking(thinking)
            } else {
                record.transcript[messageIndex].parts.append(.thinking(thinking))
            }
        case .toolCall:
            guard let call = payload.toolCall else { return }
            let existing = record.tools.first { $0.id == call.id }
            let tool = SessionToolRecord(
                id: call.id,
                name: call.name,
                summary: call.argumentsSummary,
                output: existing?.output ?? "",
                content: existing?.content ?? [],
                rawInput: existing?.rawInput,
                rawOutput: existing?.rawOutput,
                state: existing?.state ?? .running,
                isError: existing?.isError,
                approval: existing?.approval
            )
            replaceOrAppend(tool, in: &record.tools)
            replaceOrAppend(
                tool,
                turnId: payload.turnId,
                timestamp: timestamp,
                in: &record.transcript
            )
        }
    }

    private func replaceOrAppend(_ tool: SessionToolRecord, in tools: inout [SessionToolRecord]) {
        if let index = tools.firstIndex(where: { $0.id == tool.id }) {
            tools[index] = tool
        } else {
            tools.append(tool)
        }
    }

    private func updateTool(
        toolCallId: String,
        in record: inout SessionRecord,
        transform: (SessionToolRecord) -> SessionToolRecord
    ) {
        if let index = record.tools.firstIndex(where: { $0.id == toolCallId }) {
            record.tools[index] = transform(record.tools[index])
        }
        for messageIndex in record.transcript.indices {
            for partIndex in record.transcript[messageIndex].parts.indices {
                guard case .tool(let tool) = record.transcript[messageIndex].parts[partIndex],
                      tool.id == toolCallId else { continue }
                record.transcript[messageIndex].parts[partIndex] = .tool(transform(tool))
            }
        }
    }

    private func hasUnfinishedWork(in record: SessionRecord) -> Bool {
        if record.tools.contains(where: { !$0.state.isTerminal }) {
            return true
        }
        return record.transcript.contains { message in
            message.parts.contains { part in
                guard case .thinking(let thinking) = part else { return false }
                return thinking.state == .running
            }
        }
    }

    private func finishUnfinishedTools(
        in record: inout SessionRecord,
        state: SessionToolRunState,
        errorMessage: String? = nil
    ) {
        let toolCallIds = record.tools
            .filter { !$0.state.isTerminal }
            .map(\.id)
        for toolCallId in toolCallIds {
            updateTool(toolCallId: toolCallId, in: &record) { tool in
                let output: String
                if let errorMessage {
                    output = tool.output.isEmpty
                        ? errorMessage
                        : "\(tool.output)\n\(errorMessage)"
                } else {
                    output = tool.output
                }
                return SessionToolRecord(
                    id: tool.id,
                    name: tool.name,
                    summary: tool.summary,
                    output: output,
                    content: tool.content,
                    rawInput: tool.rawInput,
                    rawOutput: tool.rawOutput,
                    state: state,
                    isError: errorMessage == nil ? tool.isError : true
                )
            }
        }
    }

    private func finishUnfinishedThinking(in record: inout SessionRecord) {
        for messageIndex in record.transcript.indices {
            for partIndex in record.transcript[messageIndex].parts.indices {
                guard case .thinking(let thinking) = record.transcript[messageIndex].parts[partIndex],
                      thinking.state == .running else { continue }
                record.transcript[messageIndex].parts[partIndex] = .thinking(
                    SessionThinkingRecord(
                        id: thinking.id,
                        text: thinking.text,
                        state: .completed,
                        redacted: thinking.redacted
                    )
                )
            }
        }
    }

    private func replaceOrAppend(
        _ tool: SessionToolRecord,
        turnId: String,
        timestamp: String,
        in transcript: inout [SessionTranscriptMessage]
    ) {
        for messageIndex in transcript.indices {
            if let partIndex = transcript[messageIndex].parts.firstIndex(where: { part in
                guard case .tool(let existing) = part else { return false }
                return existing.id == tool.id
            }) {
                transcript[messageIndex].parts[partIndex] = .tool(tool)
                return
            }
        }

        let messageID = "turn:\(turnId):assistant"
        let messageIndex = transcript.indices.reversed().first { index in
            transcript[index].role == .assistant
                && (
                    transcript[index].id == messageID
                        || transcript[index].id.hasPrefix("\(messageID):")
                )
        }
        if let messageIndex {
            transcript[messageIndex].parts.append(.tool(tool))
        } else {
            transcript.append(
                SessionTranscriptMessage(
                    id: messageID,
                    role: .assistant,
                    parts: [.tool(tool)],
                    timestamp: timestamp
                )
            )
        }
    }

    private static func makeTranscript(
        from messages: [AgentHostSessionMessage],
        pendingApprovals: [AgentHostApprovalRequest],
        sessionState: AgentHostSessionRunState
    ) -> [SessionTranscriptMessage] {
        let toolResults = Dictionary(
            messages.compactMap { message -> (String, AgentHostSessionMessage)? in
                guard message.role == .tool, let toolCallId = message.toolCallId else { return nil }
                return (toolCallId, message)
            },
            uniquingKeysWith: { _, latest in latest }
        )

        func parts(for message: AgentHostSessionMessage) -> [SessionTranscriptPart] {
            message.content.enumerated().map { index, content -> SessionTranscriptPart in
                let partID = "\(message.id):part:\(index)"
                switch content {
                case .text(let text):
                    return .text(id: partID, text: text)
                case .skill(let name):
                    return .skill(SessionSkillRecord(id: partID, name: name))
                case .thinking(let text, let redacted):
                    return .thinking(
                        SessionThinkingRecord(
                            id: partID,
                            text: text,
                            state: .completed,
                            redacted: redacted
                        )
                    )
                case .image(let mimeType, let data):
                    return .image(id: partID, mimeType: mimeType, data: data)
                case .toolCall(let id, let name, let argumentsSummary):
                    let result = toolResults[id]
                    return .tool(
                        SessionToolRecord(
                            id: id,
                            name: name,
                            summary: argumentsSummary,
                            output: result.map(toolOutput) ?? "",
                            rawOutput: result?.rawOutput,
                            outputTruncated: result?.toolOutputTruncated == true,
                            outputByteCount: result?.toolOutputBytes,
                            state: result == nil
                                ? (sessionState == .running ? .running : .cancelled)
                                : .completed,
                            isError: result?.isError
                        )
                    )
                }
            }
        }

        var transcript: [SessionTranscriptMessage] = []
        for message in messages {
            if message.role == .tool, message.toolCallId != nil {
                continue
            }

            let messageParts = parts(for: message)
            guard !messageParts.isEmpty || message.compaction != nil else { continue }
            transcript.append(
                SessionTranscriptMessage(
                    id: message.id,
                    role: message.role,
                    parts: messageParts,
                    timestamp: message.timestamp,
                    compaction: message.compaction
                )
            )
        }

        for approval in pendingApprovals {
            var didAttach = false
            for messageIndex in transcript.indices {
                guard let partIndex = transcript[messageIndex].parts.firstIndex(where: { part in
                    guard case .tool(let tool) = part else { return false }
                    return tool.id == approval.toolCallId
                }), case .tool(let tool) = transcript[messageIndex].parts[partIndex] else {
                    continue
                }
                transcript[messageIndex].parts[partIndex] = .tool(
                    SessionToolRecord(
                        id: tool.id,
                        name: tool.name,
                        summary: tool.summary,
                        output: tool.output,
                        content: tool.content,
                        rawInput: tool.rawInput,
                        rawOutput: tool.rawOutput,
                        outputTruncated: tool.outputTruncated,
                        outputByteCount: tool.outputByteCount,
                        state: .awaitingApproval,
                        isError: nil,
                        approval: approval
                    )
                )
                didAttach = true
                break
            }
            if !didAttach {
                transcript.append(
                    SessionTranscriptMessage(
                        id: "approval:\(approval.id):assistant",
                        role: .assistant,
                        parts: [
                            .tool(
                                SessionToolRecord(
                                    id: approval.toolCallId,
                                    name: approval.toolName,
                                    summary: approval.summary,
                                    state: .awaitingApproval,
                                    isError: nil,
                                    approval: approval
                                )
                            )
                        ],
                        timestamp: ""
                    )
                )
            }
        }
        return transcript
    }

    private static func toolOutput(_ message: AgentHostSessionMessage) -> String {
        message.content.map { content in
            switch content {
            case .text(let text):
                return text
            case .skill:
                return ""
            case .thinking:
                return ""
            case .image(let mimeType, _):
                return "[image: \(mimeType)]"
            case .toolCall(_, let name, let argumentsSummary):
                return "\(name) \(argumentsSummary)"
            }
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }

    private func replaceOrAppend(
        _ approval: AgentHostApprovalRequest,
        in approvals: inout [AgentHostApprovalRequest]
    ) {
        if let index = approvals.firstIndex(where: { $0.id == approval.id }) {
            approvals[index] = approval
        } else {
            approvals.append(approval)
        }
    }

    private func makeSessionTitle(from text: String) -> String? {
        let normalized = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard !normalized.isEmpty else { return nil }
        return String(normalized.prefix(40))
    }

    private func skillInvocation(in text: String) -> (name: String, userText: String)? {
        guard text.hasPrefix("/skill:") else { return nil }
        let nameStart = text.index(text.startIndex, offsetBy: "/skill:".count)
        let nameEnd = text[nameStart...].firstIndex(where: { $0.isWhitespace }) ?? text.endIndex
        let name = String(text[nameStart..<nameEnd])
        guard !name.isEmpty else { return nil }
        return (
            name,
            String(text[nameEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

enum SessionStoreConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(generation: Int)
    case failed(String)
}

enum SessionStoreError: Error {
    case sessionNotOpen(String)
    case sessionBusy(String)
    case sessionAttachmentFailed(String)
    case historyChanged(String)
    case downloadsDirectoryUnavailable
    case exportedReportMismatch(String)
    case exportedReportMissing(String)
    case cannotOpenExportedReport(String)
}

enum SessionHTMLReportDestination {
    static func makeURL(
        for summary: AgentHostSessionSummary,
        downloadsDirectory: URL,
        now: Date,
        fileManager: FileManager = .default
    ) throws -> URL {
        try fileManager.createDirectory(
            at: downloadsDirectory,
            withIntermediateDirectories: true
        )

        let title = sanitizedComponent(summary.title, fallback: "pi-work-session", limit: 60)
        let sessionID = sanitizedComponent(summary.id, fallback: "session", limit: 8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stem = "\(title)-\(formatter.string(from: now))-\(sessionID)"

        var suffix = 1
        var candidate = downloadsDirectory.appendingPathComponent("\(stem).html")
        while fileManager.fileExists(atPath: candidate.path) {
            suffix += 1
            candidate = downloadsDirectory.appendingPathComponent("\(stem)-\(suffix).html")
        }
        return candidate
    }

    private static func sanitizedComponent(
        _ value: String,
        fallback: String,
        limit: Int
    ) -> String {
        let parts = value.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let sanitized = parts.joined(separator: "-")
        return sanitized.isEmpty ? fallback : String(sanitized.prefix(limit))
    }
}

enum SessionCachePolicy {
    /// Sessions whose first message was never written have no file to reopen
    /// from. Closing one drops it from the host registry for good, so they are
    /// never eviction candidates no matter how old they look.
    static func evictionCandidates(
        recency: [String],
        protectedSessionIDs: Set<String>,
        runningSessionIDs: Set<String>,
        unpersistedSessionIDs: Set<String> = [],
        maximumCount: Int
    ) -> [String] {
        let removalCount = max(0, recency.count - maximumCount)
        guard removalCount > 0 else { return [] }
        return Array(
            recency.lazy
                .filter {
                    !protectedSessionIDs.contains($0)
                        && !runningSessionIDs.contains($0)
                        && !unpersistedSessionIDs.contains($0)
                }
                .prefix(removalCount)
        )
    }
}

@MainActor
final class SessionStore: ObservableObject {
    // Transcript updates have their own publisher: streaming one session must not
    // invalidate workspace chrome and every other conversation.
    private(set) var records: [String: SessionRecord] = [:]
    private let recordsSubject = CurrentValueSubject<[String: SessionRecord], Never>([:])
    private let recordUpdatesSubject = PassthroughSubject<Set<String>, Never>()
    private let workspaceUpdatesSubject = PassthroughSubject<Set<String>, Never>()
    private let transcriptUpdatesSubject = PassthroughSubject<SessionTranscriptUpdate, Never>()
    private var pendingTextUpdates: [String: Set<String>] = [:]
    private var pendingStructuralUpdates: Set<String> = []
    private var transcriptRevision: UInt64 = 0
    private var transcriptRevisions: [String: UInt64] = [:]
    private(set) var latestTranscriptUpdate = SessionTranscriptUpdate.empty
    private var streamingTranscriptIDs: [String: String] = [:]

    var transcriptUpdates: AnyPublisher<SessionTranscriptUpdate, Never> {
        transcriptUpdatesSubject.eraseToAnyPublisher()
    }

    func transcriptStructureRevision(sessionID: String) -> UInt64 {
        transcriptRevisions[sessionID] ?? 0
    }

    func streamingTranscriptMessageID(sessionID: String) -> String? {
        streamingTranscriptIDs[sessionID]
    }

    var recordsPublisher: AnyPublisher<[String: SessionRecord], Never> {
        recordsSubject.eraseToAnyPublisher()
    }
    var recordUpdates: AnyPublisher<Set<String>, Never> {
        recordUpdatesSubject.eraseToAnyPublisher()
    }
    /// Sessions whose workspace-visible state changed: run state, descriptor,
    /// or an explicit store operation. Content-only streaming deltas are absent.
    var workspaceUpdates: AnyPublisher<Set<String>, Never> {
        workspaceUpdatesSubject.eraseToAnyPublisher()
    }
    @Published private(set) var chatSessions: [AgentHostSessionSummary] = []
    @Published private(set) var workSessionsByProjectPath: [String: [AgentHostSessionSummary]] = [:]
    @Published private(set) var availableModels: [AgentHostModel] = []
    @Published private(set) var selectedChatSessionId: String?
    @Published private(set) var selectedWorkSessionIdByProjectPath: [String: String] = [:]
    @Published private(set) var connectionState: SessionStoreConnectionState = .disconnected
    @Published private(set) var pendingElicitations: [AgentHostACPElicitationRequest] = []

    private let service: any AgentHostServicing
    private let now: () -> Date
    private let maximumCachedSessionCount: Int
    private let performanceTracer: SessionOpenPerformanceTracer
    private var reducer = SessionStoreReducer()
    private var eventTask: Task<Void, Never>?
    private var lifecycleTask: Task<Void, Never>?
    private var streamingPublishTask: Task<Void, Never>?
    private let streamingPublishDelayNanoseconds: UInt64
    private var didBeginObserving = false
    private var didStart = false
    private var isStopped = false
    private var piWorkCapabilities: Set<AgentHostPiWorkCapability> = []
    private var supportsACPImagePrompts = false
    private var selectedSessionIds: Set<String> = []
    private var snapshotRequestsInFlight: Set<String> = []
    private struct HistoryLoad {
        let id: UUID
        let task: Task<Int, Error>
    }
    private var historyLoads: [String: HistoryLoad] = [:]
    private var attachTasks: [String: Task<Void, Never>] = [:]
    private var sessionRecency: [String] = []

    init(
        service: any AgentHostServicing,
        now: @escaping () -> Date = Date.init,
        maximumCachedSessionCount: Int = 6,
        performanceTracer: SessionOpenPerformanceTracer? = nil,
        streamingPublishDelayNanoseconds: UInt64 = 80_000_000
    ) {
        self.service = service
        self.now = now
        self.maximumCachedSessionCount = maximumCachedSessionCount
        self.performanceTracer = performanceTracer ?? SessionOpenPerformanceTracer()
        self.streamingPublishDelayNanoseconds = streamingPublishDelayNanoseconds
    }

    func beginSessionOpenPerformanceTrace(
        sessionID: String,
        profile: AgentHostSessionProfile
    ) -> UUID {
        performanceTracer.begin(sessionID: sessionID, profile: profile)
    }

    func beginSessionDraftPerformanceTrace(
        profile: AgentHostSessionProfile
    ) -> UUID {
        performanceTracer.beginDraft(profile: profile)
    }

    func markSessionOpenPerformanceTrace(
        _ traceID: UUID,
        stage: SessionOpenPerformanceStage
    ) {
        performanceTracer.mark(traceID: traceID, stage: stage)
    }

    func markActiveSessionOpenPerformance(
        sessionID: String,
        stage: SessionOpenPerformanceStage
    ) {
        performanceTracer.markActive(sessionID: sessionID, stage: stage)
    }

    func finishActiveSessionOpenPerformance(sessionID: String) {
        performanceTracer.finishActive(
            sessionID: sessionID,
            transcriptCount: records[sessionID]?.transcript.count
        )
    }

    func cancelSessionOpenPerformanceTrace(_ traceID: UUID) {
        performanceTracer.cancel(traceID: traceID)
    }

    func failSessionOpenPerformanceTrace(_ traceID: UUID) {
        performanceTracer.fail(traceID: traceID)
    }

    func start() async throws {
        if didStart { return }
        guard !isStopped else { throw AgentHostServiceError.stopped }
        didStart = true
        connectionState = .connecting
        await beginObserving()
        do {
            let hello = try await service.start()
            piWorkCapabilities = hello.piWorkCapabilities
            supportsACPImagePrompts = hello.acpCapabilities.promptImages
        } catch {
            didStart = false
            connectionState = .failed(String(describing: error))
            throw error
        }
    }

    func bootstrap(
        cwd: String,
        sessionDirectory: String?,
        profile: AgentHostSessionProfile
    ) async throws {
        try await start()
        async let listedSessions = service.listSessions(
            cwd: cwd,
            sessionDirectory: sessionDirectory,
            requestID: UUID().uuidString
        )
        var models: [AgentHostModel] = []
        var didLoadModels = false
        if supportsPiWorkCapability(.modelsList) {
            do {
                models = try await service.listModels(requestID: UUID().uuidString)
                didLoadModels = true
            } catch where Self.isMethodNotFound(error) {
                models = []
            }
        }
        let sessions = try await listedSessions
        let sortedSessions = Self.sortedSessionSummaries(sessions)
        if didLoadModels {
            availableModels = models
        }
        // Only preserve rows the user is looking at right now (a draft created
        // before the listing returned, or the selected conversation). Rows that
        // only exist in the previous listing stay authoritative from the host,
        // so a session deleted on disk — or a draft whose host session was
        // closed — cannot linger forever as an unopenable row.
        if profile == .chat {
            chatSessions = Self.mergedSessionSummaries(
                remote: sortedSessions,
                existing: chatSessions.filter { keepsLocalRow($0.id) }
            )
        } else {
            workSessionsByProjectPath[cwd] = Self.mergedSessionSummaries(
                remote: sortedSessions,
                existing: (workSessionsByProjectPath[cwd] ?? []).filter {
                    keepsLocalRow($0.id)
                }
            )
        }
    }

    /// A row may come from local state instead of the host catalog only while
    /// this process still owns a record for it *and* the user is on it. Anything
    /// else has to be backed by a session file the host can open, otherwise
    /// clicking the row can only fail with `session_not_found`.
    private func keepsLocalRow(_ sessionId: String) -> Bool {
        records[sessionId] != nil && selectedSessionIds.contains(sessionId)
    }

    /// Bootstrap can finish after a draft was created (or after a local cache
    /// entry was inserted). Keep those local rows instead of letting a stale
    /// directory listing erase the session the user is looking at.
    static func mergedSessionSummaries(
        remote: [AgentHostSessionSummary],
        existing: [AgentHostSessionSummary]
    ) -> [AgentHostSessionSummary] {
        guard !existing.isEmpty else { return sortedSessionSummaries(remote) }
        var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for session in remote {
            byID[session.id] = session
        }
        return sortedSessionSummaries(Array(byID.values))
    }

    private static func sortedSessionSummaries(
        _ sessions: [AgentHostSessionSummary]
    ) -> [AgentHostSessionSummary] {
        sessions.sorted { lhs, rhs in
            lhs.modifiedAt == rhs.modifiedAt ? lhs.id < rhs.id : lhs.modifiedAt > rhs.modifiedAt
        }
    }

    /// Show a historical session from a read-only transcript before the full
    /// Agent runtime is attached. The expensive resource loader runs in the
    /// background, so clicking a session does not wait for extensions or MCP.
    func openSessionWithPreview(
        _ summary: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?,
        selectSession: Bool = true,
        performanceTraceID: UUID? = nil
    ) async throws {
        do {
            try await start()
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .hostReady)
            }
            if let record = records[summary.id] {
                touchSession(summary.id)
                if let performanceTraceID {
                    performanceTracer.mark(traceID: performanceTraceID, stage: .cacheHit)
                }
                if selectSession {
                    select(summary.id, profile: record.profile, cwd: record.descriptor.cwd)
                    if let performanceTraceID {
                        performanceTracer.mark(traceID: performanceTraceID, stage: .selectionCommitted)
                    }
                }
                return
            }
            guard summary.path.hasPrefix("/") else {
                try await openSession(
                    summary,
                    profile: profile,
                    sessionDirectory: sessionDirectory,
                    selectSession: selectSession,
                    performanceTraceID: performanceTraceID
                )
                return
            }
            let snapshot: AgentHostSessionSnapshotResult
            do {
                snapshot = try await service.previewSession(
                    path: summary.path,
                    sessionDirectory: sessionDirectory,
                    profile: profile,
                    requestID: UUID().uuidString
                )
            } catch where Self.isMethodNotFound(error) {
                // Older hosts do not expose the preview RPC.
                try await openSession(
                    summary,
                    profile: profile,
                    sessionDirectory: sessionDirectory,
                    selectSession: selectSession,
                    performanceTraceID: performanceTraceID
                )
                return
            }
            if let performanceTraceID {
                performanceTracer.mark(
                    traceID: performanceTraceID,
                    stage: .previewCompleted,
                    messageCount: snapshot.messages.count,
                    hasEarlierMessages: snapshot.history?.hasMore
                )
            }
            var record = await project(
                snapshot: snapshot,
                profile: profile,
                sessionDirectory: sessionDirectory
            )
            record.attachmentState = .attaching
            if record.model == nil {
                record.model = previewModelSeed()
            }
            reducer.apply(record)
            if let performanceTraceID {
                performanceTracer.mark(
                    traceID: performanceTraceID,
                    stage: .projectionCompleted,
                    transcriptCount: record.transcript.count
                )
            }
            touchSession(record.id)
            if selectSession {
                select(record.id, profile: profile, cwd: record.descriptor.cwd)
                if let performanceTraceID {
                    performanceTracer.mark(traceID: performanceTraceID, stage: .selectionCommitted)
                }
            }
            publishReducerState()
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .storePublished)
            }
            startAttachment(
                summary: summary,
                profile: profile,
                sessionDirectory: sessionDirectory
            )
            await trimSessionCache(protecting: [record.id])
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .cacheTrimCompleted)
            }
        } catch {
            if let performanceTraceID {
                performanceTracer.fail(traceID: performanceTraceID)
            }
            throw error
        }
    }

    private func previewModelSeed() -> AgentHostModel? {
        if let model = selectedSessionIds.compactMap({ records[$0]?.model }).first {
            return model
        }
        return availableModels.first
    }

    private func startAttachment(
        summary: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?
    ) {
        attachTasks[summary.id]?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.attachTasks[summary.id] = nil }
            do {
                let openResult = try await self.service.openSession(
                    sessionId: summary.id,
                    cwd: summary.cwd,
                    sessionDirectory: sessionDirectory,
                    profile: profile,
                    path: summary.path,
                    requestID: UUID().uuidString
                )
                try Task.checkCancellation()
                var snapshot: AgentHostSessionSnapshotResult?
                if self.supportsPiWorkCapability(.sessionSnapshot) {
                    do {
                        snapshot = try await self.service.snapshot(
                            sessionId: summary.id,
                            requestID: UUID().uuidString
                        )
                    } catch where Self.isMethodNotFound(error) {
                        snapshot = nil
                    }
                }
                try Task.checkCancellation()
                guard self.reducer.records[summary.id] != nil else { return }
                if let snapshot {
                    var record = await self.project(
                        snapshot: snapshot,
                        profile: profile,
                        sessionDirectory: sessionDirectory
                    )
                    record.attachmentState = .attached
                    self.reducer.apply(record)
                } else {
                    self.reducer.applyACPState(
                        self.normalizedACPState(openResult.acpState),
                        sessionId: summary.id
                    )
                    if var record = self.reducer.records[summary.id] {
                        record.attachmentState = .attached
                        self.reducer.apply(record)
                    }
                }
                self.mergeAvailableModels(
                    self.normalizedACPState(openResult.acpState).availableModels
                )
                self.publishReducerState()
            } catch is CancellationError {
                // The record was evicted or the store stopped.
            } catch {
                guard var record = self.reducer.records[summary.id] else { return }
                let message = String(describing: error)
                record.attachmentState = .failed(message)
                record.errorMessage = message
                self.reducer.apply(record)
                self.publishReducerState()
            }
        }
        attachTasks[summary.id] = task
    }

    func openSession(
        _ summary: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?,
        selectSession: Bool = true,
        performanceTraceID: UUID? = nil
    ) async throws {
        var provisionalSessionID: String?
        do {
            try await start()
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .hostReady)
            }
            if let record = records[summary.id] {
                touchSession(summary.id)
                if let performanceTraceID {
                    performanceTracer.mark(traceID: performanceTraceID, stage: .cacheHit)
                }
                if selectSession {
                    select(summary.id, profile: record.profile, cwd: record.descriptor.cwd)
                    if let performanceTraceID {
                        performanceTracer.mark(
                            traceID: performanceTraceID,
                            stage: .selectionCommitted
                        )
                    }
                }
                return
            }
            reducer.apply(
                SessionStoreReducer.project(
                    summary: summary,
                    profile: profile,
                    sessionDirectory: sessionDirectory
                )
            )
            provisionalSessionID = summary.id
            // The host can open the file directly and skip scanning every
            // session in the project. Opaque summaries use the session id as a
            // placeholder path, so only forward real absolute paths.
            let sessionPath = summary.path.hasPrefix("/") ? summary.path : nil
            let openResult: AgentHostSessionOpenResult
            do {
                openResult = try await service.openSession(
                    sessionId: summary.id,
                    cwd: summary.cwd,
                    sessionDirectory: sessionDirectory,
                    profile: profile,
                    path: sessionPath,
                    requestID: UUID().uuidString
                )
            } catch AgentHostClientError.requestTimedOut {
                openResult = try await service.openSession(
                    sessionId: summary.id,
                    cwd: summary.cwd,
                    sessionDirectory: sessionDirectory,
                    profile: profile,
                    path: sessionPath,
                    requestID: UUID().uuidString
                )
            }
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .openRPCCompleted)
            }
            var snapshot: AgentHostSessionSnapshotResult?
            if supportsPiWorkCapability(.sessionSnapshot) {
                do {
                    snapshot = try await service.snapshot(
                        sessionId: summary.id,
                        requestID: UUID().uuidString
                    )
                } catch where Self.isMethodNotFound(error) {
                    snapshot = nil
                }
            }
            if let performanceTraceID {
                performanceTracer.mark(
                    traceID: performanceTraceID,
                    stage: .snapshotCompleted,
                    messageCount: snapshot?.messages.count,
                    hasEarlierMessages: snapshot?.history?.hasMore
                )
            }
            if let snapshot {
                reducer.apply(
                    await project(
                        snapshot: snapshot,
                        profile: profile,
                        sessionDirectory: sessionDirectory
                    )
                )
            } else {
                reducer.applyACPState(
                    normalizedACPState(openResult.acpState),
                    sessionId: summary.id
                )
            }
            guard let projectedRecord = reducer.records[summary.id] else {
                throw SessionStoreError.sessionNotOpen(summary.id)
            }
            mergeAvailableModels(normalizedACPState(openResult.acpState).availableModels)
            if let performanceTraceID {
                performanceTracer.mark(
                    traceID: performanceTraceID,
                    stage: .projectionCompleted,
                    transcriptCount: projectedRecord.transcript.count
                )
            }
            touchSession(projectedRecord.id)
            if selectSession {
                select(
                    projectedRecord.id,
                    profile: profile,
                    cwd: projectedRecord.descriptor.cwd
                )
                if let performanceTraceID {
                    performanceTracer.mark(
                        traceID: performanceTraceID,
                        stage: .selectionCommitted
                    )
                }
            }
            publishReducerState()
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .storePublished)
            }
            await trimSessionCache(protecting: [projectedRecord.id])
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .cacheTrimCompleted)
            }
            provisionalSessionID = nil
        } catch {
            if let provisionalSessionID {
                cancelHistoryLoad(sessionID: provisionalSessionID)
                reducer.remove(sessionId: provisionalSessionID)
                publishReducerState()
            }
            if let performanceTraceID {
                performanceTracer.fail(traceID: performanceTraceID)
            }
            throw error
        }
    }

    func exportHTMLReport(
        _ summary: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?,
        downloadsDirectory: URL? = nil
    ) async throws -> URL {
        try await start()
        guard supportsPiWorkCapability(.sessionExportHTML) else {
            throw AgentHostServiceError.missingPiWorkCapability(.sessionExportHTML)
        }
        let destinationDirectory: URL
        if let downloadsDirectory {
            destinationDirectory = downloadsDirectory
        } else if let downloadsDirectory = FileManager.default.urls(
            for: .downloadsDirectory,
            in: .userDomainMask
        ).first {
            destinationDirectory = downloadsDirectory
        } else {
            throw SessionStoreError.downloadsDirectoryUnavailable
        }
        let outputURL = try SessionHTMLReportDestination.makeURL(
            for: summary,
            downloadsDirectory: destinationDirectory,
            now: now()
        )
        let result = try await service.exportHTML(
            sessionId: summary.id,
            path: summary.path,
            sessionDirectory: sessionDirectory,
            profile: profile,
            outputPath: outputURL.path,
            requestID: UUID().uuidString
        )
        guard result.sessionId == summary.id else {
            throw SessionStoreError.exportedReportMismatch(summary.id)
        }
        let exportedURL = URL(fileURLWithPath: result.path).standardizedFileURL
        guard exportedURL == outputURL.standardizedFileURL else {
            throw SessionStoreError.exportedReportMismatch(summary.id)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: exportedURL.path,
            isDirectory: &isDirectory
        ), !isDirectory.boolValue else {
            throw SessionStoreError.exportedReportMissing(exportedURL.path)
        }
        return exportedURL
    }

    func selectOpenSession(
        sessionId: String,
        profile: AgentHostSessionProfile,
        cwd: String
    ) throws {
        guard let record = records[sessionId],
              record.profile == profile,
              record.descriptor.cwd == cwd else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        touchSession(sessionId)
        select(sessionId, profile: profile, cwd: cwd)
    }

    /// Pages backward until `messageID` is part of the loaded transcript, or
    /// the start is reached. The prompt rail uses this before jumping to a
    /// prompt the bounded window has not loaded yet.
    func loadEarlierMessages(
        sessionId: String,
        untilMessageID messageID: String,
        maximumPages: Int = 64
    ) async throws -> Bool {
        for _ in 0..<maximumPages {
            try Task.checkCancellation()
            if reducer.records[sessionId]?.messages.contains(where: { $0.id == messageID }) == true {
                return true
            }
            guard let record = reducer.records[sessionId], record.hasEarlierMessages else {
                return false
            }
            let loaded = try await loadEarlierMessages(sessionId: sessionId)
            if loaded == 0 {
                return reducer.records[sessionId]?.messages.contains(where: { $0.id == messageID }) == true
            }
        }
        return reducer.records[sessionId]?.messages.contains(where: { $0.id == messageID }) == true
    }

    func loadEarlierMessages(sessionId: String) async throws -> Int {
        guard !isStopped else { throw AgentHostServiceError.stopped }
        // The preview cursor belongs to the read-only projection. Wait for the
        // live handle before paging so the host has a registered session.
        if let attach = attachTasks[sessionId] { await attach.value }
        // A foreground wheel can join a prefetch. Share both the RPC and the
        // merge, rather than returning zero or prepending the same page twice.
        if let pending = historyLoads[sessionId] { return try await pending.task.value }
        guard let record = reducer.records[sessionId],
              record.attachmentState == .attached else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        guard record.hasEarlierMessages, let cursor = record.historyCursor else { return 0 }
        guard supportsPiWorkCapability(.sessionTranscriptPage) else {
            throw AgentHostServiceError.missingPiWorkCapability(.sessionTranscriptPage)
        }
        let revision = record.historyRevision
        let id = UUID()
        let request = Task<Int, Error> { [weak self] in
            guard let self else { throw AgentHostServiceError.stopped }
            defer { if self.historyLoads[sessionId]?.id == id { self.historyLoads[sessionId] = nil } }
            let page = try await self.service.transcriptPage(sessionId: sessionId, cursor: cursor,
                limit: TranscriptWindow.batchSize, requestID: UUID().uuidString)
            try Task.checkCancellation()
            guard !self.isStopped else { throw AgentHostServiceError.stopped }
            guard page.sessionId == sessionId,
                  self.reducer.records[sessionId]?.historyRevision == revision,
                  self.reducer.records[sessionId]?.historyRevision == page.revision,
                  self.reducer.records[sessionId]?.historyCursor == cursor,
                  !page.hasMore || (page.nextCursor != nil && page.nextCursor != cursor) else {
                throw SessionStoreError.historyChanged(sessionId)
            }
            let loaded = self.reducer.prependTranscriptPage(page)
            self.publishReducerState()
            return loaded
        }
        historyLoads[sessionId] = HistoryLoad(id: id, task: request)
        return try await request.value
    }

    private func cancelHistoryLoad(sessionID: String) {
        historyLoads.removeValue(forKey: sessionID)?.task.cancel()
    }

    private func cancelAttachment(sessionID: String) {
        attachTasks.removeValue(forKey: sessionID)?.cancel()
    }

    /// Insert a local row before the host has created the session. The host is
    /// asked to use this id, so the provisional record can be replaced in place
    /// without remapping the selection or the composer draft.
    @discardableResult
    func beginProvisionalDraft(
        sessionId: String,
        cwd: String,
        sessionDirectory: String?,
        profile: AgentHostSessionProfile,
        model: AgentHostModel? = nil
    ) -> SessionRecord {
        let timestamp = Self.timestamp(from: now())
        let summary = AgentHostSessionSummary(
            id: sessionId,
            path: sessionId,
            cwd: cwd,
            title: "New Session",
            firstMessage: "",
            messageCount: 0,
            createdAt: timestamp,
            modifiedAt: timestamp
        )
        var record = SessionStoreReducer.project(
            summary: summary,
            profile: profile,
            sessionDirectory: sessionDirectory
        )
        record.model = model
        record.accessMode = profile == .chat ? .none : .full
        reducer.apply(record)
        touchSession(sessionId)
        appendSummaryIfNeeded(summary, profile: profile, cwd: cwd)
        select(sessionId, profile: profile, cwd: cwd)
        publishReducerState()
        return records[sessionId] ?? record
    }

    func discardProvisionalDraft(
        sessionId: String,
        cwd: String,
        profile: AgentHostSessionProfile,
        previousChatSessionID: String?,
        previousWorkSessionID: String?
    ) {
        reducer.remove(sessionId: sessionId)
        selectedSessionIds.remove(sessionId)
        sessionRecency.removeAll { $0 == sessionId }
        if profile == .chat {
            chatSessions.removeAll { $0.id == sessionId }
            if selectedChatSessionId == sessionId {
                if let previousChatSessionID, records[previousChatSessionID] != nil {
                    selectedChatSessionId = previousChatSessionID
                    selectedSessionIds.insert(previousChatSessionID)
                } else {
                    selectedChatSessionId = nil
                }
            }
        } else {
            workSessionsByProjectPath[cwd]?.removeAll { $0.id == sessionId }
            if selectedWorkSessionIdByProjectPath[cwd] == sessionId {
                if let previousWorkSessionID, records[previousWorkSessionID] != nil {
                    selectedWorkSessionIdByProjectPath[cwd] = previousWorkSessionID
                    selectedSessionIds.insert(previousWorkSessionID)
                } else {
                    selectedWorkSessionIdByProjectPath.removeValue(forKey: cwd)
                }
            }
        }
        publishReducerState()
    }

    @discardableResult
    func createDraft(
        cwd: String,
        sessionDirectory: String?,
        profile: AgentHostSessionProfile,
        sessionId: String? = nil,
        selectSession: Bool = true,
        performanceTraceID: UUID? = nil
    ) async throws -> SessionRecord {
        do {
            try Task.checkCancellation()
            try await start()
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .hostReady)
            }
            let result = try await service.createDraft(
                cwd: cwd,
                sessionDirectory: sessionDirectory,
                profile: profile,
                sessionId: sessionId,
                requestID: UUID().uuidString
            )
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .draftRPCCompleted)
            }
            let summary = result.session
            let acpState = normalizedACPState(result.acpState)
            let projectedRecord: SessionRecord
            if supportsPiWorkCapability(.sessionSnapshot) {
                do {
                    let snapshot = try await service.snapshot(
                        sessionId: summary.id,
                        requestID: UUID().uuidString
                    )
                    if let performanceTraceID {
                        performanceTracer.mark(
                            traceID: performanceTraceID,
                            stage: .snapshotCompleted,
                            messageCount: snapshot.messages.count,
                            hasEarlierMessages: snapshot.history?.hasMore
                        )
                    }
                    projectedRecord = await project(
                        snapshot: snapshot,
                        profile: profile,
                        sessionDirectory: sessionDirectory
                    )
                } catch where Self.isMethodNotFound(error) {
                    if let performanceTraceID {
                        performanceTracer.mark(traceID: performanceTraceID, stage: .snapshotCompleted)
                    }
                    projectedRecord = SessionStoreReducer.project(
                        summary: summary,
                        profile: profile,
                        sessionDirectory: sessionDirectory,
                        acpState: acpState
                    )
                }
            } else {
                if let performanceTraceID {
                    performanceTracer.mark(traceID: performanceTraceID, stage: .snapshotCompleted)
                }
                projectedRecord = SessionStoreReducer.project(
                    summary: summary,
                    profile: profile,
                    sessionDirectory: sessionDirectory,
                    acpState: acpState
                )
            }
            try Task.checkCancellation()
            if let performanceTraceID {
                performanceTracer.mark(
                    traceID: performanceTraceID,
                    stage: .projectionCompleted,
                    transcriptCount: projectedRecord.transcript.count
                )
            }
            mergeAvailableModels(acpState.availableModels)
            reducer.apply(projectedRecord)
            touchSession(projectedRecord.id)
            appendSummaryIfNeeded(summary, profile: profile, cwd: cwd)
            if selectSession {
                select(summary.id, profile: profile, cwd: cwd)
                if let performanceTraceID {
                    performanceTracer.mark(traceID: performanceTraceID, stage: .selectionCommitted)
                }
            }
            publishReducerState()
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .storePublished)
            }
            await trimSessionCache(protecting: [projectedRecord.id])
            if let performanceTraceID {
                performanceTracer.mark(traceID: performanceTraceID, stage: .cacheTrimCompleted)
            }
            guard let record = records[summary.id] else {
                throw SessionStoreError.sessionNotOpen(summary.id)
            }
            if let performanceTraceID {
                performanceTracer.finishDraft(
                    traceID: performanceTraceID,
                    transcriptCount: record.transcript.count
                )
            }
            return record
        } catch {
            if let performanceTraceID {
                performanceTracer.fail(traceID: performanceTraceID)
            }
            throw error
        }
    }

    func slashCommands(sessionId: String) async throws -> [AgentHostSlashCommand] {
        guard let record = records[sessionId] else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        if let commands = record.acpState.availableCommands {
            return commands.map {
                AgentHostSlashCommand(
                    name: $0.name,
                    description: $0.description,
                    source: .agent
                )
            }
        }
        guard supportsPiWorkCapability(.sessionCommands) else { return [] }
        return try await service.listSlashCommands(
            sessionId: sessionId,
            requestID: UUID().uuidString
        )
    }

    func toolOutput(sessionId: String, toolCallId: String) async throws -> String {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        guard supportsPiWorkCapability(.sessionToolOutput) else {
            throw AgentHostServiceError.missingPiWorkCapability(.sessionToolOutput)
        }
        return try await service.toolOutput(
            sessionId: sessionId,
            toolCallId: toolCallId,
            requestID: UUID().uuidString
        ).output
    }

    func gitBranches(cwd: String) async throws -> AgentHostGitBranchesResult {
        try await start()
        guard supportsPiWorkCapability(.gitBranches) else { return .unavailable }
        return try await service.gitBranches(
            cwd: cwd,
            requestID: UUID().uuidString
        )
    }

    func setGitBranch(_ branch: String, sessionId: String) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        guard supportsPiWorkCapability(.sessionSetGitBranch) else {
            throw AgentHostServiceError.missingPiWorkCapability(.sessionSetGitBranch)
        }
        let result = try await service.setGitBranch(
            sessionId: sessionId,
            branch: branch,
            requestID: UUID().uuidString
        )
        reducer.setGitBranch(sessionId: result.sessionId, branch: result.branch)
        publishReducerState()
    }

    @discardableResult
    func submitPrompt(
        sessionId: String,
        text: String,
        images: [AgentHostPromptImage] = []
    ) async throws -> String {
        // A prompt entered while the preview is still attaching is queued
        // here: the composer shows its submitting state until the live handle
        // exists, then the optimistic message and RPC proceed in order.
        if let attach = attachTasks[sessionId] { await attach.value }
        guard let record = records[sessionId],
              record.attachmentState == .attached else {
            throw SessionStoreError.sessionAttachmentFailed(sessionId)
        }
        let turnId = UUID().uuidString
        let effects = reducer.submitPrompt(
            sessionId: sessionId,
            turnId: turnId,
            text: text,
            images: images,
            timestamp: Self.timestamp(from: now())
        )
        guard reducer.records[sessionId]?.activeTurnId == turnId else {
            throw SessionStoreError.sessionBusy(sessionId)
        }
        for case .renameSession(let sessionId, let title) in effects {
            updateSummaryTitle(sessionId: sessionId, title: title)
        }
        publishReducerState()
        // Persist the optimistic title independently of the potentially long-running turn.
        if !effects.isEmpty {
            Task { [weak self] in
                await self?.process(effects)
            }
        }

        do {
            let accepted = try await service.prompt(
                sessionId: sessionId,
                turnId: turnId,
                text: text,
                images: images,
                requestID: UUID().uuidString
            )
            reducer.promptCompleted(sessionId: accepted.sessionId, turnId: accepted.turnId)
            publishReducerState()
            return turnId
        } catch {
            reducer.promptFailed(
                sessionId: sessionId,
                turnId: turnId,
                message: String(describing: error)
            )
            publishReducerState()
            throw error
        }
    }

    func enqueueInput(
        sessionId: String, text: String, images: [AgentHostPromptImage],
        behavior: RunningMessageBehavior
    ) async throws {
        guard let record = records[sessionId] else { throw SessionStoreError.sessionNotOpen(sessionId) }
        guard record.runState == .running else { throw SessionStoreError.sessionBusy(sessionId) }
        _ = try await service.enqueueInput(AgentHostEnqueueInputParameters(
            sessionId: sessionId, inputId: UUID().uuidString, text: text,
            images: images, runningBehavior: behavior))
    }

    func compact(sessionId: String, instructions: String? = nil) async throws {
        guard let record = records[sessionId] else { throw SessionStoreError.sessionNotOpen(sessionId) }
        guard record.runState == .idle || record.runState == .failed,
              record.compaction == nil else { throw SessionStoreError.sessionBusy(sessionId) }
        guard supportsCompaction else { throw AgentHostServiceError.missingPiWorkCapability(.sessionCompact) }
        try await service.compact(sessionId: sessionId, instructions: instructions)
    }

    func cancelCompaction(sessionId: String) async throws {
        try await service.cancelCompaction(sessionId: sessionId)
    }

    func recoverDraft(sessionId: String, text: String, images: [AgentHostPromptImage], behavior: RunningMessageBehavior) {
        reducer.recoverInputs([AgentHostQueuedInput(id: UUID().uuidString, text: text, images: images, behavior: behavior)], sessionId: sessionId)
        publishReducerState()
    }

    func clearInputQueue(sessionId: String) async throws {
        let result = try await service.clearInputQueue(sessionId: sessionId)
        reducer.recoverInputs(result.inputs, sessionId: sessionId)
        publishReducerState()
    }

    func removeRecoveredInput(_ id: String, sessionId: String) {
        reducer.removeRecoveredInput(id, sessionId: sessionId)
        publishReducerState()
    }

    func abortSession(sessionId: String) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        reducer.recoverInputs(records[sessionId]?.queuedInputs ?? [], sessionId: sessionId)
        reducer.requestAbort(sessionId: sessionId)
        guard reducer.records[sessionId]?.runState == .stopping else {
            throw SessionStoreError.sessionBusy(sessionId)
        }
        publishReducerState()
        do {
            // Input extensions may be awaiting a form during preflight. Release those
            // requests before stopping, otherwise the pending enqueue cannot drain.
            for request in records[sessionId]?.pendingElicitations ?? [] {
                try await resolveElicitation(sessionId: sessionId, requestId: request.id, response: .cancel)
            }
            _ = try await service.abort(
                sessionId: sessionId,
                requestID: UUID().uuidString
            )
        } catch {
            await repairSnapshot(sessionId: sessionId)
            throw error
        }
    }

    func selectModel(_ model: AgentHostModel, sessionId: String) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        let result = try await service.setModel(
            sessionId: sessionId,
            provider: model.provider,
            modelId: model.id,
            requestID: UUID().uuidString
        )
        reducer.selectModel(
            sessionId: sessionId,
            model: model,
            contextUsage: result.contextUsage,
            thinkingLevel: result.thinkingLevel,
            availableThinkingLevels: result.availableThinkingLevels,
            modelOptions: result.modelOptions
        )
        publishReducerState()
    }

    func selectModelOption(
        _ option: AgentHostModelOption,
        enabled: Bool,
        sessionId: String
    ) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        let result = try await service.setModelOption(
            sessionId: sessionId,
            option: option,
            enabled: enabled,
            requestID: UUID().uuidString
        )
        reducer.selectModelOption(
            sessionId: result.sessionId,
            model: records[sessionId]?.model ?? result.model,
            contextUsage: result.contextUsage,
            modelOptions: result.modelOptions
        )
        publishReducerState()
    }

    func selectThinkingLevel(
        _ thinkingLevel: AgentHostThinkingLevel,
        sessionId: String
    ) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        let result = try await service.setThinkingLevel(
            sessionId: sessionId,
            thinkingLevel: thinkingLevel,
            requestID: UUID().uuidString
        )
        reducer.selectThinkingLevel(
            sessionId: sessionId,
            thinkingLevel: result.thinkingLevel,
            availableThinkingLevels: result.availableThinkingLevels
        )
        publishReducerState()
    }

    func selectConfigOption(
        _ option: AgentHostACPSetConfigOptionResult.ConfigOption,
        value: AgentHostACPSetConfigOptionResult.ConfigOption.Value,
        sessionId: String
    ) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        let result = try await service.setConfigOption(
            sessionId: sessionId,
            configId: option.id,
            value: value,
            requestID: UUID().uuidString
        )
        reducer.applyACPState(normalizedACPState(result.acpState), sessionId: sessionId)
        publishReducerState()
    }

    func selectSessionMode(_ modeId: String, sessionId: String) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        try await service.setSessionMode(
            sessionId: sessionId,
            modeId: modeId,
            requestID: UUID().uuidString
        )
        reducer.selectSessionMode(sessionId: sessionId, modeId: modeId)
        publishReducerState()
    }

    func selectAccessMode(
        _ accessMode: AgentHostAccessMode,
        sessionId: String
    ) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        let result = try await service.setAccessMode(
            sessionId: sessionId,
            accessMode: accessMode,
            requestID: UUID().uuidString
        )
        reducer.selectAccessMode(
            sessionId: result.sessionId,
            accessMode: result.accessMode
        )
        publishReducerState()
    }

    func resolveApproval(
        sessionId: String,
        requestId: String,
        decision: AgentHostApprovalDecision
    ) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        let result = try await service.resolveApproval(
            sessionId: sessionId,
            requestId: requestId,
            decision: decision,
            requestID: UUID().uuidString
        )
        reducer.resolveApproval(
            sessionId: result.sessionId,
            requestId: result.requestId
        )
        publishReducerState()
    }

    func resolveElicitation(
        sessionId: String?,
        requestId: String,
        response: AgentHostACPElicitationResponse
    ) async throws {
        if let sessionId, records[sessionId] == nil {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        try await service.resolveElicitation(
            sessionId: sessionId,
            requestId: requestId,
            response: response,
            requestID: UUID().uuidString
        )
        if let sessionId {
            reducer.resolveElicitation(sessionId: sessionId, requestId: requestId)
            publishReducerState()
        } else {
            pendingElicitations.removeAll { $0.id == requestId }
        }
    }

    func closeSession(sessionId: String) async throws {
        guard records[sessionId] != nil else {
            throw SessionStoreError.sessionNotOpen(sessionId)
        }
        _ = try await service.closeSession(
            sessionId: sessionId,
            requestID: UUID().uuidString
        )
        cancelHistoryLoad(sessionID: sessionId)
        cancelAttachment(sessionID: sessionId)
        reducer.remove(sessionId: sessionId)
        selectedSessionIds.remove(sessionId)
        if selectedChatSessionId == sessionId {
            selectedChatSessionId = nil
        }
        selectedWorkSessionIdByProjectPath = selectedWorkSessionIdByProjectPath.filter {
            $0.value != sessionId
        }
        publishReducerState()
    }

    func deleteSession(
        _ summary: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?
    ) async throws {
        try await start()
        _ = try await service.deleteSession(
            sessionId: summary.id,
            cwd: summary.cwd,
            sessionDirectory: sessionDirectory,
            requestID: UUID().uuidString
        )
        cancelHistoryLoad(sessionID: summary.id)
        cancelAttachment(sessionID: summary.id)
        reducer.remove(sessionId: summary.id)
        selectedSessionIds.remove(summary.id)
        if profile == .chat {
            chatSessions.removeAll { $0.id == summary.id }
            if selectedChatSessionId == summary.id {
                selectedChatSessionId = nil
            }
        } else {
            workSessionsByProjectPath[summary.cwd]?.removeAll { $0.id == summary.id }
            if selectedWorkSessionIdByProjectPath[summary.cwd] == summary.id {
                selectedWorkSessionIdByProjectPath[summary.cwd] = nil
            }
        }
        publishReducerState()
    }

    func deleteWorkSessions(
        cwd: String,
        sessionDirectory: String?
    ) async throws {
        try await start()
        let sessions = try await service.listSessions(
            cwd: cwd,
            sessionDirectory: sessionDirectory,
            requestID: UUID().uuidString
        )
        for session in sessions where session.cwd == cwd {
            try await deleteSession(
                session,
                profile: .work,
                sessionDirectory: sessionDirectory
            )
        }
        workSessionsByProjectPath[cwd] = nil
        selectedWorkSessionIdByProjectPath[cwd] = nil
    }

    func stop() async {
        guard !isStopped else { return }
        isStopped = true
        for load in historyLoads.values { load.task.cancel() }
        historyLoads.removeAll()
        for task in attachTasks.values { task.cancel() }
        attachTasks.removeAll()
        // Preserve the last received text, and leave no delayed UI work alive.
        publishReducerState()
        eventTask?.cancel()
        lifecycleTask?.cancel()
        eventTask = nil
        lifecycleTask = nil
        await service.stop()
        connectionState = .disconnected
    }

    private func beginObserving() async {
        guard !didBeginObserving else { return }
        didBeginObserving = true
        let events = await service.events()
        let lifecycles = await service.lifecycleEvents()
        eventTask = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { return }
                await self?.receive(event)
            }
        }
        lifecycleTask = Task { [weak self] in
            for await lifecycle in lifecycles {
                guard !Task.isCancelled else { return }
                await self?.receive(lifecycle)
            }
        }
    }

    private func receive(_ event: AgentHostServerEvent) async {
        if case .modelsChanged = event, supportsPiWorkCapability(.modelsList) {
            if let models = try? await service.listModels(requestID: UUID().uuidString) {
                availableModels = models
            }
            return
        }
        if case .elicitationRequested(let request) = event, request.sessionId == nil {
            if let index = pendingElicitations.firstIndex(where: { $0.id == request.id }) {
                pendingElicitations[index] = request
            } else {
                pendingElicitations.append(request)
            }
            return
        }
        let identity = reducer.eventIdentity(event)
        #if DEBUG || TRANSCRIPT_ACCEPTANCE
        if let identity {
            SessionStoreDiagnostics.shared.recordReceived(
                sessionID: identity.sessionId, sequence: identity.sequence)
        }
        #endif
        let textUpdate = SessionTextUpdateIdentity(event)
        let wasExistingText = textUpdate.map { $0.sequence > 0 && $0.matches(reducer.records[$0.sessionID], sequence: $0.sequence - 1) } ?? false
        let previousCount = identity.flatMap { reducer.records[$0.sessionId]?.transcript.count }
        let effects = reducer.receive(event, timestamp: Self.timestamp(from: now()))
        #if DEBUG || TRANSCRIPT_ACCEPTANCE
        if let identity {
            SessionStoreDiagnostics.shared.recordProcessed(
                sessionID: identity.sessionId,
                sequence: reducer.records[identity.sessionId]?.lastSequence)
        }
        #endif
        if let identity {
            if let textUpdate, wasExistingText,
               textUpdate.matches(reducer.records[identity.sessionId], sequence: identity.sequence),
               previousCount == reducer.records[identity.sessionId]?.transcript.count {
                pendingTextUpdates[identity.sessionId, default: []].insert(textUpdate.messageID)
            } else {
                pendingStructuralUpdates.insert(identity.sessionId)
            }
        }
        if case .sessionInfoChanged(let payload) = event,
           let title = payload.title {
            updateSummaryTitle(sessionId: payload.sessionId, title: title)
        }
        if case .sessionConfigOptionsChanged(let payload) = event {
            mergeAvailableModels(
                normalizedACPState(
                    AgentHostACPSessionState(configOptions: payload.configOptions)
                ).availableModels
            )
        }
        if event.coalescesTranscriptPresentation {
            scheduleStreamingPublish()
        } else {
            // Completion, errors, approvals and configuration changes are never delayed.
            publishReducerState()
        }
        await process(effects)
    }

    private func receive(_ event: AgentHostServiceLifecycleEvent) async {
        switch event {
        case .connected(let generation, let hello):
            piWorkCapabilities = hello.piWorkCapabilities
            supportsACPImagePrompts = hello.acpCapabilities.promptImages
            connectionState = .connected(generation: generation)
        case .disconnected:
            connectionState = .disconnected
        case .restarted(let generation, let hello):
            piWorkCapabilities = hello.piWorkCapabilities
            supportsACPImagePrompts = hello.acpCapabilities.promptImages
            connectionState = .connected(generation: generation)
            await recoverSelectedSessions()
        }
    }

    private func process(_ effects: [SessionStoreEffect]) async {
        for effect in effects {
            switch effect {
            case .requestSnapshot(let sessionId):
                await repairSnapshot(sessionId: sessionId)
            case .renameSession(let sessionId, let title):
                guard supportsPiWorkCapability(.sessionRename),
                      reducer.records[sessionId]?.descriptor.title == title else { continue }
                do {
                    _ = try await service.renameSession(
                        sessionId: sessionId,
                        title: title,
                        requestID: UUID().uuidString
                    )
                } catch {
                    // The optimistic local title remains useful; a later list refresh reconciles it.
                }
            }
        }
    }

    private func repairSnapshot(sessionId: String) async {
        guard supportsPiWorkCapability(.sessionSnapshot),
              let record = reducer.records[sessionId],
              snapshotRequestsInFlight.insert(sessionId).inserted else {
            return
        }
        defer { snapshotRequestsInFlight.remove(sessionId) }
        do {
            let snapshot = try await service.snapshot(
                sessionId: sessionId,
                requestID: UUID().uuidString
            )
            let projectedRecord = await project(
                snapshot: snapshot,
                profile: record.profile,
                sessionDirectory: record.sessionDirectory
            )
            if reducer.records[sessionId]?.lastSequence ?? 0 <= projectedRecord.lastSequence {
                reducer.apply(projectedRecord)
                publishReducerState()
            }
        } catch {
            // Connection lifecycle recovery will retry selected sessions after a Host restart.
        }
    }

    private func recoverSelectedSessions() async {
        let recoverable = reducer.records.values.filter { record in
            selectedSessionIds.contains(record.id)
                || record.runState == .running
                || record.runState == .submitting
                || record.runState == .stopping
        }
        for record in recoverable {
            do {
                let recordPath = record.descriptor.path.hasPrefix("/")
                    ? record.descriptor.path
                    : nil
                let result = try await service.openSession(
                    sessionId: record.id,
                    cwd: record.descriptor.cwd,
                    sessionDirectory: record.sessionDirectory,
                    profile: record.profile,
                    path: recordPath,
                    requestID: UUID().uuidString
                )
                if let modeId = record.acpState.modes?.currentModeId {
                    try await service.setSessionMode(
                        sessionId: record.id,
                        modeId: modeId,
                        requestID: UUID().uuidString
                    )
                } else if record.profile == .work {
                    _ = try await service.setAccessMode(
                        sessionId: record.id,
                        accessMode: record.accessMode,
                        requestID: UUID().uuidString
                    )
                }
                if supportsPiWorkCapability(.sessionSnapshot) {
                    let snapshot = try await service.snapshot(
                        sessionId: record.id,
                        requestID: UUID().uuidString
                    )
                    let projectedRecord = await project(
                        snapshot: snapshot,
                        profile: record.profile,
                        sessionDirectory: record.sessionDirectory
                    )
                    reducer.apply(projectedRecord)
                } else {
                    reducer.applyACPState(
                        normalizedACPState(result.acpState),
                        sessionId: record.id
                    )
                }
                publishReducerState()
            } catch {
                // Keep the last projection visible; the UI can offer an explicit retry.
            }
        }
    }

    private func select(
        _ sessionId: String,
        profile: AgentHostSessionProfile,
        cwd: String
    ) {
        selectedSessionIds.insert(sessionId)
        if profile == .chat {
            selectedChatSessionId = sessionId
        } else {
            selectedWorkSessionIdByProjectPath[cwd] = sessionId
        }
    }

    private func appendSummaryIfNeeded(
        _ summary: AgentHostSessionSummary,
        profile: AgentHostSessionProfile,
        cwd: String
    ) {
        if profile == .chat {
            if let index = chatSessions.firstIndex(where: { $0.id == summary.id }) {
                chatSessions[index] = summary
            } else {
                chatSessions.insert(summary, at: 0)
            }
            return
        }
        var sessions = workSessionsByProjectPath[cwd] ?? []
        if let index = sessions.firstIndex(where: { $0.id == summary.id }) {
            sessions[index] = summary
        } else {
            sessions.insert(summary, at: 0)
        }
        workSessionsByProjectPath[cwd] = sessions
    }

    private func scheduleStreamingPublish() {
        guard streamingPublishTask == nil, !isStopped else { return }
        // A fixed window, not a debounce: continuous output still appears regularly.
        streamingPublishTask = Task { [weak self, streamingPublishDelayNanoseconds] in
            do {
                try await Task.sleep(nanoseconds: streamingPublishDelayNanoseconds)
            } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.publishReducerState(notifyWorkspace: false)
        }
    }

    private func publishReducerState(notifyWorkspace: Bool = true) {
        streamingPublishTask?.cancel()
        streamingPublishTask = nil
        // Materialize buffered token deltas once per publication window instead
        // of copying the whole reply for every delta.
        reducer.flushStreamingText()
        let next = reducer.records
        var changedIDs = Set(records.keys).union(next.keys).filter { id in
            // Compare the sequence first, avoiding transcript equality on every delta.
            records[id]?.lastSequence != next[id]?.lastSequence || records[id] != next[id]
        }
        if isStopped { changedIDs.formUnion(streamingTranscriptIDs.keys) }
        // Clear even ignored/duplicate batches; they must not taint a later one.
        let textUpdates = pendingTextUpdates
        let structuralUpdates = pendingStructuralUpdates
        pendingTextUpdates.removeAll(keepingCapacity: true)
        pendingStructuralUpdates.removeAll(keepingCapacity: true)
        guard !changedIDs.isEmpty else { return }
        for id in changedIDs {
            streamingTranscriptIDs[id] = isStopped ? nil : next[id]?.streamingTranscriptMessageID
        }
        var contentMessageIDs: [String: Set<String>] = [:]
        if !notifyWorkspace {
            for id in changedIDs where !structuralUpdates.contains(id) {
                if let messages = textUpdates[id], !messages.isEmpty { contentMessageIDs[id] = messages }
            }
        }
        let structuralIDs = Set(changedIDs).subtracting(contentMessageIDs.keys)
        if !structuralIDs.isEmpty {
            transcriptRevision &+= 1
            for id in structuralIDs { transcriptRevisions[id] = next[id] == nil ? nil : transcriptRevision }
        }
        let transcriptUpdate = SessionTranscriptUpdate(
            structuralSessionIDs: structuralIDs, contentMessageIDs: contentMessageIDs
        )
        latestTranscriptUpdate = transcriptUpdate
        let workspaceChanged = notifyWorkspace || changedIDs.contains { id in
            records[id]?.runState != next[id]?.runState
                || records[id]?.descriptor != next[id]?.descriptor
        }
        if workspaceChanged { objectWillChange.send() }
        records = next
        if workspaceChanged { workspaceUpdatesSubject.send(Set(changedIDs)) }
        #if DEBUG || TRANSCRIPT_ACCEPTANCE
        for id in changedIDs {
            SessionStoreDiagnostics.shared.recordPublished(
                sessionID: id, sequence: next[id]?.lastSequence)
        }
        #endif
        recordsSubject.send(next)
        recordUpdatesSubject.send(Set(changedIDs))
        transcriptUpdatesSubject.send(transcriptUpdate)
    }

    private func touchSession(_ sessionId: String) {
        sessionRecency.removeAll { $0 == sessionId }
        sessionRecency.append(sessionId)
    }

    private func trimSessionCache(protecting additionalSessionIDs: Set<String> = []) async {
        let selectedSessionIDs = Set(
            [selectedChatSessionId].compactMap { $0 }
                + Array(selectedWorkSessionIdByProjectPath.values)
        )
        let runningSessionIDs = Set(
            reducer.records.values.compactMap { record in
                record.runState == .idle || record.runState == .failed ? nil : record.id
            }
        )
        // A session only gets a file once its first message is written. Closing
        // an unpersisted one removes it from the host registry with nothing on
        // disk to reopen from, which is how a sidebar row becomes permanently
        // unopenable (`Session not found`). Keep those cached; they are tiny.
        let unpersistedSessionIDs = Set(
            reducer.records.values
                .filter { !FileManager.default.fileExists(atPath: $0.descriptor.path) }
                .map(\.id)
        )
        let candidates = SessionCachePolicy.evictionCandidates(
            recency: sessionRecency.filter { reducer.records[$0] != nil },
            protectedSessionIDs: selectedSessionIDs.union(additionalSessionIDs),
            runningSessionIDs: runningSessionIDs,
            unpersistedSessionIDs: unpersistedSessionIDs,
            maximumCount: maximumCachedSessionCount
        )
        guard !candidates.isEmpty else { return }

        var didEvict = false
        for sessionId in candidates {
            cancelAttachment(sessionID: sessionId)
            do {
                _ = try await service.closeSession(
                    sessionId: sessionId,
                    requestID: UUID().uuidString
                )
                cancelHistoryLoad(sessionID: sessionId)
                reducer.remove(sessionId: sessionId)
                selectedSessionIds.remove(sessionId)
                sessionRecency.removeAll { $0 == sessionId }
                didEvict = true
            } catch {
                continue
            }
        }
        if didEvict { publishReducerState() }
    }

    /// Re-read the host catalog so the sidebar stops showing sessions that no
    /// longer exist: deleted from another window, moved to the Trash, or a draft
    /// whose host session was closed. Local rows survive only while the user is
    /// still on them (see `keepsLocalRow`).
    func reconcileSessions(
        cwd: String,
        profile: AgentHostSessionProfile,
        sessionDirectory: String? = nil
    ) async {
        guard !isStopped else { return }
        do {
            try await start()
            let listed = try await service.listSessions(
                cwd: cwd,
                sessionDirectory: sessionDirectory,
                requestID: UUID().uuidString
            )
            let remote = Self.sortedSessionSummaries(listed)
            if profile == .chat {
                chatSessions = Self.mergedSessionSummaries(
                    remote: remote,
                    existing: chatSessions.filter { keepsLocalRow($0.id) }
                )
                if let selected = selectedChatSessionId,
                   records[selected] == nil,
                   !chatSessions.contains(where: { $0.id == selected }) {
                    selectedChatSessionId = nil
                    selectedSessionIds.remove(selected)
                }
            } else {
                let rows = Self.mergedSessionSummaries(
                    remote: remote,
                    existing: (workSessionsByProjectPath[cwd] ?? []).filter {
                        keepsLocalRow($0.id)
                    }
                )
                workSessionsByProjectPath[cwd] = rows
                if let selected = selectedWorkSessionIdByProjectPath[cwd],
                   records[selected] == nil,
                   !rows.contains(where: { $0.id == selected }) {
                    selectedWorkSessionIdByProjectPath.removeValue(forKey: cwd)
                    selectedSessionIds.remove(selected)
                }
            }
            publishReducerState()
        } catch {
            // Reconciliation is best effort: a failed listing keeps the rows the
            // window already shows instead of blanking the sidebar.
        }
    }

    /// Drop a row the host says does not exist. Keeping it would leave a control
    /// that can never be opened nor prompted.
    func dropMissingSession(
        sessionId: String,
        cwd: String,
        profile: AgentHostSessionProfile
    ) {
        cancelHistoryLoad(sessionID: sessionId)
        cancelAttachment(sessionID: sessionId)
        reducer.remove(sessionId: sessionId)
        selectedSessionIds.remove(sessionId)
        sessionRecency.removeAll { $0 == sessionId }
        if profile == .chat {
            chatSessions.removeAll { $0.id == sessionId }
            if selectedChatSessionId == sessionId {
                selectedChatSessionId = nil
            }
        } else {
            workSessionsByProjectPath[cwd]?.removeAll { $0.id == sessionId }
            if selectedWorkSessionIdByProjectPath[cwd] == sessionId {
                selectedWorkSessionIdByProjectPath.removeValue(forKey: cwd)
            }
        }
        publishReducerState()
    }

    private func project(
        snapshot: AgentHostSessionSnapshotResult,
        profile: AgentHostSessionProfile,
        sessionDirectory: String?
    ) async -> SessionRecord {
        await Task.detached(priority: .userInitiated) {
            SessionStoreReducer.project(
                snapshot: snapshot,
                profile: profile,
                sessionDirectory: sessionDirectory
            )
        }.value
    }

    private func updateSummaryTitle(sessionId: String, title: String) {
        chatSessions = chatSessions.map { summary in
            summary.id == sessionId ? summary.withTitle(title) : summary
        }
        for (path, sessions) in workSessionsByProjectPath {
            workSessionsByProjectPath[path] = sessions.map { summary in
                summary.id == sessionId ? summary.withTitle(title) : summary
            }
        }
    }

    private func mergeAvailableModels(_ models: [AgentHostModel]) {
        let normalizedModels = models.map(normalizedModel)
        for model in normalizedModels where !availableModels.contains(where: {
            $0.provider == model.provider && $0.id == model.id
        }) {
            availableModels.append(model)
        }
    }

    private func normalizedACPState(_ state: AgentHostACPSessionState) -> AgentHostACPSessionState {
        var state = state
        state.supportsImages = supportsACPImagePrompts
        return state
    }

    private func normalizedModel(_ model: AgentHostModel) -> AgentHostModel {
        guard supportsACPImagePrompts, !model.supportsImages else { return model }
        return AgentHostModel(
            provider: model.provider,
            id: model.id,
            name: model.name,
            contextWindow: model.contextWindow,
            maxTokens: model.maxTokens,
            reasoning: model.reasoning,
            supportsImages: true,
            supportsFastMode: model.supportsFastMode
        )
    }

    var supportsCompaction: Bool { supportsPiWorkCapability(.sessionCompact) }
    var supportsCompactionCancellation: Bool { supportsPiWorkCapability(.sessionCancelCompaction) }
    var supportsRunningInput: Bool { supportsPiWorkCapability(.sessionEnqueueInput) }

    private func supportsPiWorkCapability(_ capability: AgentHostPiWorkCapability) -> Bool {
        piWorkCapabilities.contains(capability)
    }

    private static func isMethodNotFound(_ error: Error) -> Bool {
        guard case .requestFailed(let code, _) = error as? AgentHostClientError else {
            return false
        }
        return code == "-32601" || code == "method_not_found"
    }

    private static func timestamp(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

#if DEBUG || TRANSCRIPT_ACCEPTANCE
/// Read-only acceptance instrumentation. Counts three streaming stages per
/// session: events received from the service stream, events consumed by the
/// reducer, and records published to UI subscriptions. Comparing the three
/// separates a queue backlog from processing and publish delay. Cheap
/// dictionary updates; not compiled into a normal Release build.
@MainActor
final class SessionStoreDiagnostics {
    struct Counters {
        var receivedEvents = 0
        var firstReceivedAt: Double?
        var lastReceivedAt: Double?
        var lastReceivedSequence: Int?
        var processedEvents = 0
        var lastProcessedSequence: Int?
        var lastProcessedAt: Double?
        var publishedRounds = 0
        var lastPublishedSequence: Int?
        var lastPublishedAt: Double?
    }

    static let shared = SessionStoreDiagnostics()

    private var countersByID: [String: Counters] = [:]

    func reset() { countersByID.removeAll() }

    func counters(sessionID: String) -> Counters? { countersByID[sessionID] }

    func recordReceived(sessionID: String, sequence: Int) {
        var counters = countersByID[sessionID] ?? Counters()
        if counters.receivedEvents == 0 { counters.firstReceivedAt = now }
        counters.receivedEvents += 1
        counters.lastReceivedAt = now
        if sequence != 0 { counters.lastReceivedSequence = sequence }
        countersByID[sessionID] = counters
    }

    func recordProcessed(sessionID: String, sequence: Int?) {
        var counters = countersByID[sessionID] ?? Counters()
        counters.processedEvents += 1
        counters.lastProcessedSequence = sequence
        counters.lastProcessedAt = now
        countersByID[sessionID] = counters
    }

    func recordPublished(sessionID: String, sequence: Int?) {
        var counters = countersByID[sessionID] ?? Counters()
        counters.publishedRounds += 1
        counters.lastPublishedSequence = sequence
        counters.lastPublishedAt = now
        countersByID[sessionID] = counters
    }

    private var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
}
#endif

private extension AgentHostServerEvent {
    var coalescesTranscriptPresentation: Bool {
        switch self {
        case .sessionMessageDelta, .sessionToolUpdated, .sessionUsageChanged:
            return true
        case .sessionAssistantContent(let payload):
            return payload.phase == .delta
        default:
            return false
        }
    }
}

private extension AgentHostSessionSummary {
    func withTitle(_ title: String) -> AgentHostSessionSummary {
        AgentHostSessionSummary(
            id: id,
            path: path,
            cwd: cwd,
            title: title,
            firstMessage: firstMessage,
            messageCount: messageCount,
            createdAt: createdAt,
            modifiedAt: modifiedAt
        )
    }
}
