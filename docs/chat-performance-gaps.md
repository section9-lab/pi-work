# Chat performance gaps: industry checklist vs. current implementation

Status: investigation note, 2026-12-02. Nothing in this file changes behaviour;
it maps the shipped renderer against a checklist extracted from public
streaming-chat implementations, records what was measured on this machine, and
proposes gates for the one path that currently has none (interactive scrolling).

Machine: MacBook Air (Apple M5, 16 GB), macOS 26.6. Baseline numbers were taken
on installed Release 0.1.56; 0.1.57 ships the scroll-loop fix and the
session-scroll changes described below under "worktree" in earlier revisions.
Repo HEAD at measurement: `2accd35` plus the uncommitted transcript-scroll
work. Numbers are single-machine observations, not statistical claims.

## What this is and is not

- **Is**: a per-item map from the checklist to this repo (file:line), a record
  of the four costs the existing benchmarks do not cover, and the probes used
  to measure them.
- **Is not**: a replacement for `scripts/benchmark-transcript-acceptance.sh`,
  `scripts/benchmark-transcript-diagnosis.sh` or
  `scripts/benchmark-markdown-streaming.sh`. Those already exist and are
  stricter. This file only fills the interactive-scroll hole noted in
  [`performance/transcript-acceptance-2026-11-04.md`](performance/transcript-acceptance-2026-11-04.md)
  ("Interactive scrolling under pressure remains to be verified").

## Checklist and current state

Legend: **shipped** = Release 0.1.57; **missing** = no mechanism.

| # | Mechanism | Where it lives here | Status |
|---|---|---|---|
| 1 | Stable block identity + explicit equality | `AssistantMarkdownView.swift:176`, `:276` (`.equatable()`), `:310` (`AssistantMarkdownSegmentView: View, Equatable`) | shipped |
| 2 | Recompute only the growing tail block | `AssistantMarkdownView.swift:340` (200 ms coalescing); [`chat-performance.md`](chat-performance.md) "Each Markdown block owns persistent parsed content" | shipped |
| 3 | Parse off the main actor | Parse runs in `renderTask` (`AssistantMarkdownView.swift:391`), i.e. on the main actor. Measured 0.12 ms/document, so it is not a bottleneck | deviation, measured harmless |
| 4 | Survive half-written Markdown | `StreamingMarkdownSegmenter`: boundaries only at a blank line that starts a top-level block; fences, tables, lists, HTML and link definitions are never split | shipped (different approach: do not split, instead of repair) |
| 5 | Coalesce updates to a frame/window budget | `SessionStore.swift:1811` (80 ms publish window), `:3249`; `AssistantMarkdownView.swift:340` (200 ms); Host coalesces tool progress over 50 ms | shipped |
| 6 | Viewport-bounded work | Rows: `ChatView.swift:554`, `:815` (`virtualizedTranscriptRow`), 1.5-screen buffer at `:2562`. Blocks: `AssistantMarkdownView.swift:195` (`mountedBlockWindow = 6`), `:233`, `:268` | shipped, with documented trade-offs |
| 7 | Follow-the-tail = boolean plus one scroll | `scrollToTranscriptTail` (`ChatView.swift:949`) plus `needsTailScroll` (`ChatPresentation.swift`). A follow jump only starts when the tail left the viewport; the retry loop stops once document height is quiet for 0.15 s | shipped |
| 8 | High-frequency scroll signal never enters view state | `TranscriptScrollSnapshot.swift:24`–`52`: the same position is rewritten at most once per second with 0.5 pt tolerance. `onScrollPositionChange` still runs per bounds notification, but writes are guarded | shipped |
| 9 | Cache expensive products | Image thumbnail cache, 16-entry/2 MB tool-output LRU, `PromptRailPresentationCache`, `TranscriptPresentationCache`, Markdown `NSCache` | shipped |
| 10 | No geometry animation on content | `ChatView.swift:684`–`687` animates `isFollowingTranscriptTail` with `easeOut(0.16)`; overlay uses a scale+opacity transition | missing |

Layer map (what the checklist covers and where the remaining cost sits):

```mermaid
flowchart TB
  H["Host events<br/>50 ms coalescing"] --> S["SessionStore publish<br/>80 ms window  (item 5)"]
  S --> V["ChatView body<br/>gap B/C: recomputed per tick, whole window"]
  V --> R["Rows: 48 sources + 1.5-screen buffer  (item 6)"]
  R --> B["Blocks: newest 6 mounted, height placeholders  (item 6)"]
  B --> M["Per-block memo + tail-only parse  (items 1, 2, 4)"]
  M --> P["CoreText re-measurement each layout pass  (gap C)"]
```

