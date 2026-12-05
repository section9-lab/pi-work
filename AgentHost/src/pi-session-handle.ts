import {
  createAgentSession,
  estimateTokens,
  sessionEntryToContextMessages,
  type AgentSession,
  type AgentSessionEvent,
  type CreateAgentSessionOptions,
  type ModelRuntime,
  type SessionManager,
  type SettingsManager,
  type McpServerEntry,
} from "@earendil-works/pi-coding-agent";
import type { ImageContent } from "@earendil-works/pi-ai";

import {
  AccessController,
  activeToolsForMode,
  createPolicyControlledTools,
  type AccessApprovalDecision,
  type AccessMode,
} from "./access-policy.ts";
import {
  createACPExtensionUIContext,
  type ACPElicitationRequester,
  type ACPExtensionUIContext,
} from "./acp-extension-ui.ts";
import {
  SessionRegistryError,
  type SessionHandle,
  type SessionCompaction,
  type QueuedInput,
  type SessionHandleEvent,
  type SessionHandleSnapshot,
  type SessionContextSegment,
  type SessionContextSegmentId,
  type SessionContextUsage,
  type SessionMessage,
  type SessionMessageContent,
  type SessionModel,
  type SessionModelOption,
  type SessionModelOptions,
  type SessionModelOptionSelection,
  type SessionPromptIndexEntry,
  type SessionExtensionWidget,
  type SessionSlashCommand,
  type SessionThinkingLevel,
  type SessionThinkingState,
  type SessionTranscriptPage,
  type SessionUsage,
  type SessionSnapshot,
} from "./session-registry.ts";
import { normalizeModel, supportsFastMode } from "./model-catalog.ts";
import {
  createPiWorkResourceLoader,
  type PiWorkProfile,
} from "./pi-work-context-extension.ts";
import type { McpCoordinator } from "./mcp-coordinator.ts";
import { isMcpToolName } from "./mcp-native-adapter.ts";
import { computerUseToolNames, type ComputerUseCoordinator } from "./computer-use.ts";
import type { RTKCoordinator } from "./rtk.ts";
import { ToolProgressCoalescer } from "./tool-progress.ts";

type PiAgentSession = Pick<
  AgentSession,
  | "sessionId"
  | "messages"
  | "model"
  | "getContextUsage"
  | "thinkingLevel"
  | "setModel"
  | "setThinkingLevel"
  | "getAvailableThinkingLevels"
  | "getAllTools"
  | "getActiveToolNames"
  | "setActiveToolsByName"
  | "extensionRunner"
  | "resourceLoader"
  | "bindExtensions"
  | "prompt"
  | "abort"
  | "reload"
  | "exportToHtml"
  | "dispose"
  | "subscribe"
> & Partial<Pick<AgentSession, "isStreaming" | "waitForIdle" | "clearQueue" | "getSteeringMessages" | "getFollowUpMessages" | "getSessionStats" | "compact" | "abortCompaction">> & {
  agent: Pick<AgentSession["agent"], "streamFunction" | "onPayload">;
  modelRuntime: Pick<ModelRuntime, "getModel">;
};
type CreateSession = (options: CreateAgentSessionOptions) => Promise<{ session: PiAgentSession }>;

type PiModel = NonNullable<AgentSession["model"]>;

const minimumLongContextWindow = 1_000_000;
const gitBranchEntryType = "pi-work.git-branch";
const builtInPiToolNames = ["read", "bash", "edit", "write", "grep", "find", "ls"];
const snapshotToolOutputPreviewBytes = 16 * 1024;
const promptIndexTextLimit = 8_000;

/** Display order of the context breakdown; the largest slice also absorbs rounding. */
const contextSegmentOrder: SessionContextSegmentId[] = [
  "system",
  "tools",
  "messages",
  "mcp",
  "skills",
  "context",
];

/** Named system prompt sections map onto the categories the popover shows. */
function contextSegmentForSection(name: string): SessionContextSegmentId {
  switch (name) {
    case "skills":
      return "skills";
    case "project_context":
      return "context";
    case "tools":
      return "tools";
    default:
      return "system";
  }
}

/** Rough token estimate for a chunk of text (4 characters per token). */
function estimateChars(value: unknown): number {
  const text = typeof value === "string" ? value : JSON.stringify(value ?? "");
  return Math.ceil((text?.length ?? 0) / 4);
}

function transcriptPageStart(
  messages: ReadonlyArray<AgentSession["messages"][number]>,
  end: number,
  limit: number,
): number {
  const visibleLimit = Math.max(1, Math.floor(limit));
  let visibleCount = 0;
  let start = end;
  while (start > 0 && visibleCount < visibleLimit) {
    start -= 1;
    const message = messages[start];
    if (message?.role !== "custom" || message.display) {
      visibleCount += 1;
    }
  }
  while (start > 0 && messages[start]?.role === "toolResult") {
    start -= 1;
  }
  return start;
}

function transcriptCursorAnchor(
  message: AgentSession["messages"][number] | undefined,
  includeEntryId = true,
): string | undefined {
  if (!message) return undefined;
  return JSON.stringify([
    message.role,
    Number.isFinite(message.timestamp) ? message.timestamp : 0,
    "toolCallId" in message ? message.toolCallId : null,
    includeEntryId && "piWorkEntryId" in message ? message.piWorkEntryId : null,
  ]);
}

function encodeTranscriptCursor(
  revision: string,
  end: number,
  messages: ReadonlyArray<AgentSession["messages"][number]>,
): string {
  return Buffer.from(JSON.stringify({
    revision,
    end,
    anchor: transcriptCursorAnchor(messages[end]),
  })).toString("base64url");
}

function selectedGitBranch(sessionManager: SessionManager): string | undefined {
  const entries = sessionManager.getEntries();
  for (let index = entries.length - 1; index >= 0; index -= 1) {
    const entry = entries[index];
    if (entry.type !== "custom" || entry.customType !== gitBranchEntryType) continue;
    const data = entry.data;
    if (!data || typeof data !== "object" || !("branch" in data)) continue;
    const branch = (data as { branch?: unknown }).branch;
    if (typeof branch === "string" && branch.length > 0) return branch;
  }
  return undefined;
}

function oneMillionContextConfiguration(
  model: PiModel | undefined,
  catalogModel: PiModel | undefined,
): { shortContextWindow: number; longContextWindow: number } | undefined {
  if (model?.provider !== "openai" || model.api !== "openai-responses"
    || !catalogModel || catalogModel.contextWindow < minimumLongContextWindow) {
    return undefined;
  }
  const shortContextTier = model.cost.tiers?.find((tier) => (
    tier.inputTokensAbove > 0 && tier.inputTokensAbove < catalogModel.contextWindow
  ));
  if (!shortContextTier) return undefined;
  return {
    shortContextWindow: shortContextTier.inputTokensAbove,
    longContextWindow: catalogModel.contextWindow,
  };
}

export type SessionProfile = PiWorkProfile;
type ExtensionToolSelection = "none" | "all" | "pi-web-access";

