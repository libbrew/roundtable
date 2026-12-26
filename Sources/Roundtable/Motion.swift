import SwiftUI

/// Something new in the chat rises into place, once. Old messages just appear, also when they scroll back into view.
struct Arrive: ViewModifier {
    let new: Bool
    @State private var here: Bool
    @Environment(\.accessibilityReduceMotion) private var still

    init(new: Bool) { self.new = new; _here = State(initialValue: !new) }

    func body(content: Content) -> some View {
        content
            .opacity(here ? 1 : 0).offset(y: here || still ? 0 : 12)
            .onAppear { if !here { withAnimation(.spring(duration: 0.35, bounce: 0.12)) { here = true } } }
    }
}

/// Three dots with the wave that runs through the team in a spoken chat. macOS moves them itself, so it can run through a long build for next to nothing.
struct ThinkingDots: NSViewRepresentable {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var still

    final class Dots: NSView {
        var color = NSColor.secondaryLabelColor { didSet { paint() } }
        private let dots = (0..<3).map { _ in CALayer() }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for (i, d) in dots.enumerated() {
                d.frame = CGRect(x: CGFloat(i) * 8, y: 2, width: 5, height: 5); d.cornerRadius = 2.5
                layer?.addSublayer(d)
            }
            setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { nil }
        override var intrinsicContentSize: NSSize { NSSize(width: 21, height: 12) }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); paint() }

        private func paint() { effectiveAppearance.performAsCurrentDrawingAppearance { for d in dots { d.backgroundColor = color.cgColor } } }

        func move(_ on: Bool) {
            for (i, d) in dots.enumerated() {
                if !on { d.removeAllAnimations(); continue }
                guard d.animation(forKey: "wave") == nil else { continue }
                let a = CAKeyframeAnimation(keyPath: "transform.translation.y")
                a.values = [0, 4, 0, 0]; a.keyTimes = [0, 0.25, 0.5, 1]
                a.timingFunctions = [.init(name: .easeOut), .init(name: .easeIn), .init(name: .linear)]
                a.duration = 1.25; a.repeatCount = .infinity; a.isRemovedOnCompletion = false
                a.beginTime = CACurrentMediaTime() + Double(i) * 0.15
                d.add(a, forKey: "wave")
            }
        }
    }

    func makeNSView(context: Context) -> Dots { Dots() }
    func updateNSView(_ v: Dots, context: Context) { v.color = NSColor(color); v.move(!still) }
    func sizeThatFits(_ p: ProposedViewSize, nsView: Dots, context: Context) -> CGSize? { nsView.intrinsicContentSize }
}