### Trade-offs this repo deliberately accepted

From `bench/markdown-streaming/README.md` and `chat-performance.md`, measured
with `Theme.gitHub` on `PiWorkTests/Fixtures/markdown/performance-complex.md`:

| Variant | 4.6 KB | 9.2 KB | Document-height drift |
|---|---:|---:|---:|
| A whole document | 71.6 ms/tick | 83.2 ms/tick | 0 pt |
| B memo + `VStack` | 32.7 | 41.1 | 0 pt |
| C memo + `LazyVStack` | 3.9 | 2.6 | **28 pt (4.6 KB) / 595 pt (9.2 KB)** |
| D memo + window (shipped default) | 10.0 | 12.4 | 0 pt (≈1.5 pt/block vs fully mounted) |

Parsing is 0.12 ms/document; eager SwiftUI layout is the cost, because an eager
`VStack` re-measures every child on each tick. `LazyVStack` is 5-20x faster but
reports a different document height depending on scroll position, which corrupts
the anchor math, so it is measurement-only (`PIWORK_MARKDOWN_BLOCK_MEMO=2`).

`AssistantMarkdownSegmentView` equality is deliberately limited to the parsed
content and excludes the segment id (`AssistantMarkdownView.swift:308`–`311`),
so appending a block cannot invalidate every earlier block. Streamdown and
LibreChat memo on the raw source slice instead, which also survives reordering;
the id-free comparison here would not, but the segmenter never reorders.

## Four costs the existing benchmarks do not cover

### A. Interactive scroll input has no gate

`ls scripts | grep bench` covers Markdown ticks, token append scaling,
transcript acceptance and live-stream diagnosis. None of them drives wheel or
trackpad input. Measured on the same long transcript (Release 0.1.56):

| Input | Result |
|---|---|
| Idle, 10 s | +0.59 s CPU (≈6 %) |
| **One** synthetic wheel tick | +1.4 s CPU immediately, ≈10 s elevated afterwards |
| 80–120 ticks | 58 % → **73 %** peak, then a further ≈80 s and ≈12 s CPU before baseline |

The retry loop behind those numbers is checklist item 7 and is fixed in 0.1.57;
the idle signatures of the loop are gone (see the gate table). The wheel path
itself could not be re-measured after the fix because synthetic input lost
Accessibility permission on the test machine. The point of this gap is that
nothing fails CI when it regresses.

### B. Every wheel event walks the whole view tree

`ChatView.swift:2518` `isOverOtherScrollView` recurses through every subview of
the window to answer "is this scroll over another scroll view". Measured 127
samples in a 6 s profile during a scroll burst — the most expensive application
frame in that window. `hitTest` plus an ancestor walk is O(depth).

### C. One whole-window layout per frame

`chat-performance.md` already states it: eager layout is the cost. The deepest
leaf in the profiles is:

```
NSDisplayCycleFlush → layoutIfNeeded → _layoutSubtreeWithOldSize
  → NSHostingView.layout() → ViewLayoutEngine.sizeThatFits
    → NSAttributedString.boundingRectWithSize → CTLineCreateWithAttributedString
```

Roughly 230 samples in 6 s in each of the two profiles taken while scrolling
on the 0.1.56 process.
Zed's equivalent work (PR #59776) went from ~77 ms/frame to <0.3 ms by caching
**measurements, not layouts**, and building only viewport blocks. Their ceiling
is lower because they own layout; SwiftUI does not expose a retained layout
tree, so the shipped shape has a floor near the measured 12.4 ms/tick.

### D. Settings window observation surface

`ModelProviderSettingsView.swift:5`–`20`: `AppSettingsView` observes nine stores
plus the global navigation singleton. The Agent page re-sorts models in a
computed property (`:460`) and performs L10n lookups on every body pass
(`ChatView` alone contains 111 `L10n.` call sites). Measured +3–9 % CPU while
the settings window was open, independent of the transcript loop.

## Probes

All commands assume the Release app is frontmost unless stated. Prefer the
existing harnesses for anything they already cover; these are the ad-hoc probes
used for the numbers above.

### 1. Idle and per-input CPU (10 s deltas)

```bash
PID=$(pgrep -f "/Applications/PiWork.app/Contents/MacOS/PiWork" | head -1)
for i in 1 2 3; do
  a=$(ps -o cputime= -p "$PID"); sleep 10; b=$(ps -o cputime= -p "$PID")
  printf 'delta %s -> %s\n' "$a" "$b"
done
```

