import type { ImageContent } from "@earendil-works/pi-ai";

import type {
  AccessApprovalDecision,
  AccessApprovalRequest,
  AccessMode,
} from "./access-policy.ts";

export type RunningMessageBehavior = "followUp" | "steer";

export type QueuedInput = {
  id: string;
  text: string;
  images: ImageContent[];
  behavior: RunningMessageBehavior;
};

export type SessionUsage = {
  contextUsage?: SessionContextUsage;
  used: number;
  size: number;
  cost: { amount: number; currency: "USD"; source: "provider" | "estimated" };
  responseModel?: string;
};

export type SessionCompaction = {
  id: string;
  status: "running" | "completed" | "cancelled" | "failed";
  reason?: "manual" | "threshold" | "overflow";
  timestamp: string;
  summary?: string;
  tokensBefore?: number;
  estimatedTokensAfter?: number;
  cost?: { amount: number; currency: "USD"; source: "provider" | "estimated" };
  errorMessage?: string;
  willRetry?: boolean;
};

export type SessionHandleEvent =
  | { type: "compactionChanged"; compaction: SessionCompaction; contextUsage?: SessionContextUsage }
  | { type: "usageChanged"; usage: SessionUsage }
  | { type: "inputQueueChanged"; inputs: QueuedInput[]; recoveredInputs?: QueuedInput[] }
  | { type: "inputDelivered"; input: QueuedInput }
  | {
      type: "assistantMessageStarted";
    }
  | {
      type: "assistantContent";
      phase: "start" | "delta" | "end";
      contentType: "text" | "thinking" | "toolCall";
      contentIndex: number;
      delta?: string;
      content?: string;
      toolCall?: {
        id: string;
        name: string;
        argumentsSummary: string;
      };
    }
  | {
      type: "textDelta";
      delta: string;
    }
  | {
      type: "toolStarted";
      toolCallId: string;
      toolName: string;
      summary: string;
      rawInput: Record<string, unknown>;
    }
  | {
      type: "toolUpdated";
      toolCallId: string;
      toolName: string;
      output: string;
      content: SessionMessageContent[];
      rawOutput?: Record<string, unknown>;
    }
  | {
      type: "toolCompleted";
      toolCallId: string;
      toolName: string;
      output: string;
      content: SessionMessageContent[];
      rawOutput?: Record<string, unknown>;
      isError: boolean;
    }
  | {
      type: "approvalRequested";
      approval: AccessApprovalRequest;
    }
  | {
      type: "planChanged";
      entries: SessionPlanEntry[];
    }
  | {
      type: "extensionStatusChanged";
      key: string;
      text?: string;
    }
  | {
      type: "extensionWidgetChanged";
      key: string;
      widget?: SessionExtensionWidget;
    };

export type SessionExtensionWidget = {
  lines: string[];
  placement: "aboveEditor" | "belowEditor";
};

export type SessionPlanEntry = {
  content: string;
  priority: "high" | "medium" | "low";
  status: "pending" | "in_progress" | "completed";
};

export type SessionModel = {
  provider: string;
  id: string;
  name: string;
  contextWindow: number;
  maxTokens: number;
  reasoning: boolean;
  supportsImages: boolean;
  supportsFastMode: boolean;
};

/** Which part of the request a context slice belongs to. */
export type SessionContextSegmentId =
  | "system"
  | "tools"
  | "messages"
  | "mcp"
  | "skills"
  | "context";

export type SessionContextSegment = {
  id: SessionContextSegmentId;
  tokens: number;
};

export type SessionContextUsage = {
  tokens: number | null;
  contextWindow: number;
  percent: number | null;
  /** Estimated split of `tokens`, scaled to add up to it exactly. */
  segments?: SessionContextSegment[];
};

export type SessionThinkingLevel =
  | "off"
  | "minimal"
  | "low"
  | "medium"
  | "high"
  | "xhigh"
  | "max";

export type SessionThinkingState = {
  thinkingLevel: SessionThinkingLevel;
  availableThinkingLevels: SessionThinkingLevel[];
};

export type SessionModelOption = "fastMode" | "oneMillionContext";

export type SessionModelOptionState = {
  supported: boolean;
  enabled: boolean;
};

