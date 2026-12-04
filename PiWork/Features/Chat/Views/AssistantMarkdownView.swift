import AppKit
import Combine
import MarkdownUI
import OSLog
import SwiftUI

/// Injectable visibility checks so UI tests can exercise the streaming render
/// gate without depending on the test host's activation or occlusion state.
@MainActor
enum MarkdownRenderActivity {
    static var isApplicationVisible: () -> Bool = {
        NSApplication.shared.occlusionState.contains(.visible)
    }
    static var isWindowVisible: (NSWindow?) -> Bool = { window in
        guard let window else { return true }
        return window.occlusionState.contains(.visible)
    }
}

/// Injectable so UI tests can exercise the VoiceOver mount policy.
@MainActor
enum AssistantMarkdownAccessibility {
    static var isVoiceOverEnabled: () -> Bool = {
        NSWorkspace.shared.isVoiceOverEnabled
    }
}

/// Selects how streaming Markdown is turned into views.
///
/// - `wholeDocument`: one `Markdown` view for the entire reply. Every streaming
///   tick rebuilds and re-lays out the whole document. Retained as the
///   `PIWORK_MARKDOWN_BLOCK_MEMO=0` fallback.
/// - `blockMemo`: one memoized view per frozen top-level block, active tail
///   last. Completed blocks skip body evaluation.
/// - `virtualizedBlockMemo`: the same segments in a `LazyVStack`. Fast, but a
///   lazy stack reports a different document height depending on scroll
///   position (measured up to 595 pt on a 9 KB reply), which corrupts the transcript
///   anchor frames. Kept for benchmarking only.
/// - `blockWindow`: eager stack that only mounts the newest blocks; older
///   blocks become fixed-height placeholders measured while they were mounted.
///   Exact geometry, block-level cost.
///
/// Defaults to `blockWindow`, chosen once at launch. `PIWORK_MARKDOWN_BLOCK_MEMO`
/// (`0`, `1`, `2`, `3`) lets the acceptance benchmark A/B them in one binary.
@MainActor
enum AssistantMarkdownRendering {
    enum Strategy {
        case wholeDocument
        case blockMemo
        case virtualizedBlockMemo
        case blockWindow

        var logName: String {
            switch self {
            case .wholeDocument: return "whole_document"
            case .blockMemo: return "block_memo"
            case .virtualizedBlockMemo: return "block_memo_lazy"
            case .blockWindow: return "block_window"
            }
        }
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.vibevibe.pi-work",
        category: "Markdown"
    )

    /// Mutable so tests can exercise each path. Set once from the environment
    /// at first use in the app; `PIWORK_MARKDOWN_BLOCK_MEMO=0` restores the
    /// previous whole-document rendering.
    static var strategy: Strategy = {
        let resolved: Strategy
        switch ProcessInfo.processInfo.environment["PIWORK_MARKDOWN_BLOCK_MEMO"] {
        case "0": resolved = .wholeDocument
        case "1": resolved = .blockMemo
        case "2": resolved = .virtualizedBlockMemo
        default: resolved = .blockWindow
        }
        logger.notice("assistant markdown strategy=\(resolved.logName, privacy: .public)")
        return resolved
    }()

    static var usesSegments: Bool { strategy != .wholeDocument }

    static var blockMode: AssistantMarkdownBlocksView.Mode {
        switch strategy {
        case .wholeDocument, .blockMemo: return .eager
        case .virtualizedBlockMemo: return .lazyStack
        case .blockWindow: return .windowed
        }
    }
}

/// Parsing is owned by a persistent object, not the parent's body. Streaming
/// revisions are coalesced without caching every growing prefix of a response.
struct AssistantMarkdownView: View {
    let text: String
    let isStreaming: Bool
    let blockID: String?
    let messageID: String?
    @Environment(\.transcriptMessagePresentation) private var source
    @Environment(\.transcriptViewport) private var transcriptViewport
    @StateObject private var presentation: AssistantMarkdownPresentation

    init(
        text: String,
        isStreaming: Bool,
        blockID: String? = nil,
        messageID: String? = nil
    ) {
        self.text = text
        self.isStreaming = isStreaming
        self.blockID = blockID
        self.messageID = messageID
        _presentation = StateObject(wrappedValue: AssistantMarkdownPresentation(text: text))
    }

