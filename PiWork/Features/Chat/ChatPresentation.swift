import AppKit
import Foundation

struct SessionActivityPresentation {
    struct Item: Identifiable {
        let id: String
        let status: String?
        let lines: [String]

        var text: String { ([status].compactMap { $0 } + lines).joined(separator: "\n") }
    }

    let plan: [AgentHostACPPlanEntry]
    let items: [Item]

    init(
        plan: [AgentHostACPPlanEntry],
        statuses: [String: String],
        widgets: [String: AgentHostExtensionWidget]
    ) {
        self.plan = plan
        items = Set(statuses.keys).union(widgets.keys).sorted { left, right in
            let leftPlacement = widgets[left]?.placement ?? .aboveEditor
            let rightPlacement = widgets[right]?.placement ?? .aboveEditor
            if leftPlacement != rightPlacement { return leftPlacement == .aboveEditor }
            return left < right
        }.compactMap { key in
            let isBlank: (String) -> Bool = { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let lines = Array((widgets[key]?.lines ?? [])
                .drop(while: isBlank).reversed().drop(while: isBlank).reversed())
            var status = statuses[key].flatMap(Self.statusForDisplay)
            if lines.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == status }) {
                status = nil
            }
            guard status != nil || !lines.isEmpty else { return nil }
            return Item(id: key, status: status, lines: lines)
        }
    }

    var hasContent: Bool { !plan.isEmpty || !items.isEmpty }

    var summary: String {
        if let current = plan.first(where: { $0.status == .inProgress })
            ?? plan.first(where: { $0.status == .pending }) ?? plan.last {
            return current.content
        }
        return items.first?.text.components(separatedBy: "\n").first ?? ""
    }

    var canExpand: Bool {
        if !plan.isEmpty || items.count > 1 { return true }
        guard let text = items.first?.text else { return false }
        return text.contains("\n") || (text as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 12)
        ]).width > 244
    }

    private static let updateNoticePattern = try? NSRegularExpression(
        pattern: #"(?i)[↑⬆]\uFE0F?\s*v?\d+\.\d+\.\d+(?:[-+][a-z0-9.-]+)*\s+/[a-z0-9_.:-]*update[a-z0-9_.:-]*\s*$"#
    )

    static func statusForDisplay(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Pi has no update-notice category. Recognize only an explicit version + update command
        // suffix; unknown messages and mixed task progress remain visible. Never execute the command.
        guard let match = updateNoticePattern?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return text }
        let prefix = String(text[..<range.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "·|")))
        let command = text[range].split(whereSeparator: \.isWhitespace).last?.lowercased() ?? ""
        let label = prefix.lowercased()
        let labelCommands = ["/\(label)-update", "/\(label)_update", "/\(label).update", "/update-\(label)"]
        return prefix.isEmpty || labelCommands.contains(command) ? nil : prefix
    }
}

enum MessageClipboard {
    static func copy(
        _ text: String,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}

enum MessageCopyFeedback {
    static let resetDelayNanoseconds: UInt64 = 3_000_000_000