export type SessionModelOptions = {
  fastMode: SessionModelOptionState;
  oneMillionContext: SessionModelOptionState;
};

export type SessionModelOptionSelection = {
  model: SessionModel;
  contextUsage?: SessionContextUsage;
  modelOptions: SessionModelOptions;
};

export type SessionMessageContent =
  | { type: "text"; text: string }
  | { type: "skill"; name: string }
  | { type: "thinking"; thinking: string; redacted: boolean }
  | { type: "image"; mimeType: string; data?: string }
  | { type: "toolCall"; id: string; name: string; argumentsSummary: string };

export type SessionMessage = {
  id: string;
  role: "user" | "assistant" | "tool" | "system";
  content: SessionMessageContent[];
  timestamp: string;
  provider?: string;
  model?: string;
  responseModel?: string;
  rawOutput?: Record<string, unknown>;
  stopReason?: string;
  errorMessage?: string;
  toolCallId?: string;
  toolName?: string;
  isError?: boolean;
  toolOutputTruncated?: boolean;
  toolOutputBytes?: number;
  compaction?: SessionCompaction;
};

export type SessionSlashCommand = {
  name: string;
  description?: string;
  source: "extension" | "skill";
};

export type SessionHandleSnapshot = {
  session: {
    id: string;
    path: string;
    cwd: string;
    title: string;
  };
  messages: SessionMessage[];
  promptIndex?: SessionPromptIndexEntry[];
  history?: {
    revision: string;
    nextCursor: string | null;
    hasMore: boolean;
  };
  gitBranch?: string;
  model: SessionModel | null;
  contextUsage?: SessionContextUsage;
  usage?: SessionUsage;
  thinkingLevel: SessionThinkingLevel;
  availableThinkingLevels: SessionThinkingLevel[];
  modelOptions: SessionModelOptions;
  accessMode: AccessMode;
  pendingApprovals: AccessApprovalRequest[];
  plan?: SessionPlanEntry[];
  extensionStatuses?: Record<string, string>;
  extensionWidgets?: Record<string, SessionExtensionWidget>;
  queuedInputs?: QueuedInput[];
  compaction?: SessionCompaction;
};

export type SessionPromptIndexEntry = {
  /** Stable message id, the same id the normalized transcript page carries. */
  id: string;
  /** User-visible prompt text; attachment-only prompts may be empty. */
  text: string;
  imageCount: number;
  /** Absolute position in the raw active-branch transcript. */
  position: number;
};

export type SessionTranscriptPage = {
  sessionId: string;
  messages: SessionMessage[];
  revision: string;
  nextCursor: string | null;
  hasMore: boolean;
};

export type SessionSnapshot = SessionHandleSnapshot & {
  state: "running" | "idle";
  sequence: number;
  turnId: string | null;
};

export interface SessionHandle {
  readonly sessionId: string;
  descriptor(): SessionHandleSnapshot["session"];
  snapshot(options?: { messageLimit?: number }): SessionHandleSnapshot;
  transcriptPage(cursor: string, limit: number): SessionTranscriptPage;
  toolOutput(toolCallId: string): string;
  exportHtml(outputPath: string): Promise<string>;
  contextUsage(): SessionContextUsage | undefined;
  commands(): SessionSlashCommand[];
  rename(title: string): string;
  setGitBranch(branch: string): string;
  setModel(provider: string, modelId: string): Promise<SessionModel>;
  setThinkingLevel(level: SessionThinkingLevel): SessionThinkingState;
  setModelOption(
    option: SessionModelOption,
    enabled: boolean,
  ): Promise<SessionModelOptionSelection>;
  setAccessMode(mode: AccessMode): AccessMode;
  resolveApproval(requestId: string, decision: AccessApprovalDecision): void;
  prompt(text: string, images?: ImageContent[]): Promise<void>;
  enqueueInput?(input: QueuedInput): Promise<"queued" | "handled">;
  clearInputQueue?(): QueuedInput[];
  waitForIdle?(): Promise<void>;
  compact?(instructions?: string): Promise<void>;
  cancelCompaction?(): void;
  abort(): Promise<void>;
  reload(): Promise<void>;
  dispose(): void;
  subscribe(listener: (event: SessionHandleEvent) => void): () => void;
}