`ps -o cputime` is cumulative process CPU; the delta over a fixed wall window is
the only number worth comparing. `ps %cpu` is a decaying average and should not
be quoted as an instantaneous value.

### 2. Synthetic wheel tick and storm

Needs Accessibility/Input Monitoring for the shell that posts the events.
Coordinate (700, 400) must land inside the transcript of the frontmost PiWork
window; confirm the geometry first:

```bash
osascript -e 'tell application "System Events" to tell process "PiWork" to get {name, position, size} of every window'
```

```javascript
// /tmp/pw-scroll.js  — osascript /tmp/pw-scroll.js <count> <deltaLines>
function run(argv) {
  const n = Number(argv[0] || 1), dy = Number(argv[1] || 12);
  ObjC.import('CoreGraphics');
  const p = {x: 700, y: 400};
  $.CGWarpMouseCursorPosition(p);
  $.CGEventPost($.kCGHIDEventTap,
    $.CGEventCreateMouseEvent(null, $.kCGEventMouseMoved, p, $.kCGMouseButtonLeft));
  for (let i = 0; i < n; i++) {
    $.CGEventPost($.kCGHIDEventTap,
      $.CGEventCreateScrollWheelEvent(null, $.kCGScrollEventUnitLine, 1, dy));
  }
  return 'posted ' + n;
}
```

```bash
a=$(ps -o cputime= -p "$PID"); osascript /tmp/pw-scroll.js 1 12; sleep 10
b=$(ps -o cputime= -p "$PID"); echo "one tick: $a -> $b"
```

Known false readings found during this investigation:

- If PiWork is not frontmost, events go elsewhere and the delta is meaningless.
- `osascript` UI-scripting calls that target the process can activate it,
  changing occlusion state between measurements.
- A single synthetic "12 line" tick starts AppKit smooth scrolling, so one event
  legitimately produces many layout frames. Compare like with like.

### 3. Where the main-thread time goes

```bash
sample "$PID" 6 -mayDie 2>/dev/null > /tmp/pw-sample.txt
python3 - <<'EOF'
import re, collections
lines = open('/tmp/pw-sample.txt').read().split('\n')
start = next(i for i, l in enumerate(lines) if 'Thread_' in l)
end = start + 1
while end < len(lines) and not re.match(r'\s*\d+ Thread_', lines[end]):
    end += 1
block = lines[start:end]
idle = 0; app = collections.Counter()
for l in block[1:]:
    m = re.match(r'(\s*)((?:[+!:\| ])+)?(\d+) (.+)', l)
    if not m:
        continue
    depth = len(m.group(1)) + len(m.group(2) or '')
    n = int(m.group(3)); rest = re.sub(r'\s+', ' ', m.group(4))
    if depth <= 40 and 'mach_msg' in rest:
        idle += n
    if '(in PiWork)' in rest:
        app[rest.split('  (in')[0].split(' + ')[0]] += n
print('main-thread samples:', block[0].strip()[:30], 'idle:', idle)
for name, count in app.most_common(15):
    print(f'{count:6d} {name[:100]}')
EOF
```

Interpretation: `idle` is the count of samples parked in `mach_msg`; the rest is
work. For the 0.1.56 process this was 492/4778 (≈10 % idle), and the per-input
profile showed `isOverOtherScrollView`, `scrollToTranscriptTail` retry closure,
`ChatView.body` and `TranscriptPresentationCache.project` on top.

### 4. View-body evaluation cadence

`sample` gives cumulative time, not invocation counts. To get the interval
between two evaluations:

```bash
# 1. find the function's runtime address and its offset in a fresh sample
sample "$PID" 2 -mayDie 2>/dev/null | grep -n "ChatView.body.getter" | head -1
#    -> "N ChatView.body.getter (in PiWork) + OFFSET [0xADDR]"
# 2. entry = ADDR - OFFSET (hex); set a breakpoint there and time two hits
lldb -p "$PID" --batch \
  -o "br s -a 0xENTRY" \
  -o 'process continue' -o 'script import time; print("T1", time.time())' \
  -o 'process continue' -o 'script import time; print("T2", time.time())' \
  -o 'detach' -o 'quit'
```

Measured on the healthy process: 22 ms and 351 ms between idle evaluations
(≈2–45/s). The 0.1.56 process under the scroll loop sat near 20/s sustained.
Caveats: addresses are per-launch (ASLR); `br s -r <name>` often fails on the
stripped Release binary, which is why step 1 exists; if a `process continue`
never hits, lldb blocks until killed and the app stays stopped — check
`ps -o stat -p $PID` afterwards.

