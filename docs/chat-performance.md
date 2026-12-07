# Conversation rendering and energy use

The event reducer consumes every delivered host event in order. Raw tool progress is coalesced in the Host over a fixed 50 ms window, before normalization and sequence assignment. Every non-progress event flushes the buffer; text deltas, approvals and terminal events are never coalesced. UI presentation is intentionally less frequent:

- Text, thinking deltas, tool output updates and usage updates share an 80 ms fixed publication window. This is a throttle, not a debounce: continuous output cannot postpone publication indefinitely.
- Completion, errors, approvals, configuration changes and explicit store operations immediately publish the latest reducer state and cancel any scheduled publication. Store shutdown also flushes received text.
- `recordsPublisher` supplies current snapshots to non-view subscribers. `recordUpdates` identifies changed sessions. Streaming content does not emit the store's global `objectWillChange` unless workspace-visible run state or session identity changes. `ChatView` only invalidates for its active/presented session.
- Each tool row retains one input presentation keyed by its name, raw input and summary. Output/status updates reuse it; edit header statistics and expanded details share their computed diffs. Full input formatting is lazy, and arbitrary ACP diffs use a one-entry per-view cache.
- Unchanged message rows use explicit equality. Rows within the viewport plus a 1.5-screen buffer stay mounted; farther rows keep their measured height as a placeholder, so document geometry, anchor math and the prompt rail are unchanged. Navigation, history restoration, unmeasured rows, streaming or mutating tool/thinking rows, and VoiceOver mount the whole bounded window.
- Token deltas are appended to a per-part buffer and materialized once per 80 ms publication window (or before a structural event). The published record is unchanged; the per-token full-string copies in both `transcript` and `messages` are gone. Snapshot repair discards any buffered delta so stale text cannot land on a newer projection.
- An assistant row derives its blocks and metadata anchor from one part scan per body pass. Message attachments decode once into a Retina-sized thumbnail cache instead of re-decoding `Data` in every body pass, and on-demand tool output keeps a 16-entry/2 MB LRU.
- Each Markdown block owns persistent parsed content. The visible prefix of a streaming block advances at display-frame cadence through `StreamRevealClock`; Host publications only move the target. Completed segments stay frozen and only the open tail is reparsed, so a frame does not rebuild the whole document. Completion flushes one final full parse. Thinking text parses its target once per Host publication and slices an attributed prefix per frame. Streaming prefixes do not enter the bounded shared Markdown cache on each revision.
- Streaming Markdown is not parsed while its row is more than one viewport away from the reader, or while the app/window is hidden or fully occluded. Text keeps accumulating in the store; the next visible tick or completion renders it. Completion always performs the final full parse.
- Block-level rendering is the default. `PIWORK_MARKDOWN_BLOCK_MEMO` selects the strategy for A/B runs: unset or `3` = memoized blocks with only the newest six mounted and measured placeholders above, `1` = memoized blocks all mounted, `2` = memoized blocks in a `LazyVStack` (measurement only), `0` = the previous whole-document view. It splits the frozen prefix into top-level blocks (`StreamingMarkdownSegmenter`), renders each through its own `.equatable()` `Markdown` view, and collapses back to one exact parse on completion. Measured with `scripts/benchmark-markdown-streaming.sh` under `Theme.gitHub`: 4.6 KB streaming reply 71.6 ms/tick (whole document) → 32.7 (memoized) → 3.9 (memoized + lazy) → 10.0 (memoized + window); 9.2 KB 83.2 → 41.1 → 2.6 → 12.4 ms/tick. Parsing is not the cost (0.12 ms for the same fixture); eager SwiftUI layout is, because `BlockSequence` re-measures every block each tick.
- The lazy variant is measurement-only: a `LazyVStack` reports a 28 pt (4.6 KB) to 595 pt (9.2 KB) smaller document at the top than at the bottom, which corrupts document-coordinate anchor frames. The windowed variant reports the same document height at every scroll position, and `AssistantMarkdownPresentation.resetToken` plus `dynamicTypeSize` invalidate cached block heights when segment ids restart or text metrics change.
- Segment spacing reproduces `BlockSequence`'s rule `max(previous.bottom, next.top)` from `Theme.gitHub` (headings 24/16, paragraphs, code blocks and tables 0/16, thematic breaks 24/24, lists and blockquotes unspecified). `testSegmentedLayoutMatchesWholeDocumentHeight` asserts the segmented layout occupies exactly the same height as a single whole-document `Markdown` view at the same width, so a theme change fails the test instead of drifting silently.
- `AssistantMarkdownAccessibility.isVoiceOverEnabled` forces the windowed mode to mount every block, matching the transcript row policy, so reading a long reply with VoiceOver always sees the complete document. Off the tail, `AssistantMarkdownBlocksView` now uses a scroll-driven window instead of mounting all blocks: an AppKit observer reports the block band intersecting the viewport plus one screen of buffer, and the rest keep their exact measured height. This is Zed's "cache measurements, not layouts" policy: leaving the tail no longer mounts every block in one frame, and returning does not unmount everything at once. The active streaming tail always stays mounted because its height changes between revisions.
- Block-level rendering trades two things for that cost: each segment's first block loses the theme's 24 pt top margin (compensated by a fixed `segmentSpacing` in `AssistantMarkdownBlocksView`), and text selection cannot span segment boundaries. `LazyVStack` additionally makes row height lazy, which conflicts with the existing anchor/geometry measurement and must be verified before it is enabled by default.
- Streaming Markdown keeps a parsed frozen prefix and reparses only the active tail. Boundaries are only taken after a blank line that starts a new top-level block; fences, blockquotes, lists, tables, indented code, HTML and link reference definitions are never split. The finalized message gets one full parse on completion, so the stored result is identical to the old path.
- Auto-follow responds to message insertion and measured content height, not event sequence numbers. Scroll requests share a 50 ms window and are cancelled on navigation/disappearance. Manual scroll pause is respected.
- A streaming row that leaves the parse gate keeps its pending text. When it re-enters the viewport between tokens, an `NSView` visibility observer calls `AssistantMarkdownPresentation.resumeIfVisible()`, so a pause in the stream cannot leave stale content on screen until the next token.
- Reading-position snapshots are sampled at most every 150 ms. Scrolling changes the anchor by more than the store's 0.5 pt write tolerance on every frame, so the write guard alone still allowed an O(rows) anchor scan per bounds notification. The scroll-end report lands after the 150 ms window, so the final position is retained.
- Mermaid diagrams rasterize through `MermaidRenderer.renderImage` off the scroll path, keyed by source and appearance in a bounded image cache. A remount is a synchronous cache hit; the first render reserves an estimated placeholder height and then replaces it. `MermaidRenderingTests` now counts opaque pixels, so "block has height but paints nothing" fails CI instead of passing a `size > 10` assertion.