export type SessionRegistryEvent =
  | { event: "session.compactionChanged"; payload: { sessionId: string; sequence: number; compaction: SessionCompaction; contextUsage?: SessionContextUsage } }
  | { event: "session.usageChanged"; payload: SessionUsage & { sessionId: string; sequence: number } }
  | { event: "session.inputQueueChanged"; payload: { sessionId: string; sequence: number; inputs: QueuedInput[]; recoveredInputs?: QueuedInput[] } }
  | { event: "session.inputDelivered"; payload: { sessionId: string; sequence: number; input: QueuedInput } }
  | {
      event: "session.stateChanged";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string;
        state: "running" | "idle";
        contextUsage?: SessionContextUsage;
      };
    }
  | {
      event: "session.error";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string;
        code: "agent_error";
        message: string;
      };
    }
  | {
      event: "session.messageDelta";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string;
        delta: string;
      };
    }
  | {
      event: "session.assistantContent";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string;
        generationIndex: number;
        phase: "start" | "delta" | "end";
        contentType: "text" | "thinking" | "toolCall";
        contentIndex: number;
        delta?: string;
        content?: string;
        toolCall?: {
          id: string;
          name: string;
          argumentsSummary: string;
        };
      };
    }
  | {
      event: "session.toolStarted";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string;
        toolCallId: string;
        toolName: string;
        summary: string;
        rawInput: Record<string, unknown>;
      };
    }
  | {
      event: "session.toolUpdated";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string;
        toolCallId: string;
        toolName: string;
        output: string;
        content: SessionMessageContent[];
        rawOutput?: Record<string, unknown>;
      };
    }
  | {
      event: "session.toolCompleted";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string;
        toolCallId: string;
        toolName: string;
        output: string;
        content: SessionMessageContent[];
        rawOutput?: Record<string, unknown>;
        isError: boolean;
      };
    }
  | {
      event: "session.approvalRequested";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string;
        requestId: string;
        toolCallId: string;
        toolName: string;
        summary: string;
      };
    }
  | {
      event: "session.planChanged";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string | null;
        entries: SessionPlanEntry[];
      };
    }
  | {
      event: "session.extensionStatusChanged";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string | null;
        key: string;
        text?: string;
      };
    }
  | {
      event: "session.extensionWidgetChanged";
      payload: {
        sessionId: string;
        sequence: number;
        turnId: string | null;
        key: string;
        widget?: SessionExtensionWidget;
      };
    };

export type PromptAccepted = {
  accepted: true;
  sessionId: string;
  turnId: string;
};

export class SessionRegistryError extends Error {
  constructor(
    readonly code: string,
    message: string,
  ) {
    super(message);
  }
}

type ManagedSession = {
  handle: SessionHandle;
  sequence: number;
  assistantGenerationIndex: number;
  activeTurnId?: string;
  activeTurnCompletion?: Promise<"end_turn" | "cancelled">;
  activeTurnCancelled: boolean;
  reloadPending: boolean;
  reloading: boolean;
  unsubscribe: () => void;
  closed: boolean;
  inputRequests: Map<string, Promise<{ disposition: "queued" | "handled" }>>;
  inputTail: Promise<unknown>;
  manualCompacting?: boolean;
  manualInputs?: QueuedInput[];
  compactionInputs?: QueuedInput[];
};

export class SessionRegistry {
  private readonly sessions = new Map<string, ManagedSession>();

  constructor(private readonly emit: (event: SessionRegistryEvent) => void) {}

  register(handle: SessionHandle): void {
    if (this.sessions.has(handle.sessionId)) {
      handle.dispose();
      throw new SessionRegistryError(
        "session_already_open",
        `Session is already open: ${handle.sessionId}`,
      );
    }
    const managed: ManagedSession = {
      handle,
      sequence: 0,
      assistantGenerationIndex: -1,
      activeTurnCancelled: false,
      reloadPending: false,
      reloading: false,
      unsubscribe: () => {},
      closed: false,
      inputRequests: new Map(),
      inputTail: Promise.resolve(),
    };
    managed.unsubscribe = handle.subscribe((event) => this.consume(managed, event));
    this.sessions.set(handle.sessionId, managed);
  }

