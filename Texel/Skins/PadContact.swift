import SwiftUI
import UIKit

/// An immediate, independently owned touch on a control. A second thumb can play another control.
/// Set while a pad is rendered to a still image (the review sheet), where live UIKit touch surfaces can't be drawn.
private struct PadSnapshotKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var padSnapshot: Bool {
        get { self[PadSnapshotKey.self] }
        set { self[PadSnapshotKey.self] = newValue }
    }
}

/// A touch surface for one pad control. Renders nothing when the pad is drawn as a still image.
struct PadContact: View {
    @Environment(\.padSnapshot) private var snapshot
    let move: (CGPoint, CGSize) -> Void
    let finish: (_ cancelled: Bool) -> Void

    init(move: @escaping (CGPoint, CGSize) -> Void, finish: @escaping (_ cancelled: Bool) -> Void) {
        self.move = move
        self.finish = finish
    }

    var body: some View {
        if snapshot { Color.clear } else { PadContactSurface(move: move, finish: finish) }
    }
}

struct PadContactSurface: UIViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let move: (CGPoint, CGSize) -> Void
    let finish: (_ cancelled: Bool) -> Void

    final class Surface: UIView {
        var move: ((CGPoint, CGSize) -> Void)?
        var finish: ((Bool) -> Void)?
        private var finger: UITouch?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard finger == nil, let touch = touches.first else { return }
            finger = touch
            move?(touch.location(in: self), bounds.size)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let finger, touches.contains(finger) else { return }
            move?(finger.location(in: self), bounds.size)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let finger, touches.contains(finger) { end(cancelled: false) }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { end(cancelled: true) }

        func end(cancelled: Bool) {
            guard finger != nil else { return }
            finger = nil
            finish?(cancelled)
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.move = move
        view.finish = finish
        if !isEnabled { view.end(cancelled: true) }
        view.isUserInteractionEnabled = isEnabled
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.end(cancelled: true)
    }
}

@MainActor
enum PadHaptics {
    static let preference = "touchControlHaptics"
    private static let click = UIImpactFeedbackGenerator(style: .rigid)
    private static let spring = UIImpactFeedbackGenerator(style: .soft)
    private static let detent = UISelectionFeedbackGenerator()
    private static var enabled: Bool { UserDefaults.standard.object(forKey: preference) as? Bool ?? true }

    static func press() {
        guard enabled else { return }
        click.impactOccurred(intensity: 0.65)
        spring.prepare()
    }

    static func release() {
        guard enabled else { return }
        spring.impactOccurred(intensity: 0.30)
    }

    static func direction() {
        guard enabled else { return }
        detent.selectionChanged()
        detent.prepare()
    }

    static func stickEngaged() {
        guard enabled else { return }
        spring.impactOccurred(intensity: 0.40)
        click.prepare()
    }

    static func rim() {
        guard enabled else { return }
        click.impactOccurred(intensity: 0.85)
        spring.prepare()
    }

    static func recenter(distance: CGFloat) {
        guard enabled, distance > 0.14 else { return }
        spring.impactOccurred(intensity: 0.25 + 0.35 * min(1, distance))
    }
}