## Verification

Regression coverage lives in `SessionStoreTests`, `SessionStoreReducerTests`, `AssistantMarkdownPresentationTests`, `SessionComposerTests`, `MessageImageThumbnailCacheTests` and `AssistantTimelinePresentationTests`. Run `scripts/test-native.sh`; full XCTest execution requires Xcode, while Command Line Tools can compile the app and run the existing native checks.

`scripts/benchmark-streaming-append.sh` runs the opt-in token-path scaling guard (`PERF_STREAMING_APPEND=1`). It compares 10k vs 40k deltas with a fixed number of publication flushes and prints the ratio plus the saved per-token copy reference; this isolates the append path from wall-clock publication cadence.

`scripts/benchmark-markdown-window.sh` builds the real `ChatView` into a staged
Release SwiftPM package, drives the deterministic host through open/history/
streaming/switch scenarios and prints `MARKDOWN_PERF` lines. It now **fails the
run** when a scenario disappears or a metric leaves the budget in
`scripts/markdown-budget.json` (checked by `scripts/check-markdown-budget.py`).
Budgets are ratios against the same run's `open_cold_1000` CPU, so they follow
machine speed; absolute `gap_p95_ms`/`gap_max_ms` caps apply to batch 40 only.
Measured 2026-12-05 (M5, macOS 26.6, `PERF_RUNS=40a PERF_ITERATIONS=1`):
`stream_follow_tail` = 0.98× open-cold CPU, `gap_p95` 63 ms, `gap_max` 985 ms;
`stream_reading_history` = 0.19×, `gap_p95` 6.8 ms. CI runs the same gate from
`.github/workflows/chat-performance.yml` on chat-path pull requests, `main`
pushes and weekdays at 03:00 UTC.

For energy comparisons, use the same transcript/model and compare CPU time during sustained generation, then after completion, with the window both visible and hidden. Include a background session, expanded history, long Markdown/code blocks, manual scrolling, approval, stop/error and navigation during generation. Do not infer a battery-life improvement solely from fewer UI publications; profile the built app on the same workload.

The industry checklist this implementation is measured against, the four costs the benchmarks above do not cover (interactive scrolling, per-event hit testing, eager whole-window layout, settings observation) and the ad-hoc probes used to measure them are in [`chat-performance-gaps.md`](chat-performance-gaps.md).

Sidebar (project/session list) scroll cost is tracked separately in
[`sidebar-scroll-performance.md`](sidebar-scroll-performance.md): 0.1.59 removed
content-delta invalidation, but per-row `List`/SwiftUI rendering and the macOS 26
glass backdrop were never measured or gated.
