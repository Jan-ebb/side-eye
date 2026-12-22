import AppKit
import SwiftUI

/// The half disc inside the Working mark, turned by Core Animation.
///
/// The window server runs the turn, so it costs Side Eye nothing per frame and nothing at all while the
/// window is hidden. A SwiftUI animation that repeats forever does neither: it redraws its whole window
/// on every screen refresh for as long as it exists, hidden or not, which kept a core a fifth busy
/// whenever any chat was working.
struct SpinningHalfDisc: NSViewRepresentable {
    let color: Color
    let turns: Bool
    /// The width of an arc along the edge, for the larger mark in the Board's list, in place of the half disc.
    var arc: CGFloat?

    func makeNSView(context: Context) -> SpinnerView { SpinnerView() }

    func updateNSView(_ view: SpinnerView, context: Context) {
        view.arc = arc
        view.color = NSColor(color)
        view.turns = turns
        view.syncTurn()
    }
}

final class SpinnerView: NSView {
    /// One turn takes this long, clockwise.
    static let period: CFTimeInterval = 2.4
    /// The disc keeps this width whatever whole number of pixels its view is given.
    static let diameter: CGFloat = 6.8
    private static let turnKey = "side-eye.turn"

    private let disc = CAShapeLayer()

    var color = NSColor.labelColor {
        didSet {
            disc.fillColor = arc == nil ? color.cgColor : nil
            disc.strokeColor = arc == nil ? nil : color.cgColor
        }
    }
    var arc: CGFloat? {
        didSet { if arc != oldValue { needsLayout = true } }
    }
    var turns = true

    /// Whether the turn is running, for the checks.
    var isTurning: Bool { disc.animation(forKey: Self.turnKey) != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        disc.fillColor = color.cgColor
        disc.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull(), "fillColor": NSNull(),
                        "strokeColor": NSNull(), "lineWidth": NSNull()]
        layer?.addSublayer(disc)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    override func layout() {
        super.layout()
        disc.bounds = CGRect(origin: .zero, size: bounds.size)
        disc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if let arc {
            disc.lineWidth = arc
            disc.lineCap = .round
            let path = CGMutablePath()
            path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: (min(bounds.width, bounds.height) - arc) / 2,
                        startAngle: .pi / 2, endAngle: -.pi / 6, clockwise: true)
            disc.path = path
        } else {
            disc.path = Self.halfDisc(in: CGRect(x: bounds.midX - Self.diameter / 2, y: bounds.midY - Self.diameter / 2,
                                                 width: Self.diameter, height: Self.diameter))
        }
        syncTurn()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncTurn()
    }

    /// The right half of a disc, as the mark shows it at rest.
    static func halfDisc(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addArc(center: center, radius: rect.width / 2, startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: true)
        path.closeSubpath()
        return path
    }

    /// Starts the turn, or stops it. Safe to call often: a turn that is running is left alone. Every mark
    /// starts from where the clock says it should be, so marks in different places turn together.
    func syncTurn() {
        guard turns, window != nil else {
            disc.removeAnimation(forKey: Self.turnKey)
            return
        }
        guard !isTurning else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        turn.duration = Self.period
        turn.repeatCount = .infinity
        turn.isRemovedOnCompletion = false
        turn.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: Self.period)
        disc.add(turn, forKey: Self.turnKey)
    }
}