  snapshot(sessionId: string): SessionSnapshot {
    const managed = this.requireSession(sessionId);
    const snapshot = managed.handle.snapshot({ messageLimit: 40 });
    return {
      ...snapshot,
      ...(managed.manualCompacting ? { queuedInputs: managed.manualInputs ?? [] }
        : managed.compactionInputs?.length ? { queuedInputs: [
            ...(snapshot.queuedInputs ?? []), ...managed.compactionInputs,
          ] } : {}),
      state: managed.activeTurnId ? "running" : "idle",
      sequence: managed.sequence,
      turnId: managed.activeTurnId ?? null,
    };
  }

  transcriptPage(sessionId: string, cursor: string, limit: number): SessionTranscriptPage {
    return this.requireSession(sessionId).handle.transcriptPage(cursor, limit);
  }

  toolOutput(sessionId: string, toolCallId: string): string {
    return this.requireSession(sessionId).handle.toolOutput(toolCallId);
  }

  async exportHtml(
    sessionId: string,
    outputPath: string,
  ): Promise<{ sessionId: string; path: string }> {
    const path = await this.requireSession(sessionId).handle.exportHtml(outputPath);
    return { sessionId, path };
  }

  descriptor(sessionId: string): SessionHandleSnapshot["session"] | undefined {
    return this.sessions.get(sessionId)?.handle.descriptor();
  }

  async compact(sessionId: string, instructions?: string): Promise<void> {
    const managed = this.requireSession(sessionId);
    if (managed.activeTurnId || managed.reloading || !managed.handle.compact) {
      throw new SessionRegistryError("session_busy", "Session must be idle to compact manually");
    }
    const turnId = `compaction:${crypto.randomUUID()}`;
    managed.activeTurnId = turnId;
    managed.activeTurnCancelled = false;
    managed.manualCompacting = true;
    managed.manualInputs = [];
    managed.inputRequests.clear();
    this.emitState(managed, turnId, "running");
    let succeeded = false;
    try {
      await managed.handle.compact(instructions);
      succeeded = true;
    } catch {
      // The compaction outcome is delivered as a structured event, not a run error.
    } finally {
      await this.settleManualCompaction(managed, turnId, succeeded);
    }
  }

  /** Manual compaction settles outside `finally` so an early exit cannot swallow a thrown error. */
  private async settleManualCompaction(
    managed: ManagedSession,
    turnId: string,
    succeeded: boolean,
  ): Promise<void> {
    const inputs = managed.manualInputs ?? [];
    managed.manualInputs = [];
    managed.manualCompacting = false;
    managed.activeTurnId = undefined;
    if (managed.closed) return;
    this.consume(managed, { type: "inputQueueChanged", inputs: [],
      ...(!succeeded && inputs.length ? { recoveredInputs: inputs } : {}) });
    if (managed.reloadPending) await this.reloadPendingSession(managed);
    if (managed.closed) return;
    this.emitState(managed, turnId, "idle");
    if (!succeeded || !inputs.length || managed.activeTurnCancelled) return;
    const [first, ...rest] = inputs;
    if (!first) return;
    const nextTurn = crypto.randomUUID();
    this.consume(managed, { type: "inputDelivered", input: first });
    this.prompt(managed.handle.sessionId, nextTurn, first.text, first.images);
    for (const input of rest) {
      try { await this.enqueueInput(managed.handle.sessionId, input); }
      catch { this.consume(managed, { type: "inputQueueChanged", inputs: managed.handle.snapshot().queuedInputs ?? [], recoveredInputs: [input] }); }
    }
  }

  cancelCompaction(sessionId: string): void {
    const managed = this.requireSession(sessionId);
    if (!managed.manualCompacting && managed.handle.snapshot().compaction?.status !== "running") return;
    // Recover pending inputs before cancellation can settle the run.
    if (managed.manualCompacting) {
      const inputs = managed.manualInputs ?? [];
      managed.manualInputs = [];
      this.consume(managed, { type: "inputQueueChanged", inputs: [], recoveredInputs: inputs });
    } else {
      const recoveredInputs = managed.compactionInputs ?? [];
      managed.compactionInputs = [];
      managed.handle.clearInputQueue?.();
      if (recoveredInputs.length) this.consume(managed, { type: "inputQueueChanged",
        inputs: [], recoveredInputs });
    }
    managed.handle.cancelCompaction?.();
  }