    var body: some View {
        Group {
            // The segment path is the streaming renderer. `content` is always
            // seeded, so an empty segment list falls back instead of silently
            // showing an empty reply.
            if AssistantMarkdownRendering.usesSegments, !presentation.segments.isEmpty {
                AssistantMarkdownBlocksView(
                    segments: presentation.segments,
                    mode: AssistantMarkdownRendering.blockMode,
                    resetToken: presentation.resetToken,
                    isStreaming: isStreaming
                )
            } else {
                Markdown(presentation.content)
            }
        }
        .background {
            // A streaming row that scrolled out of the parse gate has no
            // event to resume on: tokens may stop while it is offscreen, and
            // scroll itself does not invalidate its SwiftUI body. Watching the
            // enclosing scroll view lets it flush pending text when it returns
            // to the viewport without writing state on every scroll tick.
            if isStreaming, usesSource {
                AssistantMarkdownVisibilityObserver {
                    presentation.resumeIfVisible()
                }
                .allowsHitTesting(false)
            }
        }
        .onAppear(perform: synchronize)
            .onChange(of: text) { if !usesSource { presentation.update(text: $0, isStreaming: isStreaming) } }
            .onChange(of: isStreaming) { if !usesSource { presentation.update(text: text, isStreaming: $0) } }
            .onChange(of: blockID) { _ in synchronize() }
            .onChange(of: messageID) { _ in synchronize() }
            .onChange(of: source.map { ObjectIdentifier($0) }) { _ in synchronize() }
            .onDisappear { presentation.disconnect(); presentation.cancel() }
    }

    private var usesSource: Bool { source != nil && blockID != nil }
    private func synchronize() {
        presentation.renderAllowed = renderGate()
        if let source, let blockID {
            presentation.connect(to: source, blockID: blockID)
        } else {
            presentation.disconnect()
            presentation.update(text: text, isStreaming: isStreaming)
        }
    }

    /// Markdown is only parsed for streaming rows that are at or near the
    /// viewport, and never while the application is hidden or fully occluded.
    /// The model keeps accumulating text; the next visible tick or completion
    /// renders it. Non-streaming content always renders so final state is exact.
    private func renderGate() -> () -> Bool {
        let viewport = transcriptViewport
        let messageID = messageID
        return {
            guard MarkdownRenderActivity.isApplicationVisible() else { return false }
            guard let viewport else { return true }
            guard MarkdownRenderActivity.isWindowVisible(viewport.scrollView?.window) else {
                return false
            }
            guard let messageID else { return true }
            return viewport.isRowVisible(messageID)
        }
    }
}

/// Block-level memoization for streaming Markdown.
///
/// Each frozen segment renders through its own `Markdown` view wrapped in
/// `.equatable()`, so SwiftUI skips body evaluation for every block whose
/// parsed content did not change (the SwiftUI counterpart of wrapping a block
/// in `React.memo`). Only the active tail rebuilds.
struct AssistantMarkdownBlocksView: View {
    enum Mode: String {
        /// `wholeDocument`/`blockMemo`: every block stays mounted.
        case eager
        /// `virtualizedBlockMemo`: lazy measurement.
        case lazyStack
        /// `blockWindow`: newest blocks mounted, older ones height-exact placeholders.
        case windowed
    }

    let segments: [StreamingMarkdownSegment]
    let mode: Mode
    /// Changes whenever segment ids are reused (shrink, completion collapse,
    /// retry). Cached placeholder heights must not survive that.
    let resetToken: Int
    /// The active tail must stay mounted while text is still growing: its height
    /// changes on every revision, and a stale placeholder would move the
    /// transcript anchor even when the tail is below the viewport.
    var isStreaming = false

    /// Blocks kept mounted at the end of a reply. The tail is always included.
    static let mountedBlockWindow = 6