function extensionToolNames(
  session: PiAgentSession,
  selection: ExtensionToolSelection,
  computerUse?: ComputerUseCoordinator,
  accessMode: AccessMode = "none",
): string[] {
  if (selection === "none") return [];
  const active = new Set(session.getActiveToolNames());
  return session.getAllTools()
    .filter(({ name, sourceInfo }) => {
      if (name === "tool_search") return active.has(name);
      if (computerUseToolNames.has(name)) return computerUse?.available(name, accessMode, selection === "pi-web-access") ?? false;
      if (isMcpToolName(name)) return active.has(name);
      // Availability is not activation: preserve the SDK's restored loadout,
      // defaultActive:false and deferred/codemode exposure instead of eagerly
      // declaring every tool an extension registered.
      return active.has(name) && sourceInfo.source !== "builtin" && sourceInfo.source !== "sdk"
        && (selection === "all" || sourceInfo.source === "npm:pi-web-access");
    })
    .map(({ name }) => name);
}

export async function createPiSessionHandle(
  options: {
    sessionManager: SessionManager;
    profile: SessionProfile;
    modelRuntime?: ModelRuntime;
    accessMode?: AccessMode;
    agentDir?: string;
    settingsManager?: SettingsManager;
    now?: () => Date;
    timeZone?: string;
    requestElicitation?: ACPElicitationRequester;
    mcp?: McpCoordinator;
    mcpServers?: McpServerEntry[];
    computerUse?: ComputerUseCoordinator;
    rtk?: RTKCoordinator;
    timings?: Record<string, number>;
  },
  createSession: CreateSession = createAgentSession,
): Promise<PiSessionHandle> {
  const totalStartedAt = performance.now();
  const createOptions: CreateAgentSessionOptions = {
    cwd: options.sessionManager.getCwd(),
    sessionManager: options.sessionManager,
    modelRuntime: options.modelRuntime,
    agentDir: options.agentDir,
    settingsManager: options.settingsManager,
  };
  const accessMode: AccessMode = options.profile === "chat"
    ? "none"
    : (options.accessMode ?? "full");
  const accessController = new AccessController({
    cwd: options.sessionManager.getCwd(),
    mode: accessMode,
  });
  const resourceLoaderStartedAt = performance.now();
  createOptions.resourceLoader = await createPiWorkResourceLoader({
    cwd: options.sessionManager.getCwd(),
    profile: options.profile,
    agentDir: options.agentDir,
    settingsManager: options.settingsManager,
    now: options.now,
    timeZone: options.timeZone,
    selectedGitBranch: () => selectedGitBranch(options.sessionManager),
    extensions: [...(options.mcp?.extensions({
      profile: options.profile, controller: accessController, servers: options.mcpServers,
      sessionId: options.sessionManager.getSessionId(),
    }) ?? []), ...(options.computerUse ? [options.computerUse.extension(accessController, options.profile)] : [])],
  });
  if (options.timings) {
    options.timings.resourceLoader = performance.now() - resourceLoaderStartedAt;
  }
  if (options.profile === "chat") {
    createOptions.excludeTools = builtInPiToolNames;
  } else {
    createOptions.customTools = [
      ...createPolicyControlledTools(
        options.sessionManager.getCwd(),
        accessController,
        options.rtk?.bashOptions(),
      ),
    ];
  }

  const agentSessionStartedAt = performance.now();
  const { session } = await createSession(createOptions);
  if (options.timings) {
    options.timings.agentSession = performance.now() - agentSessionStartedAt;
  }
  // Callbacks registered below capture `handle` before the constructor runs.
  // eslint-disable-next-line prefer-const -- assigned once, read earlier by callbacks
  let handle: PiSessionHandle | undefined;
  const pendingWidgets = new Map<string, SessionExtensionWidget>();
  const pendingStatuses = new Map<string, string>();
  let extensionUI: ACPExtensionUIContext | undefined;
  if (options.requestElicitation) {
    extensionUI = createACPExtensionUIContext(
      session.sessionId,
      options.requestElicitation,
      {
        onWidgetChanged(key, widget) {
          if (handle) handle.setExtensionWidget(key, widget);
          else if (widget === undefined) pendingWidgets.delete(key);
          else pendingWidgets.set(key, widget);
        },
        onStatusChanged(key, text) {
          if (handle) {
            handle.setExtensionStatus(key, text);
          } else if (text === undefined) {
            pendingStatuses.delete(key);
          } else {
            pendingStatuses.set(key, text);
          }
        },
      },
    );
  }
  const bindExtensionsStartedAt = performance.now();
  await session.bindExtensions({
    uiContext: extensionUI, mode: "rpc",
    onError: () => {
      const message = "An extension failed. Check its configuration.";
      if (handle) handle.setExtensionStatus("pi-work.extensions", message);
      else pendingStatuses.set("pi-work.extensions", message);
    },
  });
  if (options.timings) {
    options.timings.bindExtensions = performance.now() - bindExtensionsStartedAt;
  }
  const activeToolsStartedAt = performance.now();
  const extensionSelection: ExtensionToolSelection = options.profile === "chat"
    ? "pi-web-access"
    : "all";
  const alwaysActiveToolNames = extensionToolNames(session, extensionSelection, options.computerUse, accessMode);
  session.setActiveToolsByName([
    ...activeToolsForMode(accessMode),
    ...alwaysActiveToolNames,
  ]);
  if (options.timings) {
    options.timings.activeTools = performance.now() - activeToolsStartedAt;
    options.timings.handleTotal = performance.now() - totalStartedAt;
  }
  handle = new PiSessionHandle(
    session,
    options.sessionManager,
    accessController,
    [],
    extensionSelection,
    extensionUI,
    options.computerUse,
  );
  for (const [key, text] of pendingStatuses) handle.setExtensionStatus(key, text);
  for (const [key, widget] of pendingWidgets) handle.setExtensionWidget(key, widget);
  return handle;
}

function transcriptMessagesFor(
  sessionManager: SessionManager,
  liveMessages: AgentSession["messages"],
): AgentSession["messages"] {
  const branch = sessionManager.getBranch();
  const outcomes = new Map<string, SessionCompaction>();
  for (const entry of branch) {
    if (entry.type === "custom" && entry.customType === "pi-work.compaction" && entry.data) {
      const outcome = entry.data as SessionCompaction;
      outcomes.set(outcome.id, outcome);
    }
  }
  const messages = branch.flatMap((entry) => {
    if (entry.type === "custom" && entry.customType === "pi-work.compaction") {
      const outcome = entry.data as SessionCompaction;
      if (!outcome || outcome.status === "completed") return [];
      return [{ role: "custom", customType: "pi-work.compaction", display: true,
        content: "", timestamp: Date.parse(entry.timestamp), piWorkEntryId: outcome.id,
        piWorkCompaction: outcome } as AgentSession["messages"][number]];
    }
    return sessionEntryToContextMessages(entry).filter((message) => message.role !== "system").map((message) => {
      const compaction: SessionCompaction | undefined = entry.type === "compaction"
        ? outcomes.get(entry.id) ?? { id: entry.id, status: "completed", timestamp: entry.timestamp,
            summary: entry.summary, tokensBefore: entry.tokensBefore,
            ...(entry.usage ? { cost: { amount: entry.usage.cost.total, currency: "USD",
              source: entry.usage.cost.totalFromProvider ? "provider" : "estimated" } } : {}) }
        : undefined;
      return { ...message, piWorkEntryId: entry.id,
        ...(compaction ? { piWorkCompaction: compaction } : {}) };
    });
  });
  if (!messages.length) return liveMessages;
  // A snapshot can arrive between message completion and its persisted entry.
  const known = new Set(messages.map((message) => transcriptCursorAnchor(message, false)));
  return [...messages, ...liveMessages.filter((message) => (
    message.role !== "system" && message.role !== "compactionSummary"
    && !known.has(transcriptCursorAnchor(message, false))
  ))];
}