  commands(sessionId: string): SessionSlashCommand[] {
    return this.requireSession(sessionId).handle.commands();
  }

  rename(sessionId: string, title: string): { sessionId: string; title: string } {
    const managed = this.requireSession(sessionId);
    return { sessionId, title: managed.handle.rename(title) };
  }

  setGitBranch(
    sessionId: string,
    branch: string,
  ): { sessionId: string; branch: string } {
    const managed = this.requireSession(sessionId);
    return { sessionId, branch: managed.handle.setGitBranch(branch) };
  }

  async setModel(
    sessionId: string,
    provider: string,
    modelId: string,
  ): Promise<{
    sessionId: string;
    model: SessionModel;
    contextUsage?: SessionContextUsage;
    modelOptions: SessionModelOptions;
  } & SessionThinkingState> {
    const managed = this.requireSession(sessionId);
    const model = await managed.handle.setModel(provider, modelId);
    const snapshot = managed.handle.snapshot();
    return {
      sessionId,
      model,
      ...(snapshot.contextUsage ? { contextUsage: snapshot.contextUsage } : {}),
      thinkingLevel: snapshot.thinkingLevel,
      availableThinkingLevels: snapshot.availableThinkingLevels,
      modelOptions: snapshot.modelOptions,
    };
  }

  setThinkingLevel(
    sessionId: string,
    level: SessionThinkingLevel,
  ): { sessionId: string } & SessionThinkingState {
    const managed = this.requireSession(sessionId);
    return { sessionId, ...managed.handle.setThinkingLevel(level) };
  }

  async setModelOption(
    sessionId: string,
    option: SessionModelOption,
    enabled: boolean,
  ): Promise<{ sessionId: string } & SessionModelOptionSelection> {
    const managed = this.requireSession(sessionId);
    return {
      sessionId,
      ...await managed.handle.setModelOption(option, enabled),
    };
  }

  setAccessMode(
    sessionId: string,
    mode: AccessMode,
  ): { sessionId: string; accessMode: AccessMode } {
    const managed = this.requireSession(sessionId);
    return { sessionId, accessMode: managed.handle.setAccessMode(mode) };
  }

  resolveApproval(
    sessionId: string,
    requestId: string,
    decision: AccessApprovalDecision,
  ): { sessionId: string; requestId: string; decision: AccessApprovalDecision } {
    const managed = this.requireSession(sessionId);
    managed.handle.resolveApproval(requestId, decision);
    return { sessionId, requestId, decision };
  }

  prompt(
    sessionId: string,
    turnId: string,
    text: string,
    images: ImageContent[] = [],
  ): PromptAccepted {
    const managed = this.sessions.get(sessionId);
    if (!managed) {
      throw new SessionRegistryError("session_not_found", `Session not found: ${sessionId}`);
    }
    if (managed.activeTurnId || managed.reloading) {
      throw new SessionRegistryError("session_busy", `Session is already running: ${sessionId}`);
    }
    if (images.length > 0 && managed.handle.snapshot().model?.supportsImages !== true) {
      throw new SessionRegistryError(
        "model_does_not_support_images",
        "Selected model does not support images",
      );
    }

    managed.activeTurnId = turnId;
    managed.inputRequests.clear();
    managed.activeTurnCancelled = false;
    managed.assistantGenerationIndex = -1;
    this.emitState(managed, turnId, "running");
    const completion = managed.handle.prompt(text, images).then(async (): Promise<"end_turn" | "cancelled"> => {
      // Input handlers may still be awaiting extensions when the initial run ends.
      // Keep the run owned until all accepted submissions and native queued work settle.
      while (true) {
        const tail = managed.inputTail;
        await tail.catch(() => {});
        await managed.handle.waitForIdle?.();
        if (tail === managed.inputTail) break;
      }
      const stopReason = managed.activeTurnCancelled ? "cancelled" : "end_turn";
      if (managed.closed) return stopReason;
      managed.activeTurnId = undefined;
      if (managed.reloadPending) await this.reloadPendingSession(managed);
      if (managed.closed) return stopReason;
      this.emitState(managed, turnId, "idle");
      return stopReason;
    }).catch((error: unknown): "end_turn" | "cancelled" => {
      if (managed.closed) return managed.activeTurnCancelled ? "cancelled" : "end_turn";
      if (managed.activeTurnCancelled) {
        managed.activeTurnId = undefined;
        this.emitState(managed, turnId, "idle");
        return "cancelled";
      }
      managed.activeTurnId = undefined;
      managed.sequence += 1;
      this.emit({
        event: "session.error",
        payload: {
          sessionId,
          sequence: managed.sequence,
          turnId,
          code: "agent_error",
          message: error instanceof Error ? error.message : String(error),
        },
      });
      throw error;
    });
    managed.activeTurnCompletion = completion;
    void completion.catch(() => {});

    return { accepted: true, sessionId, turnId };
  }