    @State private var measuredHeights: [Int: CGFloat] = [:]
    @State private var measuredWidth: CGFloat = 0
    /// Visible block range in document coordinates, maintained by an AppKit
    /// observer. Only writes when the set of intersecting blocks changes, so
    /// scrolling does not invalidate this view on every bounds notification.
    @State private var visibleBlockRange: Range<Int>?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.transcriptFollowsTail) private var followsTail

    var body: some View {
        if mode == .lazyStack {
            LazyVStack(alignment: .leading, spacing: 0) { rows(policy: .all) }
        } else {
            VStack(alignment: .leading, spacing: 0) { rows(policy: mountPolicy) }
                .background(widthProbe)
                .background {
                    if cullingEnabled {
                        AssistantMarkdownViewportObserver(layout: blockLayout) { range in
                            guard visibleBlockRange != range else { return }
                            visibleBlockRange = range
                        }
                    }
                }
                .onPreferenceChange(AssistantMarkdownWidthKey.self) { width in
                    guard width > 0, abs(width - measuredWidth) > 0.5 else { return }
                    // Heights are width-dependent: drop them and mount one full
                    // pass so every block is remeasured before windowing resumes.
                    measuredWidth = width
                    measuredHeights.removeAll(keepingCapacity: true)
                    visibleBlockRange = nil
                }
                .onPreferenceChange(AssistantMarkdownHeightKey.self) { values in
                    for (id, height) in values where height > 0 {
                        measuredHeights[id] = height
                    }
                }
                .onChange(of: resetToken) { _ in
                    measuredHeights.removeAll(keepingCapacity: true)
                    visibleBlockRange = nil
                }
                .onChange(of: dynamicTypeSize) { _ in
                    measuredHeights.removeAll(keepingCapacity: true)
                    visibleBlockRange = nil
                }
        }
    }

    /// Exact document geometry for placeholder wrapping. Every origin includes
    /// the `max(previous.bottom, next.top)` gap that the row will apply.
    private var blockLayout: AssistantMarkdownBlockLayout {
        var origins: [CGFloat] = []
        var heights: [CGFloat] = []
        var y: CGFloat = 0
        for (index, segment) in segments.enumerated() {
            y += gap(before: index)
            guard let height = measuredHeights[segment.id] else {
                return AssistantMarkdownBlockLayout(
                    origins: origins, heights: heights, isComplete: false
                )
            }
            origins.append(y)
            heights.append(height)
            y += height
        }
        return AssistantMarkdownBlockLayout(
            origins: origins, heights: heights, isComplete: !segments.isEmpty
        )
    }

    /// A visible range is only trustworthy when every block has a measured
    /// height; before that (first pass, width/type change) mount everything so
    /// it can be measured. VoiceOver always gets the whole reply.
    private var cullingEnabled: Bool {
        mode == .windowed
            && segments.count > Self.mountedBlockWindow
            && !AssistantMarkdownAccessibility.isVoiceOverEnabled()
            && blockLayout.isComplete
    }

    /// Scroll-driven culling with a measured-height fallback. This is the
    /// viewport-bounded policy from Zed's long-message renderer: only blocks
    /// intersecting the viewport (+ one screen of buffer) stay mounted; the rest
    /// keep their exact measured height. Before the first scroll report, fall
    /// back to the previous newest-six / all-mounted policy so no content can
    /// disappear during layout.
    private var mountPolicy: AssistantMarkdownBlockMountPolicy {
        guard mode == .windowed, !segments.isEmpty,
              !AssistantMarkdownAccessibility.isVoiceOverEnabled(),
              blockLayout.isComplete
        else { return .all }
        // At the tail the shipped newest-six policy is benchmarked and keeps the
        // per-tick layout cost bounded. The observer still tracks the visible
        // range, so the first scroll away from the tail already has a culling
        // window and does not fall back to mounting every block in one frame.
        if followsTail {
            let window = Self.mountedWindow(
                mode: mode,
                allMeasured: true,
                voiceOver: false,
                followsTail: true
            )
            return window == Int.max ? .all : .newest(window)
        }
        if let visibleBlockRange {
            return .range(visibleBlockRange)
        }
        return .all
    }

    /// Windowing is only safe while the reader is pinned to the tail: SwiftUI is
    /// not invalidated on every scroll tick, so a fixed window would otherwise
    /// leave previously scrolled-to blocks blank. Off the tail everything stays
    /// mounted, which costs the eager-layout price but never hides content.
    static func mountedWindow(
        mode: Mode,
        allMeasured: Bool,
        voiceOver: Bool,
        followsTail: Bool = true
    ) -> Int {
        guard mode == .windowed, allMeasured, !voiceOver, followsTail else { return Int.max }
        return mountedBlockWindow
    }

    /// `BlockSequence` would have used `max(previous.bottom, next.top)` between
    /// adjacent blocks; each segment carries those margins.
    private func gap(before index: Int) -> CGFloat {
        guard index > 0, index < segments.count else { return 0 }
        return max(segments[index - 1].trailingMargin, segments[index].leadingMargin)
    }

    @ViewBuilder
    private func rows(policy: AssistantMarkdownBlockMountPolicy) -> some View {
        ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
            let height = measuredHeights[segment.id]
            if let height, !policy.mounts(
                index: index,
                count: segments.count,
                includeLast: isStreaming
            ) {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .accessibilityHidden(true)
                    .padding(.top, gap(before: index))
            } else {
                AssistantMarkdownSegmentView(content: segment.content)
                    .equatable()
                    .background(heightProbe(for: segment.id))
                    .padding(.top, gap(before: index))
            }
        }
    }

    private var widthProbe: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: AssistantMarkdownWidthKey.self, value: proxy.size.width)
        }
    }

    private func heightProbe(for id: Int) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(key: AssistantMarkdownHeightKey.self, value: [id: proxy.size.height])
        }
    }
}