    static func iconName(isCopied: Bool) -> String {
        isCopied ? "checkmark" : "doc.on.doc"
    }
}

struct PiChatImageAttachment: Identifiable, Equatable {
    let id: String
    let mimeType: String
    let data: Data
}

func toolOutputForDisplay(output: String, rawOutput: AgentHostJSONValue?) -> String {
    guard output.isEmpty else { return output }
    return rawOutput?.prettyPrinted ?? ""
}

enum CompactionPresentation {
    /// nil means ordinary input; an empty value means /compact without instructions.
    static func instructions(in text: String) -> String? {
        let command = "/compact"
        guard text.hasPrefix(command) else { return nil }
        let remainder = text.dropFirst(command.count)
        guard remainder.isEmpty || remainder.first?.isWhitespace == true else { return nil }
        return remainder.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func activityKey(_ reason: AgentHostCompaction.Reason?) -> String {
        switch reason {
        case .manual, .none: "chat.compaction.running.manual"
        case .threshold: "chat.compaction.running.threshold"
        case .overflow: "chat.compaction.running.overflow"
        }
    }

    static func titleKey(_ status: AgentHostCompaction.Status) -> String {
        switch status {
        case .running: "chat.compaction.running.manual"
        case .completed: "chat.compaction.completed"
        case .cancelled: "chat.compaction.cancelled"
        case .failed: "chat.compaction.failed"
        }
    }

    static func reasonKey(_ reason: AgentHostCompaction.Reason) -> String {
        switch reason {
        case .manual: "chat.compaction.reason.manual"
        case .threshold: "chat.compaction.reason.threshold"
        case .overflow: "chat.compaction.reason.overflow"
        }
    }

    static func tokenText(_ compaction: AgentHostCompaction) -> String? {
        guard let before = compaction.tokensBefore else { return nil }
        let beforeText = before.formatted()
        guard let after = compaction.estimatedTokensAfter else {
            return L10n.format("chat.compaction.tokens_before", beforeText)
        }
        let tokens = L10n.format("chat.compaction.tokens_after", beforeText, after.formatted())
        guard let reduction = reductionPercentage(before: before, after: after) else { return tokens }
        let percentage = reduction.formatted(.number.precision(.fractionLength(1)))
        return "\(tokens) · \(L10n.format("chat.compaction.tokens_reduction", percentage))"
    }

    static func reductionPercentage(before: Int, after: Int) -> Double? {
        guard before > 0, after >= 0 else { return nil }
        return (Double(before) - Double(after)) / Double(before) * 100
    }
}

struct PiChatMessage: Identifiable, Equatable {
    enum Role: Equatable { case user, assistant, tool, system }

    let id: String
    let role: Role
    let parts: [SessionTranscriptPart]
    let timestamp: Date?
    var isStreaming: Bool
    var compaction: AgentHostCompaction?

    var text: String {
        parts.map { part in
            switch part {
            case .text(_, let text):
                return text
            case .skill:
                return ""
            case .thinking:
                return ""
            case .image(_, let mimeType, let data):
                return data == nil ? L10n.format("chat.image_attachment", mimeType) : ""
            case .tool(let tool):
                if tool.state == .completed {
                    return tool.isError == true
                        ? "✗ \(tool.name) failed"
                        : "✓ \(tool.name) done"
                }
                if tool.state == .cancelled {
                    return "− \(tool.name) cancelled"
                }
                return "▶ \(tool.name) \(tool.summary)"
            }
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }

    var copyableText: String {
        parts.compactMap { part -> String? in
            guard case .text(_, let text) = part,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            if role == .assistant,
               let taggedThinking = AssistantTaggedThinkingContent.parse(text) {
                return taggedThinking.response.isEmpty ? nil : taggedThinking.response
            }
            return text
        }
        .joined(separator: "\n")
    }

    var hasCopyableText: Bool {
        !copyableText.isEmpty
    }

    var imageAttachments: [PiChatImageAttachment] {
        parts.compactMap { part in
            guard case .image(let id, let mimeType, let data?) = part else { return nil }
            return PiChatImageAttachment(id: id, mimeType: mimeType, data: data)
        }
    }

    var usedSkills: [SessionSkillRecord] {
        parts.reduce(into: []) { result, part in
            guard case .skill(let skill) = part,
                  !result.contains(where: { $0.name == skill.name }) else {
                return
            }
            result.append(skill)
        }
    }

    var isVisible: Bool {
        Self.hasVisibleContent(parts: parts, hasCompaction: compaction != nil, isStreaming: isStreaming)
    }

    static func hasVisibleContent(
        parts: [SessionTranscriptPart],
        hasCompaction: Bool,
        isStreaming: Bool
    ) -> Bool {
        hasCompaction || isStreaming || parts.contains { part in
            switch part {
            case .text(_, let text):
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .skill:
                return true
            case .thinking(let thinking):
                return thinking.isVisibleInTranscript
            case .image, .tool:
                return true
            }
        }
    }

    init(
        id: String = UUID().uuidString,
        role: Role,
        text: String,
        timestamp: Date? = nil,
        isStreaming: Bool = false
    ) {
        self.id = id
        self.role = role
        parts = [.text(id: "\(id):text:0", text: text)]
        self.timestamp = timestamp
        self.isStreaming = isStreaming
    }

    init(
        id: String,
        role: Role,
        parts: [SessionTranscriptPart],
        timestamp: Date?,
        isStreaming: Bool
    ) {
        self.id = id
        self.role = role
        self.parts = parts
        self.timestamp = timestamp
        self.isStreaming = isStreaming
    }

    init(message: AgentHostSessionMessage, isStreaming: Bool = false) {
        compaction = message.compaction
        id = message.id
        role = switch message.role {
        case .user: .user
        case .assistant: .assistant
        case .tool: .tool
        case .system: .system
        }
        parts = message.content.enumerated().map { index, content in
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
                return .tool(
                    SessionToolRecord(
                        id: id,
                        name: name,
                        summary: argumentsSummary,
                        state: .running,
                        isError: nil
                    )
                )
            }
        }
        timestamp = Self.parseTimestamp(message.timestamp)
        self.isStreaming = isStreaming
    }

