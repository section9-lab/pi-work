import Foundation

/// Reveals a streamed string at display-frame cadence.
///
/// The network/Host may publish a batch of tokens every 80 ms. That batch is
/// the target; this clock advances the visible prefix toward it without
/// reparsing or replacing the already-completed Markdown blocks. This is the
/// SwiftUI counterpart of a requestAnimationFrame typewriter:
/// `drainTime` catches up a large backlog, `maxCharInterval` keeps a short
/// backlog from stalling, and `maxCharsPerFrame` bounds one frame's work.
@MainActor
final class StreamRevealClock {
    private(set) var displayedText: String
    private(set) var targetText: String
    var drainTime: TimeInterval
    var maxCharInterval: TimeInterval
    var maxCharsPerFrame: Int
    /// Text is revealed every frame, but the parsed/committed prefix is
    /// published at most this often. Markdown layout needs this budget on
    /// slower Intel machines; the reveal still feels continuous.
    var minCommitInterval: TimeInterval
    /// Asked once per tick. While it returns true the clock keeps the visible
    /// prefix where it is and time does not accumulate, so a scroll gesture
    /// never makes the reveal burst afterwards. A commit is 10–12.4 ms of
    /// Markdown layout; landing that inside a scroll tracking loop is what
    /// makes scrolling stutter.
    var isHeldBack: (() -> Bool)?
    var onAdvance: ((String) -> Void)?
    var onFinished: (() -> Void)?

    private var timer: Timer?
    private var lastTick = Date()
    private var lastCommit = Date.distantPast
    private var needsReset = false

    init(
        initialText: String = "",
        drainTime: TimeInterval = 0.25,
        maxCharInterval: TimeInterval = 0.005,
        maxCharsPerFrame: Int = 200,
        minCommitInterval: TimeInterval = 0
    ) {
        displayedText = initialText
        targetText = initialText
        self.drainTime = drainTime
        self.maxCharInterval = maxCharInterval
        self.maxCharsPerFrame = max(1, maxCharsPerFrame)
        self.minCommitInterval = max(0, minCommitInterval)
    }

    var isRunning: Bool { timer != nil }

    /// Change the destination without resetting a prefix that still matches.
    /// A shrink or a branch switch starts from empty so the reveal cannot
    /// display text from the previous revision.
    func setTarget(_ text: String) {
        targetText = text
        if !text.hasPrefix(displayedText) || displayedText.count > text.count {
            // Do not clear the old value synchronously: a cancelled update
            // before the first frame should leave the previous completed
            // content in place. The first frame starts from empty.
            needsReset = true
        } else {
            needsReset = false
        }
        if needsReset {
            start()
            return
        }
        guard displayedText.count < text.count else {
            stop()
            if displayedText == text { onFinished?() }
            return
        }
        start()
    }

    /// Set a value without starting the clock (used for completed rows and
    /// initial construction).
    func reset(to text: String) {
        stop()
        displayedText = text
        targetText = text
        needsReset = false
        onAdvance?(text)
    }

    /// Jump to the target and stop. Completion uses this so the final text is
    /// never left partially revealed behind a closed stream.
    func flush() {
        stop()
        needsReset = false
        guard displayedText != targetText else { return }
        displayedText = targetText
        onAdvance?(displayedText)
        onFinished?()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func start() {
        guard timer == nil else { return }
        lastTick = Date()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let now = Date()
        let elapsed = max(0, now.timeIntervalSince(lastTick))
        lastTick = now
        if isHeldBack?() == true { return }
        if needsReset {
            needsReset = false
            displayedText = ""
            lastCommit = now
            onAdvance?("")
        }
        let remaining = targetText.count - displayedText.count
        guard remaining > 0 else {
            stop()
            onFinished?()
            return
        }
        let perCharacter = min(maxCharInterval, drainTime / Double(remaining))
        let chars = min(
            remaining,
            maxCharsPerFrame,
            max(1, Int(elapsed / max(perCharacter, 0.000_001)))
        )
        displayedText = String(targetText.prefix(displayedText.count + chars))
        let isComplete = displayedText.count == targetText.count
        if isComplete || now.timeIntervalSince(lastCommit) >= minCommitInterval {
            lastCommit = now
            onAdvance?(displayedText)
        }
        if isComplete {
            stop()
            onFinished?()
        }
    }
}

/// Reveals thinking text as an attributed prefix. The full attributed value is
/// parsed once per Host publication; per-frame work only slices its prefix, so
/// the text does not jump in 80 ms batches and the attribute parser is not run
/// on every display frame.
@MainActor
final class ThinkingRevealPresentation: ObservableObject {
    @Published private(set) var displayed = AttributedString()

    private var targetText = ""
    private var targetAttributed = AttributedString()
    private let clock: StreamRevealClock

    init(drainTime: TimeInterval = 0.25) {
        clock = StreamRevealClock(drainTime: drainTime, minCommitInterval: 1.0 / 60.0)
        clock.onAdvance = { [weak self] text in
            guard let self else { return }
            displayed = Self.prefix(targetAttributed, characters: text.count)
        }
    }

    func update(text: String, isStreaming: Bool) {
        if text != targetText {
            targetText = text
            targetAttributed = Self.attributed(text)
        }
        guard isStreaming else {
            clock.stop()
            displayed = targetAttributed
            return
        }
        clock.setTarget(text)
    }

    func cancel() {
        clock.stop()
    }

    private static func attributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: text, options: options))
            ?? AttributedString(text)
    }

    private static func prefix(_ value: AttributedString, characters: Int) -> AttributedString {
        let count = min(max(0, characters), value.characters.count)
        let end = value.characters.index(value.startIndex, offsetBy: count)
        return AttributedString(value[..<end])
    }
}
