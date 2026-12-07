import AppKit
import QuartzCore
import SwiftUI

/// The 16 pt activity ring used in chat status slots.
///
/// `ProgressView().controlSize(.mini)` is an AppKit `NSProgressIndicator`.
/// Pinned to a 16 pt frame it is proposed exactly its intrinsic length, and
/// AppKit answers every re-layout with `Invalid Configuration: … has an
/// maximum length (16.000650) that doesn't satisfy min (16.000650) <= max
/// (16.000650)` — measured on 0.1.62 at roughly one fault per display frame
/// while a reply streamed. A SwiftUI ring fills the same slot without
/// hosting an AppKit subview, so there is no intrinsic-size constraint left
/// to conflict with the frame.
///
/// The ring itself is drawn by `SpinningRingView`, a layer-backed `NSView`
/// whose rotation is a Core Animation animation. A SwiftUI-side animation is
/// 2.7% CPU (energy 12–18) on an otherwise idle window, because every frame
/// re-enters `NSHostingView.layout()` and commits a transaction for a 12 pt
/// ring; the same window with a server-side rotation measures 0.09%.
struct StatusSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SpinningRing(reduceMotion: reduceMotion)
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

/// Hosts the ring without taking part in per-frame SwiftUI work.
private struct SpinningRing: NSViewRepresentable {
    let reduceMotion: Bool

    func makeNSView(context: Context) -> SpinningRingView {
        let view = SpinningRingView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        view.reduceMotion = reduceMotion
        return view
    }

    func updateNSView(_ view: SpinningRingView, context: Context) {
        view.reduceMotion = reduceMotion
    }
}

/// A 12 pt arc rotating once per 0.9 s, the cadence of the AppKit spinner this
/// replaces. The arc is a `CAShapeLayer`; rotation runs in the render server,
/// so an onscreen ring costs the app nothing until it leaves the window.
final class SpinningRingView: NSView {
    private static let side: CGFloat = 12
    private static let lineWidth: CGFloat = 1.4
    private static let turnDuration: CFTimeInterval = 0.9
    private static let animationKey = "spin"

    private let ring = CAShapeLayer()

    var reduceMotion = false {
        didSet { updateAnimation() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
        ring.fillColor = nil
        ring.lineWidth = Self.lineWidth
        ring.strokeStart = 0
        ring.strokeEnd = 0.28
        ring.lineCap = .butt
        layer?.addSublayer(ring)
        updateGeometry()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 16, height: 16)
    }

    override var isFlipped: Bool {
        true
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    /// Lays the arc out inside the 16 pt slot: a 12 pt circle with a 1.4 pt
    /// stroke, the same geometry a 12 pt SwiftUI `Circle().trim().stroke()`
    /// draws after its own half-line-width inset.
    private func updateGeometry() {
        let origin = NSPoint(
            x: (bounds.width - Self.side) / 2,
            y: (bounds.height - Self.side) / 2
        )
        // SwiftUI insets a stroked shape by half the line width inside its
        // frame; Core Animation strokes on the path, so inset it by hand.
        let diameter = Self.side - Self.lineWidth
        ring.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        ring.position = CGPoint(x: origin.x + Self.side / 2, y: origin.y + Self.side / 2)
        ring.path = CGPath(
            ellipseIn: CGRect(x: 0, y: 0, width: diameter, height: diameter),
            transform: nil
        )
        updateStrokeColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStrokeColor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAnimation()
    }

    /// The layer keeps a resolved `CGColor`, so the system colour has to be
    /// re-resolved whenever the ring changes appearance or enters a window.
    private func updateStrokeColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ring.strokeColor = NSColor.labelColor.withAlphaComponent(0.45).cgColor
        }
    }

    private func updateAnimation() {
        let shouldAnimate = !reduceMotion && window != nil && ring.path != nil
        guard shouldAnimate else {
            ring.removeAnimation(forKey: Self.animationKey)
            return
        }
        guard ring.animation(forKey: Self.animationKey) == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = Double.pi * 2
        spin.duration = Self.turnDuration
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        spin.timingFunction = CAMediaTimingFunction(name: .linear)
        ring.add(spin, forKey: Self.animationKey)
    }
}