function descriptorFor(
  sessionManager: SessionManager,
  transcript: AgentSession["messages"],
): SessionHandleSnapshot["session"] {
  const sessionId = sessionManager.getSessionId();
  const explicitTitle = sessionManager.getSessionName()?.trim();
  const firstUserIndex = transcript.findIndex((message) => message.role === "user");
  const firstUser = firstUserIndex < 0 ? undefined : transcript[firstUserIndex];
  const firstUserMessage = firstUser
    ? normalizeAgentMessages(sessionId, [firstUser], { startIndex: firstUserIndex })[0]
    : undefined;
  const firstUserText = firstUserMessage?.content
    .filter((content): content is Extract<SessionMessageContent, { type: "text" }> => content.type === "text")
    .map((content) => content.text)
    .join(" ")
    .trim();
  return {
    id: sessionId,
    path: sessionManager.getSessionFile() ?? "",
    cwd: sessionManager.getCwd(),
    title: explicitTitle || firstUserText || "New Session",
  };
}

/**
 * Windows the raw active branch the same way for the live snapshot and the
 * read-only preview. `includeHistory` is explicit so a caller cannot silently
 * drop the cursor while keeping the message window.
 */
function projectTranscriptWindow(options: {
  sessionId: string;
  transcript: AgentSession["messages"];
  revision: string;
  messageLimit: number | undefined;
  defaultLimit: number;
  includeHistory: boolean;
}): Pick<SessionSnapshot, "messages" | "promptIndex"> & {
  history?: SessionHandleSnapshot["history"];
} {
  const limit = Math.max(1, Math.floor(options.messageLimit ?? options.defaultLimit));
  const startIndex = transcriptPageStart(options.transcript, options.transcript.length, limit);
  const messages = normalizeAgentMessages(
    options.sessionId,
    options.transcript.slice(startIndex),
    { maxToolOutputBytes: snapshotToolOutputPreviewBytes, startIndex },
  );
  const promptIndex = promptIndexForTranscript(options.sessionId, options.transcript);
  const history = !options.includeHistory ? undefined : {
    revision: options.revision,
    nextCursor: startIndex > 0
      ? encodeTranscriptCursor(options.revision, startIndex, options.transcript)
      : null,
    hasMore: startIndex > 0,
  };
  return { messages, promptIndex, ...(history ? { history } : {}) };
}

/** Read-only transcript projection used before the Agent runtime is attached. */
export function previewSessionSnapshot(
  sessionManager: SessionManager,
  options: { messageLimit?: number; profile?: SessionProfile } = {},
): SessionSnapshot {
  const transcript = transcriptMessagesFor(sessionManager, []);
  const sessionId = sessionManager.getSessionId();
  const revision = crypto.randomUUID();
  const gitBranch = selectedGitBranch(sessionManager);
  return {
    session: descriptorFor(sessionManager, transcript),
    ...projectTranscriptWindow({
      sessionId,
      transcript,
      revision,
      messageLimit: options.messageLimit,
      defaultLimit: 40,
      includeHistory: true,
    }),
    state: "idle",
    sequence: 0,
    turnId: null,
    ...(gitBranch ? { gitBranch } : {}),
    model: null,
    thinkingLevel: "off",
    availableThinkingLevels: [],
    modelOptions: {
      fastMode: { supported: false, enabled: false },
      oneMillionContext: { supported: false, enabled: false },
    },
    accessMode: options.profile === "chat" ? "none" : "full",
    pendingApprovals: [],
  };
}

export class PiSessionHandle implements SessionHandle {
  private fastModeEnabled = false;
  private compaction?: SessionCompaction;
  private readonly compactionEvents = new WeakMap<object, SessionCompaction>();
  private transcriptRevision = crypto.randomUUID();
  private readonly extensionListeners = new Set<(event: SessionHandleEvent) => void>();
  private readonly extensionWidgets = new Map<string, SessionExtensionWidget>();
  private readonly queuedInputMetadata = new Map<string, { input: QueuedInput; expandedText?: string }>();
  private submittingInput?: QueuedInput;
  private startedInputID?: string;
  private queuedInputs: QueuedInput[] = [];
  private queuedRunError?: unknown;
  private initialPreflight: Promise<void> = Promise.resolve();
  private deliveryCandidates: string[] = [];
  private readonly extensionStatuses = new Map<string, string>();
  private readonly unsubscribeComputerUse?: () => void;

  constructor(
    private readonly session: PiAgentSession,
    private readonly sessionManager: SessionManager,
    private readonly accessController = new AccessController({
      cwd: sessionManager.getCwd(),
      mode: "full",
    }),
    private readonly alwaysActiveToolNames: readonly string[] = [],
    private readonly extensionToolSelection: ExtensionToolSelection = "none",
    private readonly extensionUI?: ACPExtensionUIContext,
    private readonly computerUse?: ComputerUseCoordinator,
  ) {
    this.unsubscribeComputerUse = computerUse?.subscribe(() => this.refreshActiveTools());
    // Preserve the SDK stream function identity. Pi uses it to recognize
    // runtime-owned streams and keep stored OAuth intact during summarization.
    const onPayload = session.agent.onPayload;
    session.agent.onPayload = async (payload, model) => {
      const transformed = await onPayload?.(payload, model);
      const request = transformed === undefined ? payload : transformed;
      if (!supportsFastMode(model) || !request || typeof request !== "object" || Array.isArray(request)) {
        return request;
      }
      return { ...request, service_tier: this.fastModeEnabled ? "priority" : "default" };
    };
  }

  get sessionId(): string {
    return this.session.sessionId;
  }

  descriptor(transcript = this.transcriptMessages()): SessionHandleSnapshot["session"] {
    return descriptorFor(this.sessionManager, transcript);
  }

  /** UI history follows the raw active branch, not the compacted model projection. */
  private transcriptMessages(): AgentSession["messages"] {
    return transcriptMessagesFor(this.sessionManager, this.session.messages);
  }

  snapshot(options: { messageLimit?: number } = {}): SessionHandleSnapshot {
    const transcript = this.transcriptMessages();
    const contextUsage = this.contextUsage();
    const usage = this.usage();
    const gitBranch = selectedGitBranch(this.sessionManager);
    return {
      session: this.descriptor(transcript),
      ...projectTranscriptWindow({
        sessionId: this.sessionId,
        transcript,
        revision: this.transcriptRevision,
        messageLimit: options.messageLimit,
        defaultLimit: transcript.length,
        includeHistory: options.messageLimit !== undefined,
      }),
      ...(gitBranch ? { gitBranch } : {}),
      ...(usage ? { usage } : {}),
      model: this.session.model ? normalizeModel(this.session.model) : null,
      ...(contextUsage ? { contextUsage } : {}),
      thinkingLevel: this.session.thinkingLevel,
      availableThinkingLevels: this.session.getAvailableThinkingLevels(),
      modelOptions: this.modelOptions(),
      accessMode: this.accessController.mode,
      pendingApprovals: this.accessController.pendingApprovals(),
      queuedInputs: this.queuedInputs,
      ...(this.compaction?.status === "running" ? { compaction: this.compaction } : {}),
      ...(this.extensionWidgets.size > 0 ? { extensionWidgets: Object.fromEntries(
        [...this.extensionWidgets].map(([key, widget]) => [
          key, { ...widget, lines: [...widget.lines] },
        ]),
      ) } : {}),
      ...(this.extensionStatuses.size > 0
        ? { extensionStatuses: Object.fromEntries(this.extensionStatuses) }
        : {}),
    };
  }