private struct AssistantMarkdownWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct AssistantMarkdownHeightKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Equality is deliberately limited to the parsed content: the segment id
/// must not take part, or appending a block would invalidate every view.
private struct AssistantMarkdownSegmentView: View, Equatable {
    let content: MarkdownContent

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.content == rhs.content }

    var body: some View { Markdown(content) }
}

/// Mount policy for one measured block. `includeLast` keeps the still-growing
/// tail mounted even when it is outside the viewport, because its height is the
/// one placeholder that cannot be trusted across a streaming revision.
private enum AssistantMarkdownBlockMountPolicy {
    case all
    case newest(Int)
    case range(Range<Int>)

    func mounts(index: Int, count: Int, includeLast: Bool) -> Bool {
        if includeLast, index == count - 1 { return true }
        switch self {
        case .all:
            return true
        case .newest(let window):
            return index >= count - window
        case .range(let range):
            return range.contains(index)
        }
    }
}

/// Exact layout of the frozen segments relative to the blocks container.
/// Internal so the viewport-observer integration test can build the same
/// layout the view feeds it.
struct AssistantMarkdownBlockLayout: Equatable {
    var origins: [CGFloat] = []
    var heights: [CGFloat] = []
    var isComplete = false
}

/// Pure viewport math, extracted so the mount window can be tested without a
/// live `NSScrollView`.
///
/// Returns `nil` when the inputs cannot describe a viewport yet. An empty range
/// means the container is outside the scroll viewport, so only the streaming
/// tail (if any) needs to stay mounted.
enum AssistantMarkdownViewportCulling {
    static func visibleBlockRange(
        visibleRect: CGRect,
        containerOrigin: CGPoint,
        origins: [CGFloat],
        heights: [CGFloat],
        buffer: CGFloat
    ) -> Range<Int>? {
        guard origins.count == heights.count, !origins.isEmpty else { return nil }
        guard visibleRect.width > 0, visibleRect.height > 0 else { return nil }
        var expanded = visibleRect
        expanded.origin.y -= buffer
        expanded.size.height += buffer * 2
        var first: Int?
        var last: Int?
        for index in origins.indices {
            let frame = CGRect(
                x: containerOrigin.x,
                y: containerOrigin.y + origins[index],
                width: 1,
                height: heights[index]
            )
            guard frame.intersects(expanded) else { continue }
            if first == nil { first = index }
            last = index
        }
        guard let first, let last else { return 0..<0 }
        return first..<(last + 1)
    }
}

/// Watches the enclosing scroll view without publishing SwiftUI state on every
/// scroll tick. The callback fires only when the intersecting block set changes
/// (or when layout changes while the visible range stays the same).
private struct AssistantMarkdownViewportObserver: NSViewRepresentable {
    let layout: AssistantMarkdownBlockLayout
    let onVisibleRangeChange: (Range<Int>) -> Void

    func makeNSView(context: Context) -> AssistantMarkdownViewportObserverView {
        let view = AssistantMarkdownViewportObserverView()
        view.layout = layout
        view.onVisibleRangeChange = onVisibleRangeChange
        return view
    }

    func updateNSView(_ view: AssistantMarkdownViewportObserverView, context: Context) {
        view.layout = layout
        view.onVisibleRangeChange = onVisibleRangeChange
        view.refresh()
    }
}

@MainActor
final class AssistantMarkdownViewportObserverView: NSView {
    var layout = AssistantMarkdownBlockLayout()
    var onVisibleRangeChange: (Range<Int>) -> Void = { _ in }

