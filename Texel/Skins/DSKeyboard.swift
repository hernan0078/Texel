import SwiftUI
import UIKit

/// Reports whether the app's window is narrower than its landscape screen: Split View or Slide Over beside another
/// app, on an iPad or the open iPhone Duo.
struct SplitViewReader: UIViewRepresentable {
    let changed: (Bool) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.changed = changed
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.changed = changed
        view.report()
    }

    final class Probe: UIView {
        var changed: ((Bool) -> Void)?
        private var last: Bool?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        func report() {
            guard let window, let screen = window.windowScene?.screen else { return }
            let size = screen.bounds.size
            let split = size.width > size.height && window.bounds.width < size.width - 1
            guard split != last else { return }
            last = split
            let changed = changed
            DispatchQueue.main.async { changed?(split) }
        }
    }
}

/// Shows its content the way the system shows a keyboard: along the bottom of the whole screen, across every app in
/// Split View, so the DS touch screen and its controls stay under the player's thumbs while the app's own window keeps
/// only the top screen. A hidden first responder supplies the content as its input view.
struct ScreenWideKeyboard<Content: View>: UIViewRepresentable {
    /// The strip's width over its height.
    var aspect: CGFloat = 3
    @ViewBuilder let content: Content

    func makeUIView(context: Context) -> Responder {
        let view = Responder()
        view.aspect = aspect
        view.host.rootView = AnyView(content)
        return view
    }

    func updateUIView(_ view: Responder, context: Context) {
        view.aspect = aspect
        view.host.rootView = AnyView(content)
        view.present()
    }

    static func dismantleUIView(_ view: Responder, coordinator: ()) {
        view.resignFirstResponder()
    }

    final class Responder: UIView {
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        var aspect: CGFloat = 3
        private var height: NSLayoutConstraint?

        private lazy var keyboard: UIInputView = {
            let strip = UIInputView(frame: CGRect(x: 0, y: 0, width: 1, height: 300), inputViewStyle: .default)
            strip.allowsSelfSizing = true
            strip.backgroundColor = .black
            host.view.backgroundColor = .clear
            host.view.translatesAutoresizingMaskIntoConstraints = false
            // The strip draws its own housing right to the screen's edges.
            host.safeAreaRegions = []
            strip.addSubview(host.view)
            let height = strip.heightAnchor.constraint(equalToConstant: 300)
            height.priority = .init(999)
            self.height = height
            NSLayoutConstraint.activate([
                host.view.leadingAnchor.constraint(equalTo: strip.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: strip.trailingAnchor),
                host.view.topAnchor.constraint(equalTo: strip.topAnchor),
                host.view.bottomAnchor.constraint(equalTo: strip.bottomAnchor),
                height,
            ])
            return strip
        }()

        override var canBecomeFirstResponder: Bool { true }
        override var inputView: UIView? { keyboard }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            present()
        }

        /// Sizes the strip to the screen's width and takes first responder so it appears.
        func present() {
            guard let window, let screen = window.windowScene?.screen else { return }
            let size = screen.bounds.size
            let wanted = min(size.width / aspect, size.height * 0.48).rounded()
            if height?.constant != wanted {
                height?.constant = wanted
                if isFirstResponder { reloadInputViews() }
            }
            if !isFirstResponder {
                DispatchQueue.main.async { [weak self] in _ = self?.becomeFirstResponder() }
            }
        }
    }
}