  transcriptPage(cursor: string, limit: number): SessionTranscriptPage {
    const transcript = this.transcriptMessages();
    let decoded: unknown;
    try {
      decoded = JSON.parse(Buffer.from(cursor, "base64url").toString("utf8"));
    } catch {
      throw new SessionRegistryError("invalid_history_cursor", "History cursor is invalid");
    }
    if (
      !decoded
      || typeof decoded !== "object"
      || !("revision" in decoded)
      || decoded.revision !== this.transcriptRevision
    ) {
      throw new SessionRegistryError("stale_history_cursor", "History cursor is stale");
    }
    const end = "end" in decoded ? decoded.end : undefined;
    const anchor = "anchor" in decoded ? decoded.anchor : undefined;
    if (!Number.isSafeInteger(end) || (end as number) <= 0 || (end as number) > transcript.length) {
      throw new SessionRegistryError("invalid_history_cursor", "History cursor is invalid");
    }
    if (
      typeof anchor !== "string"
      || anchor !== transcriptCursorAnchor(transcript[end as number])
    ) {
      throw new SessionRegistryError("stale_history_cursor", "History cursor is stale");
    }

    const pageEndIndex = end as number;
    const pageStartIndex = transcriptPageStart(transcript, pageEndIndex, limit);
    return {
      sessionId: this.sessionId,
      messages: normalizeAgentMessages(
        this.sessionId,
        transcript.slice(pageStartIndex, pageEndIndex),
        {
          maxToolOutputBytes: snapshotToolOutputPreviewBytes,
          startIndex: pageStartIndex,
        },
      ),
      revision: this.transcriptRevision,
      nextCursor: pageStartIndex > 0
        ? encodeTranscriptCursor(
            this.transcriptRevision,
            pageStartIndex,
            transcript,
          )
        : null,
      hasMore: pageStartIndex > 0,
    };
  }

  toolOutput(toolCallId: string): string {
    const transcript = this.transcriptMessages();
    for (let index = transcript.length - 1; index >= 0; index -= 1) {
      const message = transcript[index];
      if (!message) continue;
      if (message.role === "toolResult" && message.toolCallId === toolCallId) {
        return normalizedToolOutput(message.content);
      }
    }
    throw new SessionRegistryError(
      "tool_output_not_found",
      `Tool output not found: ${toolCallId}`,
    );
  }

  exportHtml(outputPath: string): Promise<string> {
    return this.session.exportToHtml(outputPath);
  }

  private usage(): SessionUsage | undefined {
    const stats = this.session.getSessionStats?.();
    const context = this.session.getContextUsage();
    if (!stats || !context || !Number.isFinite(stats.cost)) return undefined;
    // Match the SDK's full-session accounting, including abandoned branches,
    // compaction, summaries and standalone usage entries. Never sum nested
    // tool calls a second time; their parent result already includes them.
    const usages = this.sessionManager.getEntries().flatMap((entry) => {
      if (entry.type === "message") {
        const message = entry.message;
        return (message.role === "assistant" || message.role === "toolResult") && message.usage ? [message.usage] : [];
      }
      return "usage" in entry && entry.usage ? [entry.usage] : [];
    });
    const latest = [...this.session.messages].reverse().find((message) => message.role === "assistant");
    const responseModel = latest?.role === "assistant" ? latest.responseModel : undefined;
    return {
      used: context.tokens ?? 0, size: context.contextWindow,
      contextUsage: this.contextUsage(),
      cost: { amount: stats.cost, currency: "USD", source: usages.length > 0 && usages.every((usage) => usage.cost.totalFromProvider === true)
        ? "provider" : "estimated" },
      ...(responseModel ? { responseModel } : {}),
    };
  }

  contextUsage(): SessionContextUsage | undefined {
    const usage = this.session.getContextUsage();
    if (!usage) return undefined;
    const base: SessionContextUsage = {
      tokens: usage.tokens,
      contextWindow: usage.contextWindow,
      percent: usage.percent,
    };
    if (!usage.tokens || usage.tokens <= 0) return base;
    const segments = this.contextSegments(usage.tokens);
    return segments.length > 0 ? { ...base, segments } : base;
  }

  /**
   * Splits the context into the parts the model actually receives: the named
   * sections of the system message, the tool declarations attached to it, and
   * the conversation itself. Token counts are character estimates, then scaled
   * onto the reported total so the rows add up to the headline number.
   */
  private contextSegments(totalTokens: number): SessionContextSegment[] {
    const tokens = new Map<SessionContextSegmentId, number>();
    const add = (id: SessionContextSegmentId, count: number) => {
      if (count <= 0) return;
      tokens.set(id, (tokens.get(id) ?? 0) + count);
    };

    for (const message of this.session.messages) {
      if (message.role === "system") {
        add("system", estimateChars(message.content));
        for (const [name, section] of Object.entries(message.sections ?? {})) {
          if (section) add(contextSegmentForSection(name), estimateChars(section));
        }
        for (const tool of message.toolsAdded ?? []) {
          add(isMcpToolName(tool.name) ? "mcp" : "tools", estimateChars(JSON.stringify(tool)));
        }
        continue;
      }
      add("messages", estimateTokens(message));
    }

    const entries = contextSegmentOrder
      .map((id) => ({ id, estimate: tokens.get(id) ?? 0 }))
      .filter((entry) => entry.estimate > 0);
    const estimated = entries.reduce((sum, entry) => sum + entry.estimate, 0);
    if (estimated <= 0) return [];

    const segments: SessionContextSegment[] = entries.map((entry) => ({
      id: entry.id,
      tokens: Math.floor((entry.estimate / estimated) * totalTokens),
    }));
    // Push the rounding remainder onto the largest slice so the rows sum to the total.
    const largest = segments.reduce((best, entry) => (entry.tokens > best.tokens ? entry : best), segments[0]);
    largest.tokens += totalTokens - segments.reduce((sum, entry) => sum + entry.tokens, 0);
    return segments;
  }

  commands(): SessionSlashCommand[] {
    const extensions = this.session.extensionRunner.getRegisteredCommands().map((command) => ({
      name: command.invocationName,
      description: command.description,
      source: "extension" as const,
    }));
    const skills = this.session.resourceLoader.getSkills().skills.map((skill) => ({
      name: `skill:${skill.name}`,
      description: skill.description,
      source: "skill" as const,
    }));
    return [...extensions, ...skills];
  }

  rename(title: string): string {
    this.sessionManager.appendSessionInfo(title);
    return title;
  }