    private weak var observedScrollView: NSScrollView?
    private var boundsObserver: NSObjectProtocol?
    private var recomputeScheduled = false
    private var lastRange: Range<Int>?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleAttach()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        scheduleAttach()
    }

    deinit {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
    }

    func refresh() {
        scheduleRecompute()
    }

    /// Deterministic teardown for the viewport integration test. Production
    /// views rely on `deinit`, but a test must not leave a NotificationCenter
    /// block registered while later UI tests run.
    func stopObserving() {
        detach()
    }

    private func scheduleAttach() {
        Task { @MainActor [weak self] in self?.attach() }
    }

    private func attach() {
        guard let scrollView = enclosingScrollView else { return }
        if observedScrollView === scrollView {
            scheduleRecompute()
            return
        }
        detach()
        observedScrollView = scrollView
        scrollView.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in self?.scheduleRecompute() }
        scheduleRecompute()
    }

    private func detach() {
        recomputeScheduled = false
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
        boundsObserver = nil
        observedScrollView = nil
        lastRange = nil
    }

    private func scheduleRecompute() {
        guard !recomputeScheduled else { return }
        recomputeScheduled = true
        Task { @MainActor [weak self] in
            self?.recomputeScheduled = false
            self?.recompute()
        }
    }

    private func recompute() {
        guard let scrollView = observedScrollView,
              let document = scrollView.documentView,
              !layout.origins.isEmpty
        else { return }
        let container = convert(bounds, to: document)
        let viewportHeight = scrollView.contentView.bounds.height
        guard container.width > 0, container.height > 0, viewportHeight > 0,
              let range = AssistantMarkdownViewportCulling.visibleBlockRange(
                  visibleRect: scrollView.documentVisibleRect,
                  containerOrigin: container.origin,
                  origins: layout.origins,
                  heights: layout.heights,
                  buffer: viewportHeight
              )
        else { return }
        guard lastRange != range else { return }
        lastRange = range
        #if DEBUG
        AssistantMarkdownViewportProbe.record(
            range: range,
            visibleRect: scrollView.documentVisibleRect,
            container: container,
            origins: layout.origins,
            heights: layout.heights
        )
        #endif
        onVisibleRangeChange(range)
    }
}

/// Signals when a streaming row returns to the scroll viewport. Bounds changes
/// do not invalidate SwiftUI, so without this a deferred parse has no event to
/// resume on while the model is between tokens.
private struct AssistantMarkdownVisibilityObserver: NSViewRepresentable {
    let onBecomeVisible: () -> Void

    func makeNSView(context: Context) -> AssistantMarkdownVisibilityObserverView {
        let view = AssistantMarkdownVisibilityObserverView()
        view.onBecomeVisible = onBecomeVisible
        return view
    }

    func updateNSView(_ view: AssistantMarkdownVisibilityObserverView, context: Context) {
        view.onBecomeVisible = onBecomeVisible
        view.refresh()
    }
}

@MainActor
private final class AssistantMarkdownVisibilityObserverView: NSView {
    var onBecomeVisible: () -> Void = {}

    private weak var observedScrollView: NSScrollView?
    private weak var observedWindow: NSWindow?
    private var boundsObserver: NSObjectProtocol?
    private var occlusionObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var checkScheduled = false
    private var wasVisible = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleAttach()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        scheduleAttach()
    }

    deinit {
        for observer in [boundsObserver, occlusionObserver, activationObserver] {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }

    func refresh() {
        scheduleCheck()
    }

    private func scheduleAttach() {
        Task { @MainActor [weak self] in self?.attach() }
    }

    private func attach() {
        guard let scrollView = enclosingScrollView else { return }
        if observedScrollView !== scrollView {
            detach()
            observedScrollView = scrollView
            scrollView.contentView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in self?.scheduleCheck() }
        }
        guard let window, observedWindow !== window else {
            scheduleCheck()
            return
        }
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        observedWindow = window
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in self?.scheduleCheck() }
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in self?.scheduleCheck() }
        }
        scheduleCheck()
    }

    private func detach() {
        checkScheduled = false
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = nil
        observedScrollView = nil
        wasVisible = false
    }

    private func scheduleCheck() {
        guard !checkScheduled else { return }
        checkScheduled = true
        Task { @MainActor [weak self] in
            self?.checkScheduled = false
            self?.checkVisibility()
        }
    }

    private func checkVisibility() {
        guard let scrollView = observedScrollView,
              let document = scrollView.documentView
        else { return }
        let isVisible = MarkdownRenderActivity.isApplicationVisible()
            && MarkdownRenderActivity.isWindowVisible(scrollView.window)
            && scrollView.documentVisibleRect.intersects(convert(bounds, to: document))
        guard isVisible, !wasVisible else {
            wasVisible = isVisible
            return
        }
        wasVisible = true
        onBecomeVisible()
    }
}