    init(message: SessionTranscriptMessage, isStreaming: Bool = false) {
        compaction = message.compaction
        id = message.id
        role = switch message.role {
        case .user: .user
        case .assistant: .assistant
        case .tool: .tool
        case .system: .system
        }
        parts = message.parts
        timestamp = Self.parseTimestamp(message.timestamp)
        self.isStreaming = isStreaming
    }

    private static func parseTimestamp(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        return fractionalTimestampFormatter.date(from: value)
            ?? timestampFormatter.date(from: value)
    }

    private static let fractionalTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let timestampFormatter = ISO8601DateFormatter()
}

struct TranscriptWindow: Equatable {
    static let batchSize = 48

    let messages: [PiChatMessage]
    let hiddenCount: Int
    var sourceIDs: [String] = []
    var hasNewerMessages = false
    var hasCachedEarlierMessages = false
    var sourceRange: Range<Int> = 0..<0
    var sourceSpans: [String: TranscriptRowSourceSpan] = [:]
    var sourceMessageIDsByPartID: [String: String] = [:]
    var sourcePositions: [String: Int] = [:]

    init(messages: [PiChatMessage], limit: Int = batchSize) {
        let visibleCount = min(max(limit, 0), messages.count)
        self.messages = Array(messages.suffix(visibleCount))
        hiddenCount = messages.count - visibleCount
    }

    init(
        messages: [PiChatMessage],
        hiddenCount: Int,
        sourceIDs: [String] = [],
        hasNewerMessages: Bool = false,
        hasCachedEarlierMessages: Bool = false
    ) {
        self.messages = messages
        self.hiddenCount = max(0, hiddenCount)
        self.sourceIDs = sourceIDs
        self.hasNewerMessages = hasNewerMessages
        self.hasCachedEarlierMessages = hasCachedEarlierMessages
    }
}

enum TranscriptProjection {
    static func sourceWindow(
        _ messages: [SessionTranscriptMessage],
        limit: Int
    ) -> (messages: [SessionTranscriptMessage], hiddenCount: Int) {
        let visibleCount = min(max(limit, 0), messages.count)
        return (
            messages: Array(messages.suffix(visibleCount)),
            hiddenCount: messages.count - visibleCount
        )
    }

    static func recentMessages<Output>(
        _ messages: [SessionTranscriptMessage],
        limit: Int,
        transform: (SessionTranscriptMessage) -> Output?
    ) -> (messages: [Output], hiddenCount: Int) {
        let limit = max(0, limit)
        guard limit > 0 else { return ([], messages.count) }

        var projected: [Output] = []
        var earliestIncludedIndex = messages.count
        for index in messages.indices.reversed() {
            guard let output = transform(messages[index]) else { continue }
            projected.append(output)
            earliestIncludedIndex = index
            if projected.count == limit { break }
        }
        return (
            messages: projected.reversed(),
            hiddenCount: projected.count == limit ? earliestIncludedIndex : 0
        )
    }
}

enum SessionPresentationBatch {
    static let initialCount = 4
    static let growthCount = 12

    static func nextLimit(current: Int, target: Int) -> Int {
        min(max(current, 0) + growthCount, max(target, 0))
    }
}

enum AssistantTranscriptBlock: Equatable, Identifiable {
    case text(id: String, text: String)
    case thinking(SessionThinkingRecord)
    case image(id: String, mimeType: String, data: Data?)
    case tools(AssistantToolGroup)