  setGitBranch(branch: string): string {
    const selectedBranch = branch.trim();
    if (!selectedBranch) {
      throw new SessionRegistryError("git_branch_invalid", "Git branch cannot be empty");
    }
    if (normalizeAgentMessages(this.sessionId, this.session.messages).length > 0) {
      throw new SessionRegistryError(
        "git_branch_locked",
        "Git branch can only be selected before the conversation starts",
      );
    }
    this.sessionManager.appendCustomEntry(gitBranchEntryType, { branch: selectedBranch });
    return selectedBranch;
  }

  async setModel(provider: string, modelId: string): Promise<SessionModel> {
    const model = this.session.modelRuntime.getModel(provider, modelId);
    if (!model) {
      throw new SessionRegistryError(
        "model_not_found",
        `Model not found: ${provider}/${modelId}`,
      );
    }
    try {
      await this.session.setModel(model);
    } catch (error) {
      throw new SessionRegistryError(
        "model_unavailable",
        error instanceof Error ? error.message : String(error),
      );
    }
    this.fastModeEnabled = false;
    return normalizeModel(model);
  }

  setThinkingLevel(level: SessionThinkingLevel): SessionThinkingState {
    this.session.setThinkingLevel(level);
    return {
      thinkingLevel: this.session.thinkingLevel,
      availableThinkingLevels: this.session.getAvailableThinkingLevels(),
    };
  }

  async setModelOption(
    option: SessionModelOption,
    enabled: boolean,
  ): Promise<SessionModelOptionSelection> {
    if (option === "fastMode") {
      if (!supportsFastMode(this.session.model)) {
        throw new SessionRegistryError(
          "model_option_unsupported",
          "The selected model does not support Fast mode",
        );
      }
      this.fastModeEnabled = enabled;
      return this.modelOptionSelection();
    }

    const configuration = this.longContextConfiguration();
    if (!configuration || !this.session.model) {
      throw new SessionRegistryError(
        "model_option_unsupported",
        "The selected model does not support a 1M context window",
      );
    }
    const model: PiModel = {
      ...this.session.model,
      contextWindow: enabled
        ? configuration.longContextWindow
        : configuration.shortContextWindow,
    };
    try {
      await this.session.setModel(model);
    } catch (error) {
      throw new SessionRegistryError(
        "model_unavailable",
        error instanceof Error ? error.message : String(error),
      );
    }
    return this.modelOptionSelection();
  }

  private longContextConfiguration() {
    const model = this.session.model;
    const catalogModel = model ? this.session.modelRuntime.getModel(model.provider, model.id) : undefined;
    return oneMillionContextConfiguration(model, catalogModel);
  }

  private modelOptions(): SessionModelOptions {
    const model = this.session.model;
    const contextConfiguration = this.longContextConfiguration();
    return {
      fastMode: {
        supported: supportsFastMode(model),
        enabled: supportsFastMode(model) && this.fastModeEnabled,
      },
      oneMillionContext: {
        supported: contextConfiguration !== undefined,
        enabled: contextConfiguration !== undefined
          && (model?.contextWindow ?? 0) >= contextConfiguration.longContextWindow,
      },
    };
  }

  private modelOptionSelection(): SessionModelOptionSelection {
    const model = this.session.model;
    if (!model) {
      throw new SessionRegistryError("model_unavailable", "No model is selected");
    }
    const contextUsage = this.contextUsage();
    return {
      model: normalizeModel(model),
      ...(contextUsage ? { contextUsage } : {}),
      modelOptions: this.modelOptions(),
    };
  }

  setAccessMode(mode: AccessMode): AccessMode {
    this.accessController.setMode(mode);
    this.refreshActiveTools();
    return mode;
  }

  resolveApproval(requestId: string, decision: AccessApprovalDecision): void {
    this.accessController.resolve(requestId, decision);
  }

  async prompt(text: string, images: ImageContent[] = []): Promise<void> {
    let ready!: () => void;
    let failed!: (error: unknown) => void;
    this.initialPreflight = new Promise<void>((resolve, reject) => { ready = resolve; failed = reject; });
    void this.initialPreflight.catch(() => {});
    try {
      await this.session.prompt(text, { images, preflightResult: ready });
      ready();
      await this.waitForIdle();
    } catch (error) {
      failed(error);
      throw error;
    }
  }

  async waitForIdle(): Promise<void> {
    await this.session.waitForIdle?.();
    if (this.queuedRunError) {
      const error = this.queuedRunError;
      this.queuedRunError = undefined;
      throw error;
    }
    const lastMessage = this.session.messages.at(-1);
    if (lastMessage?.role === "assistant" && lastMessage.stopReason === "error") {
      throw new Error(lastMessage.errorMessage || "Model request failed");
    }
  }

  async enqueueInput(input: QueuedInput): Promise<"queued" | "handled"> {
    // The initial prompt can await input handlers/auth before Pi marks itself busy.
    // Do not let an additional input start a parallel run in that preflight window.
    await this.initialPreflight;
    this.queuedInputMetadata.set(input.id, { input });
    this.submittingInput = input;
    try {
      // prompt() atomically chooses queue vs. start after asynchronous input handlers.
      // This avoids stranding a follow-up if the previous run settles during preflight.
      return await new Promise<"queued" | "handled">((resolve, reject) => {
        let started = false;
        const completion = this.session.prompt(input.text || (input.images.length ? " " : ""), {
          images: input.images,
          streamingBehavior: input.behavior,
          preflightResult: (disposition) => {
            started = disposition === "started";
            if (started) this.startedInputID = input.id;
            if (disposition === "handled") this.queuedInputMetadata.delete(input.id);
            resolve(disposition === "handled" ? "handled" : "queued");
          },
        });
        void completion.catch((error) => {
          this.queuedInputMetadata.delete(input.id);
          if (started) this.queuedRunError = error;
          reject(error);
        });
      });
    } finally {
      this.submittingInput = undefined;
    }
  }

  clearInputQueue(): QueuedInput[] {
    const inputs = [...this.queuedInputs];
    this.session.clearQueue?.();
    this.queuedInputs = [];
    this.deliveryCandidates = [];
    for (const id of this.queuedInputMetadata.keys()) {
      if (id !== this.submittingInput?.id) this.queuedInputMetadata.delete(id);
    }
    if (inputs.length > 0) {
      for (const listener of this.extensionListeners) {
        listener({ type: "inputQueueChanged", inputs: [], recoveredInputs: inputs });
      }
    }
    return inputs;
  }

  async compact(instructions?: string): Promise<void> {
    if (!this.session.compact) throw new Error("Compaction is not supported by this runtime");
    await this.session.compact(instructions);
  }

  cancelCompaction(): void {
    this.session.abortCompaction?.();
  }