@MainActor
final class AssistantMarkdownPresentation: ObservableObject {
    @Published private(set) var content: MarkdownContent
    /// Frozen top-level blocks plus the active tail. Populated only when
    /// `AssistantMarkdownRendering.usesSegments` is enabled.
    @Published private(set) var segments: [StreamingMarkdownSegment] = []
    /// Bumped when segment ids restart from zero so cached block heights cannot
    /// be applied to different content.
    @Published private(set) var resetToken = 0
    /// Set by the owning row. Evaluated on every streaming update so an
    /// offscreen or occluded reply stops parsing without losing latest text.
    var renderAllowed: (() -> Bool)?
    private(set) var renderedText: String
    private var pendingText: String
    /// Whether the latest pending revision is still streaming. Completion
    /// renders immediately, so a pending revision that differs from
    /// `renderedText` is always a streaming one.
    private var pendingIsStreaming = false
    private let reveal: StreamRevealClock
    private var streamingAccumulator = StreamingMarkdownAccumulator()
    private var segmenter = StreamingMarkdownSegmenter()
    private var sourceSubscription: AnyCancellable?
    private weak var connectedSource: TranscriptMessagePresentation?
    private var connectedBlockID: String?

    init(text: String, delayNanoseconds: UInt64 = 200_000_000) {
        renderedText = text
        pendingText = text
        let drainTime = Double(max(1, delayNanoseconds)) / 1_000_000_000
        reveal = StreamRevealClock(
            initialText: text,
            drainTime: drainTime,
            maxCharsPerFrame: 160,
            minCommitInterval: 1.0 / 30.0
        )
        content = AssistantMarkdownCache.content(for: text)
        if AssistantMarkdownRendering.usesSegments {
            // Completed and historical messages never streamed through
            // `render(cache:)`, so their single segment has to be seeded here.
            segments = [StreamingMarkdownSegment(id: 0, content: content)]
        }
        reveal.onAdvance = { [weak self] visible in
            self?.render(text: visible, cache: false)
        }
        // A scroll gesture in any view of the window means the reader is not
        // looking at the tail; holding the prefix keeps 10–12.4 ms Markdown
        // commits out of the scroll's tracking loop and drains after it ends.
        reveal.isHeldBack = { ScrollActivity.isActive }
        #if DEBUG || TRANSCRIPT_ACCEPTANCE
        AssistantMarkdownDiagnostics.register(self)
        #endif
    }

    /// Feed the parser directly from the row snapshot. A persistent renderer
    /// must not depend on a parent body's onChange delivering the terminal text.
    /// Use the Published value passed to sink, not source.message (willSet).
    func connect(to source: TranscriptMessagePresentation, blockID: String) {
        if connectedSource === source, connectedBlockID == blockID, sourceSubscription != nil { return }
        disconnect()
        connectedSource = source; connectedBlockID = blockID
        sourceSubscription = source.$message.sink { [weak self] message in
            guard let self, let message else { return }
            for block in AssistantTranscriptPresentation.blocks(from: message.parts) {
                if case .text(let id, let text) = block, id == blockID {
                    self.update(text: text, isStreaming: message.isStreaming)
                    return
                }
            }
        }
    }

    func disconnect() {
        sourceSubscription?.cancel(); sourceSubscription = nil
        connectedSource = nil; connectedBlockID = nil
    }

    func update(text: String, isStreaming: Bool) {
        pendingText = text
        pendingIsStreaming = isStreaming
        guard isStreaming else {
            reveal.stop()
            render(text: text, cache: true)
            return
        }
        guard renderAllowed?() ?? true else {
            reveal.stop()
            return
        }
        // The reveal clock owns the cadence. A new Host batch only changes the
        // destination; completed blocks never see a timestamp-driven full
        // reparse.
        if text != reveal.targetText || !reveal.isRunning {
            reveal.setTarget(text)
        }
    }