    var id: String {
        switch self {
        case .text(let id, _), .image(let id, _, _):
            return id
        case .thinking(let thinking):
            return thinking.id
        case .tools(let group):
            return group.id
        }
    }
}

extension SessionThinkingRecord {
    var isVisibleInTranscript: Bool {
        !redacted
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct AssistantToolGroup: Equatable, Identifiable {
    let id: String
    let tools: [SessionToolRecord]

    var status: AssistantToolGroupStatus {
        if tools.contains(where: { $0.state == .awaitingApproval }) {
            return .approvalRequired
        }

        if tools.contains(where: { $0.state == .running }) {
            return .running(
                completed: tools.filter { $0.state.isTerminal }.count,
                total: tools.count
            )
        }

        let failedCount = tools.filter { $0.isError == true }.count
        if failedCount > 0 {
            return .failed(total: tools.count, failed: failedCount)
        }

        if tools.contains(where: { $0.state == .cancelled }) {
            return .cancelled(total: tools.count)
        }

        return .completed(total: tools.count)
    }
}

enum AssistantToolGroupStatus: Equatable {
    case running(completed: Int, total: Int)
    case approvalRequired
    case failed(total: Int, failed: Int)
    case completed(total: Int)
    case cancelled(total: Int)

    var prefersExpanded: Bool {
        switch self {
        case .running, .approvalRequired, .failed:
            return true
        case .completed, .cancelled:
            return false
        }
    }

    func isExpanded(manualSelection: Bool?) -> Bool {
        if self == .approvalRequired {
            return true
        }
        return manualSelection ?? prefersExpanded
    }
}

enum AssistantTranscriptPresentation {
    static func groupAdjacentTools(in messages: [PiChatMessage]) -> [PiChatMessage] {
        var grouped: [PiChatMessage] = []

        for message in messages {
            guard isToolOnly(message),
                  let previous = grouped.last,
                  endsWithTools(previous) else {
                grouped.append(message)
                continue
            }

            grouped[grouped.index(before: grouped.endIndex)] = PiChatMessage(
                id: previous.id,
                role: previous.role,
                parts: previous.parts + message.parts,
                timestamp: previous.timestamp ?? message.timestamp,
                isStreaming: previous.isStreaming || message.isStreaming
            )
        }

        return grouped
    }

    static func blocks(from parts: [SessionTranscriptPart]) -> [AssistantTranscriptBlock] {
        var blocks: [AssistantTranscriptBlock] = []
        var consecutiveTools: [SessionToolRecord] = []

        func appendTools() {
            guard let firstTool = consecutiveTools.first else { return }
            blocks.append(
                .tools(
                    AssistantToolGroup(
                        id: "tool-group:\(firstTool.id)",
                        tools: consecutiveTools
                    )
                )
            )
            consecutiveTools.removeAll(keepingCapacity: true)
        }

        for part in parts {
            switch part {
            case .tool(let tool):
                consecutiveTools.append(tool)
            case .skill:
                appendTools()
            case .thinking(let thinking):
                if thinking.isVisibleInTranscript {
                    appendTools()
                    blocks.append(.thinking(thinking))
                }
            case .text(let id, let text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                appendTools()
                if let taggedThinking = AssistantTaggedThinkingContent.parse(text) {
                    let thinking = SessionThinkingRecord(
                        id: "\(id):thinking",
                        text: taggedThinking.thinking,
                        state: taggedThinking.state,
                        redacted: false
                    )
                    if thinking.isVisibleInTranscript {
                        blocks.append(.thinking(thinking))
                    }
                    if !taggedThinking.response.isEmpty {
                        blocks.append(
                            .text(id: "\(id):response", text: taggedThinking.response)
                        )
                    }
                } else {
                    blocks.append(.text(id: id, text: text))
                }
            case .image(let id, let mimeType, let data):
                appendTools()
                blocks.append(.image(id: id, mimeType: mimeType, data: data))
            }
        }

        appendTools()
        return blocks
    }

    static func metadataAnchorID(in blocks: [AssistantTranscriptBlock]) -> String? {
        for block in blocks.reversed() {
            if case .text(let id, let text) = block,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return id
            }
        }
        return nil
    }

    private static func isToolOnly(_ message: PiChatMessage) -> Bool {
        guard message.role == .assistant else { return false }
        let visibleBlocks = blocks(from: message.parts)
        return !visibleBlocks.isEmpty && visibleBlocks.allSatisfy { block in
            if case .tools = block { return true }
            return false
        }
    }

    private static func endsWithTools(_ message: PiChatMessage) -> Bool {
        guard message.role == .assistant,
              let lastBlock = blocks(from: message.parts).last,
              case .tools = lastBlock else {
            return false
        }
        return true
    }
}

private struct AssistantTaggedThinkingContent {
    let thinking: String
    let response: String
    let state: SessionThinkingRunState

    static func parse(_ text: String) -> AssistantTaggedThinkingContent? {
        let openingTag = "<think>"
        let closingTag = "</think>"
        let trimmed = text.drop(while: { $0.isWhitespace })

        if !trimmed.isEmpty, openingTag.hasPrefix(trimmed) {
            return AssistantTaggedThinkingContent(
                thinking: "",
                response: "",
                state: .running
            )
        }
        guard trimmed.hasPrefix(openingTag) else { return nil }

        let thinkingStart = trimmed.index(trimmed.startIndex, offsetBy: openingTag.count)
        guard let closingRange = trimmed.range(of: closingTag, range: thinkingStart..<trimmed.endIndex) else {
            return AssistantTaggedThinkingContent(
                thinking: String(trimmed[thinkingStart...])
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                response: "",
                state: .running
            )
        }

        return AssistantTaggedThinkingContent(
            thinking: String(trimmed[thinkingStart..<closingRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines),
            response: String(trimmed[closingRange.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines),
            state: .completed
        )
    }
}

struct TranscriptAutoFollowState: Equatable {
    let isFollowingTail: Bool
    let isPaused: Bool
}

struct TranscriptHistoryLoadTrigger {
    private var hasTriggeredNearTop = false

    mutating func reset() {
        hasTriggeredNearTop = false
    }

    mutating func update(
        distanceFromTop: CGFloat,
        isUserScrolling: Bool,
        hasEarlierMessages: Bool,
        threshold: CGFloat
    ) -> Bool {
        guard hasEarlierMessages else {
            hasTriggeredNearTop = false
            return false
        }
        if distanceFromTop > threshold {
            hasTriggeredNearTop = false
            return false
        }
        guard isUserScrolling, !hasTriggeredNearTop else { return false }
        hasTriggeredNearTop = true
        return true
    }
}

struct TranscriptScrollDistances: Equatable {
    let fromTop: CGFloat
    let fromBottom: CGFloat
}

enum TranscriptScrollPresentation {
    /// Clip/document geometry works with overlay or absent scrollers and with
    /// both AppKit coordinate orientations. Scroller.floatValue is UI chrome,
    /// not a reliable source of the transcript's reading position.
    static func distances(documentBounds: CGRect, visibleRect: CGRect, isFlipped: Bool) -> TranscriptScrollDistances {
        TranscriptScrollDistances(
            fromTop: max(0, isFlipped ? visibleRect.minY - documentBounds.minY : documentBounds.maxY - visibleRect.maxY),
            fromBottom: max(0, isFlipped ? documentBounds.maxY - visibleRect.maxY : visibleRect.minY - documentBounds.minY)
        )
    }

    static func isNearBottom(
        bottomY: CGFloat,
        viewportHeight: CGFloat,
        threshold: CGFloat
    ) -> Bool {
        bottomY <= viewportHeight + threshold
    }

    static func isNearBottom(
        scrollPosition: CGFloat,
        scrollableDistance: CGFloat,
        threshold: CGFloat
    ) -> Bool {
        guard scrollableDistance > 0 else { return true }
        let clampedPosition = min(max(scrollPosition, 0), 1)
        return (1 - clampedPosition) * scrollableDistance <= threshold
    }

    static func updatedAutoFollowState(
        current: TranscriptAutoFollowState,
        bottomY: CGFloat,
        viewportHeight: CGFloat,
        threshold: CGFloat,
        isAdjustingScroll: Bool
    ) -> TranscriptAutoFollowState {
        guard !isAdjustingScroll else { return current }
        let isNearBottom = isNearBottom(
            bottomY: bottomY,
            viewportHeight: viewportHeight,
            threshold: threshold
        )
        return TranscriptAutoFollowState(
            isFollowingTail: isNearBottom,
            isPaused: isNearBottom ? false : current.isPaused
        )
    }

    /// A follow scroll is only worth starting when the tail has actually left the
    /// viewport. Re-arming on every preference change kept whole-window layout
    /// running after a jump had already landed; see `docs/chat-performance-gaps.md`.
    static func needsTailScroll(
        bottomY: CGFloat,
        viewportHeight: CGFloat,
        threshold: CGFloat,
        isFollowing: Bool,
        isAdjusting: Bool
    ) -> Bool {
        guard isFollowing, !isAdjusting else { return false }
        return !isNearBottom(
            bottomY: bottomY,
            viewportHeight: viewportHeight,
            threshold: threshold
        )
    }
}

struct PiModelOption: Identifiable, Equatable {
    let provider: String
    let modelID: String
    let name: String
    let supportsFastMode: Bool

    var id: String { "\(provider)/\(modelID)" }
    var displayName: String { name.isEmpty ? modelID : name }
    var providerIconAssetName: String {
        let modelIdentity = "\(name) \(modelID)".lowercased()
        let normalizedModelID = modelID.lowercased()
        switch modelIdentity {
        case let value where value.contains("claude") || value.contains("anthropic"):
            return "ModelIconClaude"
        case let value where value.contains("gemma"):
            return "ModelIconGemma"
        case let value where value.contains("gemini"):
            return "ModelIconGemini"
        case let value where value.contains("qwen"):
            return "ModelIconQwen"
        case let value where value.contains("llama")
            || normalizedModelID.contains("meta/")
            || normalizedModelID.contains("meta."):
            return "ModelIconMeta"
        case let value where value.contains("mistral")
            || value.contains("mixtral")
            || value.contains("codestral")
            || value.contains("devstral")
            || value.contains("magistral")
            || value.contains("ministral")
            || value.contains("pixtral")
            || value.contains("voxtral"):
            return "ModelIconMistral"
        case let value where value.contains("minimax"):
            return "ModelIconMiniMax"
        case let value where value.contains("glm")
            || value.contains("z.ai")
            || value.contains("z-ai")
            || value.contains("zhipu"):
            return "ModelIconZAI"
        case let value where value.contains("mimo") || value.contains("xiaomi"):
            return "ModelIconXiaomiMiMo"
        case let value where value.contains("nemotron") || value.contains("nvidia"):
            return "ModelIconNVIDIA"
        case let value where value.contains("nova"):
            return "ModelIconNova"
        case let value where value.contains("cohere")
            || normalizedModelID.hasPrefix("command-"):
            return "ModelIconCohere"
        case let value where value.contains("stepfun")
            || normalizedModelID.hasPrefix("step-"):
            return "ModelIconStepFun"
        case let value where value.contains("microsoft")
            || normalizedModelID.hasPrefix("phi-")
            || normalizedModelID.hasPrefix("mai-"):
            return "ModelIconMicrosoft"
        case let value where value.contains("grok"):
            return "ModelIconGrok"
        case let value where value.contains("deepseek"):
            return "ModelIconDeepSeek"
        case let value where value.contains("kimi") || value.contains("moonshot"):
            return "ModelIconKimi"
        case let value where value.contains("gpt")
            || value.contains("openai")
            || normalizedModelID.hasPrefix("o1")
            || normalizedModelID.hasPrefix("o3")
            || normalizedModelID.hasPrefix("o4"):
            return "ModelIconOpenAI"
        default:
            break
        }

        switch provider.lowercased() {
        case let value where value.contains("anthropic"):
            return "ModelIconClaude"
        case let value where value.contains("google") || value.contains("gemini"):
            return "ModelIconGemini"
        case let value where value.contains("xai"):
            return "ModelIconGrok"
        case let value where value.contains("deepseek"):
            return "ModelIconDeepSeek"
        case let value where value.contains("moonshot") || value.contains("kimi"):
            return "ModelIconKimi"
        case let value where value.contains("openai"):
            return "ModelIconOpenAI"
        case let value where value.contains("alibaba") || value.contains("qwen"):
            return "ModelIconQwen"
        case let value where value.contains("mistral"):
            return "ModelIconMistral"
        case let value where value.contains("minimax"):
            return "ModelIconMiniMax"
        case let value where value.contains("zai") || value.contains("zhipu"):
            return "ModelIconZAI"
        case let value where value.contains("nvidia"):
            return "ModelIconNVIDIA"
        case let value where value.contains("cohere"):
            return "ModelIconCohere"
        case let value where value.contains("stepfun"):
            return "ModelIconStepFun"
        case let value where value.contains("microsoft") || value.contains("azure"):
            return "ModelIconMicrosoft"
        default:
            return "ModelIconLobeHub"
        }
    }

    init(model: AgentHostModel) {
        provider = model.provider
        modelID = model.id
        name = model.name
        supportsFastMode = model.supportsFastMode
    }
}

struct ContextUsagePresentation: Equatable {
    /// One row of the breakdown, already localized and formatted for display.
    struct Segment: Identifiable, Equatable {
        let id: String
        let title: String
        let tokens: Int
        /// Share of the whole context window, so the rows line up with the headline.
        let percent: Double
        let percentText: String
        let tokenText: String

        var fraction: Double { min(max(percent / 100, 0), 1) }
    }

    let usage: AgentHostContextUsage

    var progress: Double {
        guard let percentage else { return 0 }
        return min(max(percentage / 100, 0), 1)
    }

    var percentText: String {
        guard let percentage else { return L10n.string("context.recalculating") }
        return L10n.format("context.percent_used", Int(percentage.rounded()))
    }

    /// Bare figure for the popover headline, which carries the wording in the
    /// detail line next to it.
    var headlinePercentText: String {
        guard let percentage else { return "—" }
        return String(format: "%.1f%%", locale: L10n.currentLanguage.locale, percentage)
    }

    var detailText: String {
        guard let tokens = usage.tokens else {
            return L10n.format("context.total", Self.tokenCountText(usage.contextWindow))
        }
        return L10n.format(
            "context.used_of_window",
            Self.tokenCountText(tokens),
            Self.tokenCountText(usage.contextWindow)
        )
    }

    /// Whichever categories the host could attribute, in the order it reported.
    /// An empty list means only the headline numbers are known.
    var segments: [Segment] {
        guard let raw = usage.segments, !raw.isEmpty else { return [] }
        return raw.compactMap { segment in
            guard let title = Self.title(forSegment: segment.id) else { return nil }
            let percent = usage.contextWindow > 0
                ? Double(segment.tokens) / Double(usage.contextWindow) * 100
                : 0
            return Segment(
                id: segment.id,
                title: title,
                tokens: segment.tokens,
                percent: percent,
                percentText: Self.segmentPercentText(percent),
                tokenText: Self.tokenCountText(segment.tokens)
            )
        }
    }

    var accessibilityLabel: String {
        let base = L10n.format("context.accessibility", percentText, detailText)
        let breakdown = segments.map { "\($0.title) \($0.percentText)" }
        return ([base] + breakdown).joined(separator: ", ")
    }

    private var percentage: Double? {
        if let percent = usage.percent { return percent }
        guard let tokens = usage.tokens, usage.contextWindow > 0 else { return nil }
        return Double(tokens) / Double(usage.contextWindow) * 100
    }

    private static func title(forSegment id: String) -> String? {
        switch id {
        case "system": L10n.string("context.segment.system")
        case "tools": L10n.string("context.segment.tools")
        case "messages": L10n.string("context.segment.messages")
        case "mcp": L10n.string("context.segment.mcp")
        case "skills": L10n.string("context.segment.skills")
        case "context": L10n.string("context.segment.context")
        default: nil
        }
    }

    private static func segmentPercentText(_ percent: Double) -> String {
        String(format: "%.1f%%", locale: L10n.currentLanguage.locale, percent)
    }

    static func tokenCountText(_ count: Int) -> String {
        let value = max(count, 0)
        if value >= 1_000_000 {
            return compact(Double(value) / 1_000_000, suffix: "M")
        }
        if value >= 1_000 {
            return compact(Double(value) / 1_000, suffix: "k")
        }
        return String(value)
    }

    private static func compact(_ value: Double, suffix: String) -> String {
        let format = value < 10 && value.rounded() != value ? "%.1f" : "%.0f"
        return String(
            format: format,
            locale: L10n.currentLanguage.locale,
            value
        ) + suffix
    }
}