  private observeCompaction(event: Extract<AgentSessionEvent, { type: "compaction_start" | "compaction_end" }>): SessionCompaction {
    const cached = this.compactionEvents.get(event);
    if (cached) return cached;
    if (event.type === "compaction_start") {
      this.compaction = { id: crypto.randomUUID(), status: "running", reason: event.reason,
        timestamp: new Date().toISOString() };
    } else {
      const entry = event.result ? [...this.sessionManager.getBranch()].reverse().find((item) => item.type === "compaction") : undefined;
      this.compaction = {
        id: entry?.id ?? this.compaction?.id ?? crypto.randomUUID(),
        status: event.result ? "completed" : event.aborted ? "cancelled" : "failed",
        timestamp: entry?.timestamp ?? new Date().toISOString(), reason: event.reason,
        willRetry: Boolean(event.result && event.willRetry),
        ...(event.errorMessage ? { errorMessage: event.errorMessage } : {}),
        ...(event.result ? { summary: event.result.summary, tokensBefore: event.result.tokensBefore,
          estimatedTokensAfter: event.result.estimatedTokensAfter,
          ...(event.result.usage ? { cost: { amount: event.result.usage.cost.total, currency: "USD" as const,
            source: event.result.usage.cost.totalFromProvider ? "provider" as const : "estimated" as const } } : {}) } : {}),
      };
      this.sessionManager.appendCustomEntry("pi-work.compaction", this.compaction);
      if (!event.result) this.clearInputQueue();
    }
    this.compactionEvents.set(event, this.compaction);
    return this.compaction;
  }

  abort(): Promise<void> {
    this.accessController.cancelAll();
    return this.session.abort();
  }

  async reload(): Promise<void> {
    const active = new Set(this.session.getActiveToolNames());
    const inactive = new Set(this.session.getAllTools()
      .filter(({ name }) => !active.has(name) && !computerUseToolNames.has(name))
      .map(({ name }) => name));
    await this.session.reload({
      beforeSessionStart: async () => {
        this.extensionUI?.clearWidgets();
        for (const key of this.extensionStatuses.keys()) this.setExtensionStatus(key, undefined);
        for (const key of this.extensionWidgets.keys()) this.setExtensionWidget(key, undefined);
      },
    });
    this.transcriptRevision = crypto.randomUUID();
    this.refreshActiveTools(inactive);
  }

  dispose(): void {
    this.unsubscribeComputerUse?.();
    this.accessController.cancelAll();
    this.extensionUI?.clearWidgets();
    this.session.dispose();
  }

  subscribe(listener: (event: SessionHandleEvent) => void): () => void {
    const progress = new ToolProgressCoalescer<AgentSessionEvent>((event) => {
      const normalized = normalizeAgentSessionEvent(event);
      if (normalized) listener(normalized);
    });
    const unsubscribeSession = this.session.subscribe((event) => {
      if (event.type === "tool_execution_update") {
        progress.update(event.toolCallId, event);
        return;
      }
      // Flush before every non-progress event, especially tool completion,
      // approvals and errors. Registry sequence numbers are assigned afterward.
      progress.flush();
      if (event.type === "compaction_start" || event.type === "compaction_end") {
        const compaction = this.observeCompaction(event);
        listener({ type: "compactionChanged", compaction, contextUsage: this.contextUsage() });
      }
      if (event.type === "message_end" || event.type === "compaction_end" || event.type === "agent_settled") {
        const usage = this.usage();
        if (usage) listener({ type: "usageChanged", usage });
      }
      if (event.type === "queue_update") {
        const available = [...this.queuedInputMetadata.values()];
        const next: QueuedInput[] = [];
        for (const behavior of ["steer", "followUp"] as const) {
          const texts = behavior === "steer" ? event.steering : event.followUp;
          for (const text of texts) {
            const index = available.findIndex((entry) => entry.input.behavior === behavior
              && (entry.expandedText === text || (entry.expandedText === undefined && entry.input.id === this.submittingInput?.id)));
            if (index < 0) continue;
            const [entry] = available.splice(index, 1);
            if (!entry) continue;
            entry.expandedText = text;
            next.push(entry.input);
          }
        }
        this.deliveryCandidates.push(...this.queuedInputs
          .filter((input) => !next.some((item) => item.id === input.id)).map((input) => input.id));
        this.queuedInputs = next;
        listener({ type: "inputQueueChanged", inputs: next });
      }
      if (event.type === "message_start" && event.message.role === "user") {
        const text = typeof event.message.content === "string" ? event.message.content
          : event.message.content.filter((part) => part.type === "text").map((part) => part.text).join("");
        const entry = this.deliveryCandidates.map((id) => this.queuedInputMetadata.get(id))
          .find((entry) => entry?.expandedText === text)
          ?? [...this.queuedInputMetadata.values()].find((entry) => entry.expandedText === text)
          ?? (this.startedInputID ? this.queuedInputMetadata.get(this.startedInputID) : undefined);
        if (entry) {
          this.queuedInputMetadata.delete(entry.input.id);
          if (this.startedInputID === entry.input.id) this.startedInputID = undefined;
          this.deliveryCandidates = this.deliveryCandidates.filter((id) => id !== entry.input.id);
          this.queuedInputs = this.queuedInputs.filter((input) => input.id !== entry.input.id);
          listener({ type: "inputDelivered", input: entry.input });
        }
      }
      const normalized = normalizeAgentSessionEvent(event);
      if (normalized) listener(normalized);
    });
    const unsubscribeApprovals = this.accessController.subscribe((approval) => {
      listener({ type: "approvalRequested", approval });
    });
    this.extensionListeners.add(listener);
    for (const [key, text] of this.extensionStatuses) {
      listener({ type: "extensionStatusChanged", key, text });
    }
    for (const [key, widget] of this.extensionWidgets) {
      listener({ type: "extensionWidgetChanged", key, widget });
    }
    return () => {
      unsubscribeSession();
      progress.dispose();
      unsubscribeApprovals();
      this.extensionListeners.delete(listener);
    };
  }

  setExtensionWidget(key: string, widget: SessionExtensionWidget | undefined): void {
    if (widget === undefined) this.extensionWidgets.delete(key);
    else this.extensionWidgets.set(key, { ...widget, lines: [...widget.lines] });
    for (const listener of this.extensionListeners) {
      listener({ type: "extensionWidgetChanged", key, ...(widget === undefined ? {} : { widget }) });
    }
  }

  setExtensionStatus(key: string, text: string | undefined): void {
    if (text === undefined) this.extensionStatuses.delete(key);
    else this.extensionStatuses.set(key, text);
    for (const listener of this.extensionListeners) {
      listener({ type: "extensionStatusChanged", key, ...(text === undefined ? {} : { text }) });
    }
  }

  private refreshActiveTools(inactive: ReadonlySet<string> = new Set()): void {
    const refreshedExtensionToolNames = extensionToolNames(
      this.session,
      this.extensionToolSelection,
      this.computerUse,
      this.accessController.mode,
    );
    this.session.setActiveToolsByName([
      ...activeToolsForMode(this.accessController.mode),
      ...this.alwaysActiveToolNames,
      ...refreshedExtensionToolNames.filter((name) => !inactive.has(name)),
    ]);
  }
}

export function promptIndexForTranscript(
  sessionId: string,
  transcript: ReadonlyArray<AgentSession["messages"][number]>,
): SessionPromptIndexEntry[] {
  const entries: SessionPromptIndexEntry[] = [];
  transcript.forEach((message, index) => {
    if (message.role !== "user") return;
    const metadata = message as typeof message & { piWorkEntryId?: string };
    const timestampValue = Number.isFinite(message.timestamp) ? message.timestamp : 0;
    const id = metadata.piWorkEntryId ?? `${sessionId}:${timestampValue}:${index}`;
    const text = userPromptText(message.content);
    const imageCount = userPromptImageCount(message.content);
    if (text.length === 0 && imageCount === 0) return;
    entries.push({
      id,
      text: truncatePromptIndexText(text),
      imageCount,
      position: index,
    });
  });
  return entries;
}