### 5. Per-bucket CPU (confirms the average is not hiding spikes)

```bash
xcrun xctrace record --template 'Time Profiler' --attach "$PID" \
  --time-limit 8s --output /tmp/pw.trace --no-prompt
xcrun xctrace export --input /tmp/pw.trace \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="ProcessCPUUsage"]'
```

The 0.1.56 process read 100 % of one core in nearly every 10 ms bucket for
8.8 s. `--template 'SwiftUI'` hangs on this app: it needs code injection, and
the Release build has no `get-task-allow`; Time Profiler sampling works.

### 6. Prefer these over ad-hoc probes

```bash
scripts/benchmark-markdown-streaming.sh            # A/B/C/D per-tick cost
PERF_STREAMING_APPEND=1 scripts/benchmark-streaming-append.sh
scripts/benchmark-transcript-acceptance.sh <pre-change-source-snapshot>
scripts/benchmark-transcript-diagnosis.sh unmounted-mixed-1000 mounted-mixed-1000
```

See [`performance/diagnostic-harness.md`](performance/diagnostic-harness.md) for
the diagnosis matrix and `scripts/transcript-acceptance-gates.json` for the
enforced ratios.

## Proposed interactive-scroll gates (not enforced yet)

Values are derived from the measurements above, not from published benchmarks.
They are candidates for a scenario in the diagnostic harness or a new gate file;
none of them exist in CI today.

| Gate | Probe | Baseline (0.1.56) | 0.1.57 | Target |
|---|---|---|---|---|
| Idle CPU | probe 1, 10 s delta | 1.7–2.9 s | **0.19–0.53 s** | ≤ 0.2 s |
| Single wheel tick | probe 2 | +1.4 s | not re-measured (input permission lost) | ≤ 0.15 s |
| Wheel storm (120 ticks) | probe 2 | peak 73 %, ≈80 s tail | not re-measured | peak ≤ 40 %, settled ≤ 5 s |
| Tail-follow calls while idle | `sample` on `scrollToTranscriptTail` | recurring | **0 in 6 s** | 0 in 10 s |
| Body evaluations while idle | probe 4 / `sample` | ≈20/s | **9 samples / 6 s** | ≤ 2/s |
| Per-event hit test | probe 3 (`isOverOtherScrollView`) | 127 samples/6 s | **0 at idle** | ≈0 |
| Settings window delta | probe 1 with window open | +3–9 % | pending re-measure | ≤ 1 % |
| Markdown tick | `benchmark-markdown-streaming.sh` | D = 12.4 ms (9.2 KB) | unchanged | no regression |

## Non-goals

- Changing the rendering architecture (single `NSTextView`/TextKit document, or
  an AppKit row host that owns geometry). Both would lower the eager-layout
  floor below 12.4 ms/tick but exceed "fix the scroll pipeline" and need their
  own benchmark before any code moves.
- Replacing the custom scroll observer with `defaultScrollAnchor(.bottom)` /
  `scrollPosition(_:anchor:)`. Worth evaluating, but macOS 14/15-only APIs and
  the existing anchor/history math interact, so it is a separate change with
  its own acceptance run.

## External references

- microsoft/SwiftStreamingMarkdown — https://github.com/microsoft/SwiftStreamingMarkdown
  (`RenderableDocument.swift`, `Markup+ID.swift`, `UI/DocumentView.swift`, `UI/BlockView.swift`)
- Zed PR #59776 (fixes issue #57349, "high CPU usage while a long agent message is on screen") —
  https://github.com/zed-industries/zed/pull/59776
- LibreChat PR #13576 (memoized top-level blocks; −88 % code-block renders) —
  https://github.com/danny-avila/LibreChat/pull/13576
- Streamdown memoization — https://streamdown.ai/docs/memoization
- llm-ui throttle functions — https://llm-ui.com/docs/advanced/throttle-functions
- Open WebUI rAF throttle commit — https://github.com/open-webui/open-webui/commit/81383a7df1d6b29e5fd6e7f4b674ddbd271f523a
- use-stick-to-bottom — https://www.npmjs.com/package/use-stick-to-bottom
- Virtuoso Message List — https://virtuoso.dev/message-list/
- Apple `defaultScrollAnchor` — https://developer.apple.com/documentation/swiftui/view/defaultscrollanchor(_:for:)