  promptCompletion(sessionId: string, turnId: string): Promise<"end_turn" | "cancelled"> {
    const managed = this.requireSession(sessionId);
    if (managed.activeTurnId !== turnId || !managed.activeTurnCompletion) {
      throw new SessionRegistryError("turn_not_found", `Turn is not running: ${turnId}`);
    }
    return managed.activeTurnCompletion;
  }

  async enqueueInput(sessionId: string, input: QueuedInput): Promise<{ disposition: "queued" | "handled" }> {
    const managed = this.requireSession(sessionId);
    const existing = managed.inputRequests.get(input.id);
    if (existing) return existing;
    if (!managed.activeTurnId || managed.activeTurnCancelled || managed.reloading) {
      throw new SessionRegistryError("session_busy", "Session is no longer accepting queued input; retry when idle");
    }
    if (managed.manualCompacting || managed.compactionInputs) {
      if (input.images.length > 0 && managed.handle.snapshot().model?.supportsImages !== true) {
        throw new SessionRegistryError("model_does_not_support_images", "Selected model does not support images");
      }
      let pending = managed.manualCompacting ? managed.manualInputs : managed.compactionInputs;
      if (!pending) {
        pending = [];
        if (managed.manualCompacting) managed.manualInputs = pending;
        else managed.compactionInputs = pending;
      }
      pending.push(input);
      this.consume(managed, { type: "inputQueueChanged", inputs: managed.manualCompacting
        ? [...pending] : managed.handle.snapshot().queuedInputs ?? [] });
      const accepted = Promise.resolve({ disposition: "queued" as const });
      managed.inputRequests.set(input.id, accepted);
      return accepted;
    }
    if (input.images.length > 0 && managed.handle.snapshot().model?.supportsImages !== true) {
      throw new SessionRegistryError("model_does_not_support_images", "Selected model does not support images");
    }
    const request = managed.inputTail.catch(() => {}).then(async () => {
      if (managed.activeTurnCancelled || managed.closed || !managed.handle.enqueueInput) {
        throw new SessionRegistryError("session_busy", "Session is stopping or does not support queued input");
      }
      return { disposition: await managed.handle.enqueueInput(input) };
    });
    managed.inputRequests.set(input.id, request);
    managed.inputTail = request;
    // Bound idempotency history without evicting requests from the active run.
    return request;
  }

  async clearInputQueue(sessionId: string): Promise<{ inputs: QueuedInput[] }> {
    const managed = this.requireSession(sessionId);
    await managed.inputTail.catch(() => {});
    if (managed.manualCompacting) {
      const inputs = managed.manualInputs ?? [];
      managed.manualInputs = [];
      this.consume(managed, { type: "inputQueueChanged", inputs: [], recoveredInputs: inputs });
      return { inputs };
    }
    const held = managed.compactionInputs ?? [];
    if (managed.compactionInputs) managed.compactionInputs = [];
    const inputs = [...(managed.handle.clearInputQueue?.() ?? []), ...held];
    if (held.length) this.consume(managed, { type: "inputQueueChanged", inputs: [], recoveredInputs: held });
    return { inputs };
  }