function userPromptText(content: unknown): string {
  const items: unknown[] = typeof content === "string"
    ? [{ type: "text", text: content }]
    : Array.isArray(content) ? content : [];
  const texts: string[] = [];
  for (const item of items) {
    if (!item || typeof item !== "object") continue;
    const record = item as Record<string, unknown>;
    if (record.type !== "text" || typeof record.text !== "string") continue;
    const invocation = extractInjectedSkillBlocks(record.text);
    const visible = invocation ? invocation.text : record.text;
    if (visible.trim().length > 0) texts.push(visible);
  }
  return texts.join("\n").trim();
}

function userPromptImageCount(content: unknown): number {
  if (!Array.isArray(content)) return 0;
  return content.filter((item) => {
    if (!item || typeof item !== "object") return false;
    const record = item as Record<string, unknown>;
    return record.type === "image" && typeof record.mimeType === "string";
  }).length;
}

function truncatePromptIndexText(text: string): string {
  if (text.length <= promptIndexTextLimit) return text;
  return `${[...text].slice(0, promptIndexTextLimit).join("")}…`;
}

export function normalizeAgentMessages(
  sessionId: string,
  messages: ReadonlyArray<AgentSession["messages"][number]>,
  options: { maxToolOutputBytes?: number; startIndex?: number } = {},
): SessionMessage[] {
  return messages.flatMap((message, index): SessionMessage[] => {
    const timestampValue = Number.isFinite(message.timestamp) ? message.timestamp : 0;
    const metadata = message as typeof message & { piWorkEntryId?: string; piWorkCompaction?: SessionCompaction };
    const base = {
      id: metadata.piWorkEntryId ?? `${sessionId}:${timestampValue}:${index + (options.startIndex ?? 0)}`,
      timestamp: new Date(timestampValue).toISOString(),
    };
    if (metadata.piWorkCompaction) {
      return [{ ...base, role: "system", content: [], compaction: metadata.piWorkCompaction }];
    }

    if (message.role === "user") {
      return [{
        ...base,
        role: "user",
        content: normalizeUserContent(message.content),
      }];
    }

    if (message.role === "assistant") {
      return [{
        ...base,
        role: "assistant",
        content: normalizeContent(message.content),
        provider: message.provider,
        model: message.model,
        ...(message.responseModel ? { responseModel: message.responseModel } : {}),
        stopReason: message.stopReason,
        ...(message.errorMessage ? { errorMessage: message.errorMessage } : {}),
      }];
    }

    if (message.role === "toolResult") {
      const normalizedContent = normalizeToolResultContent(message.content);
      const output = normalizedToolOutput(message.content);
      const outputBytes = Buffer.byteLength(output);
      const contentBytes = Buffer.byteLength(JSON.stringify(normalizedContent));
      const maximumPreviewBytes = options.maxToolOutputBytes;
      const shouldPreview = maximumPreviewBytes !== undefined
        && Math.max(outputBytes, contentBytes) > maximumPreviewBytes;
      const preview = shouldPreview && maximumPreviewBytes !== undefined
        ? truncateUTF8Middle(output, maximumPreviewBytes) ?? output
        : undefined;
      return [{
        ...base,
        role: "tool",
        content: preview === undefined
          ? normalizedContent
          : [{ type: "text", text: preview }],
        toolCallId: message.toolCallId,
        toolName: message.toolName,
        ...(toolOutputMetadata(undefined, { durationMs: message.durationMs })
          ? { rawOutput: toolOutputMetadata(undefined, { durationMs: message.durationMs }) } : {}),
        isError: message.isError,
        ...(preview === undefined ? {} : {
          toolOutputTruncated: true,
          toolOutputBytes: Math.max(outputBytes, contentBytes),
        }),
      }];
    }

    if (message.role === "custom") {
      if (!message.display) return [];
      return [{
        ...base,
        role: "system",
        content: normalizeContent(message.content),
      }];
    }

    if (message.role === "bashExecution") {
      const output = message.output ? `\n${message.output}` : "";
      return [{
        ...base,
        role: "system",
        content: [{ type: "text", text: `$ ${message.command}${output}` }],
      }];
    }

    if (message.role === "branchSummary" || message.role === "compactionSummary") {
      return [{
        ...base,
        role: "system",
        content: [{ type: "text", text: message.summary }],
      }];
    }

    return [];
  });
}

function normalizeUserContent(content: unknown): SessionMessageContent[] {
  return normalizeContent(content).flatMap((item): SessionMessageContent[] => {
    if (item.type !== "text") return [item];
    const invocation = extractInjectedSkillBlocks(item.text);
    if (!invocation) return [item];
    return [
      ...invocation.skillNames.map((name): SessionMessageContent => ({ type: "skill", name })),
      ...(invocation.text ? [{ type: "text" as const, text: invocation.text }] : []),
    ];
  });
}

function extractInjectedSkillBlocks(
  text: string,
): { skillNames: string[]; text: string } | undefined {
  let remainder = text;
  const skillNames: string[] = [];
  let removedSkillBlock = false;

  while (true) {
    const openingTag = /^\s*<skill\b[^>]*>/.exec(remainder);
    if (!openingTag) {
      return removedSkillBlock
        ? { skillNames, text: remainder.trimStart() }
        : undefined;
    }

    const closingIndex = remainder.indexOf("</skill>", openingTag[0].length);
    if (closingIndex < 0) return undefined;

    const name = /\bname="([^"]+)"/.exec(openingTag[0])?.[1]?.trim();
    if (name && !skillNames.includes(name)) skillNames.push(name);

    remainder = remainder.slice(closingIndex + "</skill>".length);
    removedSkillBlock = true;
  }
}

function normalizeContent(content: unknown): SessionMessageContent[] {
  if (typeof content === "string") return [{ type: "text", text: content }];
  if (!Array.isArray(content)) return [];

  return content.flatMap((item): SessionMessageContent[] => {
    if (!item || typeof item !== "object" || !("type" in item)) return [];
    if (item.type === "text" && "text" in item && typeof item.text === "string") {
      return [{ type: "text", text: item.text }];
    }
    if (item.type === "thinking") {
      const redacted = "redacted" in item && item.redacted === true;
      return [{
        type: "thinking",
        thinking: redacted
          ? ""
          : ("thinking" in item && typeof item.thinking === "string" ? item.thinking : ""),
        redacted,
      }];
    }
    if (item.type === "image" && "mimeType" in item && typeof item.mimeType === "string") {
      return [{
        type: "image",
        mimeType: item.mimeType,
        ...("data" in item && typeof item.data === "string" ? { data: item.data } : {}),
      }];
    }
    if (
      item.type === "toolCall"
      && "id" in item
      && typeof item.id === "string"
      && "name" in item
      && typeof item.name === "string"
    ) {
      return [{
        type: "toolCall",
        id: item.id,
        name: item.name,
        argumentsSummary: safeJSONStringify("arguments" in item ? item.arguments : {}),
      }];
    }
    return [];
  });
}