    /// A row that left the parse gate keeps its text but loses its render
    /// trigger. The visibility observer calls this when the row comes back, so
    /// a pause between tokens cannot leave stale content on screen.
    func resumeIfVisible() {
        guard pendingIsStreaming, pendingText != renderedText else { return }
        guard renderAllowed?() ?? true else { return }
        reveal.setTarget(pendingText)
    }

    func cancel() {
        reveal.stop()
    }

    private func render(text: String, cache: Bool) {
        guard text != renderedText else { return }
        if cache || text.count < renderedText.count { resetToken &+= 1 }
        renderedText = text
        if cache {
            streamingAccumulator.reset()
            segmenter.reset()
            content = AssistantMarkdownCache.content(for: text)
            if AssistantMarkdownRendering.usesSegments {
                // Completion keeps one exact parse so the final state is
                // identical to the whole-document path.
                segments = [StreamingMarkdownSegment(id: 0, content: content)]
            }
        } else if AssistantMarkdownRendering.usesSegments {
            // Parse only the growing tail; completed blocks stay frozen.
            segments = segmenter.segments(for: text)
        } else {
            // Parse only the growing tail; completed blocks are frozen.
            content = streamingAccumulator.content(for: text)
        }
    }
}

@MainActor
enum AssistantMarkdownCache {
    private static let cache: NSCache<NSString, CachedContent> = {
        let cache = NSCache<NSString, CachedContent>()
        cache.countLimit = 128
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func removeAll() {
        cache.removeAllObjects()
    }

    private final class CachedContent {
        let content: MarkdownContent
        init(_ content: MarkdownContent) { self.content = content }
    }

    static func content(for text: String) -> MarkdownContent {
        let key = text as NSString
        if let cached = cache.object(forKey: key) { return cached.content }
        let parsed = MarkdownContent(text)
        // Parsed ASTs are several times larger than the source. Charge the
        // cache for that so a few hundred completed replies cannot retain tens
        // of megabytes invisibly.
        cache.setObject(CachedContent(parsed), forKey: key, cost: max(1, text.utf8.count * 4))
        return parsed
    }
}

#if DEBUG || TRANSCRIPT_ACCEPTANCE
/// Read-only acceptance instrumentation. Weak references neither retain removed
/// rows nor publish/drive the UI. Not compiled into a normal Release build.
@MainActor
enum AssistantMarkdownDiagnostics {
    private final class Entry {
        let ordinal: UInt64
        weak var presentation: AssistantMarkdownPresentation?
        init(_ presentation: AssistantMarkdownPresentation, ordinal: UInt64) {
            self.presentation = presentation; self.ordinal = ordinal
        }
    }
    private static var ordinal: UInt64 = 0
    private static var entries: [Entry] = []
    static var checkpoint: UInt64 { ordinal }

    static func register(_ presentation: AssistantMarkdownPresentation) {
        ordinal &+= 1
        entries.removeAll { $0.presentation == nil }
        entries.append(Entry(presentation, ordinal: ordinal))
    }

    static func hasRendered(_ text: String, after checkpoint: UInt64) -> Bool {
        entries.contains { $0.ordinal > checkpoint && $0.presentation?.renderedText == text }
    }

    static func renderedTexts(after checkpoint: UInt64) -> [String] {
        entries
            .filter { $0.ordinal > checkpoint }
            .compactMap { $0.presentation?.renderedText }
    }
}
#endif

#if DEBUG
/// Read-only seam for the scroll-viewport integration test. The pure range
/// math is tested separately; this proves the NSView actually attaches to an
/// enclosing scroll view and reports the visible block band.
@MainActor
enum AssistantMarkdownViewportProbe {
    struct Sample {
        let range: Range<Int>
        let visibleRect: CGRect
        let container: CGRect
        let origins: [CGFloat]
        let heights: [CGFloat]
    }

    private(set) static var samples: [Sample] = []
    static var observedRanges: [Range<Int>] { samples.map(\.range) }
    /// Off in normal Debug runs; only the viewport integration test turns it on.
    static var isEnabled = false

    static func reset() {
        samples.removeAll(keepingCapacity: true)
        isEnabled = true
    }

    static func record(
        range: Range<Int>,
        visibleRect: CGRect,
        container: CGRect,
        origins: [CGFloat],
        heights: [CGFloat]
    ) {
        guard isEnabled else { return }
        samples.append(Sample(
            range: range,
            visibleRect: visibleRect,
            container: container,
            origins: origins,
            heights: heights
        ))
        if samples.count > 64 { samples.removeFirst(32) }
    }
}
#endif