  async abort(sessionId: string): Promise<void> {
    const managed = this.sessions.get(sessionId);
    if (!managed) throw new Error(`Session not found: ${sessionId}`);
    if (managed.activeTurnId) managed.activeTurnCancelled = true;
    if (managed.manualCompacting) this.cancelCompaction(sessionId);
    // Clear both before and after in-flight input handlers to prevent queued work restarting.
    managed.handle.clearInputQueue?.();
    const abort = managed.handle.abort();
    await managed.inputTail.catch(() => {});
    managed.handle.clearInputQueue?.();
    await abort;
    // A preflight that was already awaiting an extension can start a run after the first abort.
    if (managed.inputRequests.size > 0) await managed.handle.abort();
  }

  async reloadExtensions(): Promise<{ reloaded: string[]; deferred: string[] }> {
    const reloaded: string[] = [];
    const deferred: string[] = [];
    for (const managed of this.sessions.values()) {
      if (managed.activeTurnId || managed.reloading) {
        managed.reloadPending = true;
        deferred.push(managed.handle.sessionId);
        continue;
      }
      await this.reloadSession(managed);
      reloaded.push(managed.handle.sessionId);
    }
    return { reloaded, deferred };
  }

  close(sessionId: string): void {
    const managed = this.requireSession(sessionId);
    managed.closed = true;
    managed.unsubscribe();
    managed.handle.dispose();
    this.sessions.delete(sessionId);
  }

  async closeSession(sessionId: string): Promise<void> {
    const managed = this.requireSession(sessionId);
    try {
      if (managed.activeTurnId) {
        managed.activeTurnCancelled = true;
        await managed.handle.abort();
      }
    } finally {
      this.close(sessionId);
    }
  }

  private async reloadPendingSession(managed: ManagedSession): Promise<void> {
    while (managed.reloadPending && !managed.closed) {
      managed.reloadPending = false;
      await this.reloadSession(managed);
    }
  }

  private async reloadSession(managed: ManagedSession): Promise<void> {
    managed.reloading = true;
    try {
      await managed.handle.reload();
    } finally {
      managed.reloading = false;
    }
  }

  closeAll(): void {
    for (const sessionId of Array.from(this.sessions.keys())) {
      this.close(sessionId);
    }
  }

  private consume(managed: ManagedSession, event: SessionHandleEvent): void {
    const turnId = managed.activeTurnId;
    if (event.type === "compactionChanged") {
      if (event.compaction.status === "running" && !managed.manualCompacting) {
        managed.compactionInputs = [];
      }
      managed.sequence += 1;
      this.emit({ event: "session.compactionChanged", payload: {
        sessionId: managed.handle.sessionId, sequence: managed.sequence,
        compaction: event.compaction, contextUsage: event.contextUsage,
      } });
      if (event.compaction.status !== "running" && managed.compactionInputs) {
        const held = managed.compactionInputs;
        managed.compactionInputs = undefined;
        if (event.compaction.status !== "completed" || managed.activeTurnCancelled) {
          this.consume(managed, { type: "inputQueueChanged", inputs: managed.handle.snapshot().queuedInputs ?? [], recoveredInputs: held });
        } else if (held.length) {
          // Do not run asynchronous input extensions while summarization is active.
          // The enclosing prompt already waits for inputTail before settling.
          managed.inputTail = managed.inputTail.catch(() => {}).then(async () => {
            for (const input of held) {
              if (managed.closed) return;
              try {
                if (managed.closed || managed.activeTurnCancelled || !managed.handle.enqueueInput) throw new Error("Session stopped");
                await managed.handle.enqueueInput(input);
              } catch {
                this.consume(managed, { type: "inputQueueChanged", inputs: managed.handle.snapshot().queuedInputs ?? [], recoveredInputs: [input] });
              }
            }
            if (!managed.closed) this.consume(managed, { type: "inputQueueChanged", inputs: managed.handle.snapshot().queuedInputs ?? [] });
          });
        }
      }
      return;
    }
    if (event.type === "usageChanged") {
      managed.sequence += 1;
      this.emit({ event: "session.usageChanged", payload: {
        sessionId: managed.handle.sessionId, sequence: managed.sequence, ...event.usage,
      } });
      return;
    }
    if (event.type === "inputQueueChanged" || event.type === "inputDelivered") {
      managed.sequence += 1;
      const common = { sessionId: managed.handle.sessionId, sequence: managed.sequence };
      if (event.type === "inputQueueChanged") {
        this.emit({ event: "session.inputQueueChanged", payload: { ...common, inputs: [...event.inputs, ...(managed.compactionInputs ?? [])], recoveredInputs: event.recoveredInputs } });
      } else {
        this.emit({ event: "session.inputDelivered", payload: { ...common, input: event.input } });
      }
      return;
    }
    if (event.type === "planChanged") {
      managed.sequence += 1;
      this.emit({
        event: "session.planChanged",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId: turnId ?? null,
          entries: event.entries,
        },
      });
      return;
    }