function normalizeToolResultContent(content: unknown): SessionMessageContent[] {
  return normalizeContent(content).map((item) => {
    if (item.type !== "text") return item;
    return { ...item, text: stripTerminalFormatting(item.text) };
  });
}

function normalizedToolOutput(content: unknown): string {
  return normalizeToolResultContent(content)
    .map((item) => {
      if (item.type === "text") return item.text;
      if (item.type === "image") return `[image: ${item.mimeType}]`;
      if (item.type === "toolCall") return `${item.name} ${item.argumentsSummary}`;
      return "";
    })
    .filter(Boolean)
    .join("\n");
}

function truncateUTF8Middle(value: string, maximumBytes: number): string | undefined {
  const buffer = Buffer.from(value);
  if (buffer.byteLength <= maximumBytes) return undefined;

  const marker = Buffer.from("\n… [output truncated] …\n");
  const contentBudget = Math.max(0, maximumBytes - marker.byteLength);
  const headBytes = Math.ceil(contentBudget / 2);
  const tailBytes = Math.floor(contentBudget / 2);
  return Buffer.concat([
    buffer.subarray(0, headBytes),
    marker,
    buffer.subarray(buffer.byteLength - tailBytes),
  ]).toString("utf8");
}

function safeJSONStringify(value: unknown): string {
  try {
    return JSON.stringify(value) ?? "{}";
  } catch {
    return "{}";
  }
}

function recordValue(value: unknown): Record<string, unknown> | undefined {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : undefined;
}

function toolResultDetails(result: unknown): Record<string, unknown> | undefined {
  return result && typeof result === "object" && "details" in result
    ? recordValue(result.details)
    : undefined;
}

function toolOutputMetadata(result: unknown, metadata: { durationMs?: number; parentToolCallId?: string } = {}): Record<string, unknown> | undefined {
  const details = toolResultDetails(result);
  const durationMs = typeof metadata.durationMs === "number" && Number.isFinite(metadata.durationMs) && metadata.durationMs >= 0
    ? metadata.durationMs : undefined;
  if (durationMs === undefined && !metadata.parentToolCallId) return details;
  return { ...details, _piWork: { ...recordValue(details?._piWork),
    ...(durationMs === undefined ? {} : { durationMs }),
    ...(metadata.parentToolCallId ? { parentToolCallId: metadata.parentToolCallId } : {}),
  } };
}

function toolResultContent(result: unknown): SessionMessageContent[] {
  return result && typeof result === "object" && "content" in result
    ? normalizeToolResultContent(result.content)
    : [];
}

export function normalizeAgentSessionEvent(event: AgentSessionEvent): SessionHandleEvent | undefined {
  if (event.type === "message_start" && event.message.role === "assistant") {
    return { type: "assistantMessageStarted" };
  }

  if (event.type === "message_update") {
    const update = event.assistantMessageEvent;
    // Partial filter: unmapped upstream update types are intentionally dropped.
    // eslint-disable-next-line @typescript-eslint/switch-exhaustiveness-check
    switch (update.type) {
      case "text_start":
        return {
          type: "assistantContent",
          phase: "start",
          contentType: "text",
          contentIndex: update.contentIndex,
        };
      case "text_delta":
        return {
          type: "assistantContent",
          phase: "delta",
          contentType: "text",
          contentIndex: update.contentIndex,
          delta: update.delta,
        };
      case "text_end":
        return {
          type: "assistantContent",
          phase: "end",
          contentType: "text",
          contentIndex: update.contentIndex,
          content: update.content,
        };
      case "thinking_start":
        return {
          type: "assistantContent",
          phase: "start",
          contentType: "thinking",
          contentIndex: update.contentIndex,
        };
      case "thinking_delta":
        return {
          type: "assistantContent",
          phase: "delta",
          contentType: "thinking",
          contentIndex: update.contentIndex,
          delta: update.delta,
        };
      case "thinking_end":
        return {
          type: "assistantContent",
          phase: "end",
          contentType: "thinking",
          contentIndex: update.contentIndex,
          content: update.content,
        };
      case "toolcall_start": {
        const toolCall = normalizeStreamingToolCall(update.partial.content[update.contentIndex]);
        return {
          type: "assistantContent",
          phase: "start",
          contentType: "toolCall",
          contentIndex: update.contentIndex,
          ...(toolCall ? { toolCall } : {}),
        };
      }
      case "toolcall_end":
        return {
          type: "assistantContent",
          phase: "end",
          contentType: "toolCall",
          contentIndex: update.contentIndex,
          toolCall: {
            id: update.toolCall.id,
            name: update.toolCall.name,
            argumentsSummary: safeJSONStringify(update.toolCall.arguments),
          },
        };
      default:
        break;
    }
  }

  if (event.type === "tool_execution_start") {
    return {
      type: "toolStarted",
      toolCallId: event.toolCallId,
      toolName: event.toolName,
      summary: JSON.stringify(event.args),
      rawInput: recordValue(event.args) ?? {},
    };
  }

  if (event.type === "tool_execution_update") {
    return {
      type: "toolUpdated",
      toolCallId: event.toolCallId,
      toolName: event.toolName,
      output: normalizeToolOutput(event.partialResult),
      content: toolResultContent(event.partialResult),
      ...(toolResultDetails(event.partialResult)
        ? { rawOutput: toolResultDetails(event.partialResult) }
        : {}),
    };
  }

  if (event.type === "tool_execution_end") {
    return {
      type: "toolCompleted",
      toolCallId: event.toolCallId,
      toolName: event.toolName,
      output: normalizeToolOutput(event.result),
      content: toolResultContent(event.result),
      ...(toolOutputMetadata(event.result, event) ? { rawOutput: toolOutputMetadata(event.result, event) } : {}),
      isError: event.isError,
    };
  }

  return undefined;
}

function normalizeStreamingToolCall(
  content: unknown,
): Extract<SessionHandleEvent, { type: "assistantContent" }>["toolCall"] {
  if (!content || typeof content !== "object" || !("type" in content)) return undefined;
  if (
    content.type !== "toolCall"
    || !("id" in content)
    || typeof content.id !== "string"
    || !("name" in content)
    || typeof content.name !== "string"
  ) {
    return undefined;
  }
  return {
    id: content.id,
    name: content.name,
    argumentsSummary: safeJSONStringify("arguments" in content ? content.arguments : {}),
  };
}

function normalizeToolOutput(result: unknown): string {
  if (result && typeof result === "object" && "content" in result) {
    const content = normalizeContent(result.content);
    const text = content.map((item) => {
      if (item.type === "text") return item.text;
      if (item.type === "image") return `[image · ${item.mimeType}]`;
      if (item.type === "skill") return "";
      if (item.type === "thinking") return "";
      return `${item.name} ${item.argumentsSummary}`;
    }).join("\n");
    if (text) return stripTerminalFormatting(text);
  }
  return stripTerminalFormatting(safeJSONStringify(result));
}

function stripTerminalFormatting(value: string): string {
  return value
    .replace(/\u001B(?:\][^\u0007]*(?:\u0007|\u001B\\)|\[[0-?]*[ -/]*[@-~])/g, "")
    .replace(/\r\n/g, "\n")
    .replace(/\r/g, "\n");
}