    if (event.type === "extensionStatusChanged") {
      managed.sequence += 1;
      this.emit({
        event: "session.extensionStatusChanged",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId: turnId ?? null,
          key: event.key,
          ...(event.text === undefined ? {} : { text: event.text }),
        },
      });
      return;
    }

    if (event.type === "extensionWidgetChanged") {
      managed.sequence += 1;
      this.emit({
        event: "session.extensionWidgetChanged",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId: turnId ?? null,
          key: event.key,
          ...(event.widget === undefined ? {} : { widget: event.widget }),
        },
      });
      return;
    }

    if (!turnId) return;

    if (event.type === "assistantMessageStarted") {
      managed.assistantGenerationIndex += 1;
      return;
    }

    if (event.type === "assistantContent") {
      if (managed.assistantGenerationIndex < 0) {
        managed.assistantGenerationIndex = 0;
      }
      managed.sequence += 1;
      this.emit({
        event: "session.assistantContent",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId,
          generationIndex: managed.assistantGenerationIndex,
          phase: event.phase,
          contentType: event.contentType,
          contentIndex: event.contentIndex,
          ...(event.delta !== undefined ? { delta: event.delta } : {}),
          ...(event.content !== undefined ? { content: event.content } : {}),
          ...(event.toolCall ? { toolCall: event.toolCall } : {}),
        },
      });
      return;
    }

    if (event.type === "textDelta") {
      managed.sequence += 1;
      this.emit({
        event: "session.messageDelta",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId,
          delta: event.delta,
        },
      });
      return;
    }

    if (event.type === "toolStarted") {
      managed.sequence += 1;
      this.emit({
        event: "session.toolStarted",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId,
          toolCallId: event.toolCallId,
          toolName: event.toolName,
          summary: event.summary,
          rawInput: event.rawInput,
        },
      });
      return;
    }

    if (event.type === "toolUpdated") {
      managed.sequence += 1;
      this.emit({
        event: "session.toolUpdated",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId,
          toolCallId: event.toolCallId,
          toolName: event.toolName,
          output: event.output,
          content: event.content,
          ...(event.rawOutput ? { rawOutput: event.rawOutput } : {}),
        },
      });
      return;
    }

    if (event.type === "toolCompleted") {
      managed.sequence += 1;
      this.emit({
        event: "session.toolCompleted",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId,
          toolCallId: event.toolCallId,
          toolName: event.toolName,
          output: event.output,
          content: event.content,
          ...(event.rawOutput ? { rawOutput: event.rawOutput } : {}),
          isError: event.isError,
        },
      });
      return;
    }

    if (event.type === "approvalRequested") {
      managed.sequence += 1;
      this.emit({
        event: "session.approvalRequested",
        payload: {
          sessionId: managed.handle.sessionId,
          sequence: managed.sequence,
          turnId,
          requestId: event.approval.id,
          toolCallId: event.approval.toolCallId,
          toolName: event.approval.toolName,
          summary: event.approval.summary,
        },
      });
    }
  }

  private emitState(
    managed: ManagedSession,
    turnId: string,
    state: "running" | "idle",
  ): void {
    managed.sequence += 1;
    const contextUsage = state === "idle" ? managed.handle.contextUsage() : undefined;
    this.emit({
      event: "session.stateChanged",
      payload: {
        sessionId: managed.handle.sessionId,
        sequence: managed.sequence,
        turnId,
        state,
        ...(contextUsage ? { contextUsage } : {}),
      },
    });
  }

  private requireSession(sessionId: string): ManagedSession {
    const managed = this.sessions.get(sessionId);
    if (!managed) {
      throw new SessionRegistryError("session_not_found", `Session not found: ${sessionId}`);
    }
    return managed;
  }
}
