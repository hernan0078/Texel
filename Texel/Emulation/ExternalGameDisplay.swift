import SwiftUI
import UIKit

/// UIKit supplies the same noninteractive scene for wired TVs and AirPlay Screen Mirroring.
@Observable
final class ExternalGameDisplay {
    static let shared = ExternalGameDisplay()
    weak var session: EmulatorSession?
    weak var wiiU: WiiUSession?
    weak var webPS2: PS2WebSession?
    private var receivers: [UUID] = []
    var connected: Bool {
        #if DEBUG
        if ScreenshotMode.pretendsTV { return true }
        #endif
        return !receivers.isEmpty
    }

    func splitsDSScreens(for game: EmulatorSession) -> Bool {
        game.input.system == .nds && game.dsTopScreenOnTV && session === game && connected
    }

    func didConnect(_ id: UUID) {
        guard !receivers.contains(id) else { return }
        receivers.append(id)
    }

    func didDisconnect(_ id: UUID) {
        receivers.removeAll { $0 == id }
    }

    func presents(on id: UUID) -> Bool { receivers.first == id }
}

final class ExternalGameSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let receiverID = UUID()

    func scene(_ scene: UIScene, willConnectTo connection: UISceneSession, options: UIScene.ConnectionOptions) {
        guard connection.role == .windowExternalDisplayNonInteractive, let screen = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: screen)
        window.rootViewController = UIHostingController(rootView: TVGameView(receiverID: receiverID))
        window.backgroundColor = .black
        window.isHidden = false
        self.window = window
        ExternalGameDisplay.shared.didConnect(receiverID)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        ExternalGameDisplay.shared.didDisconnect(receiverID)
        window = nil
    }
}

extension View {
    /// iOS 27 starts the noninteractive scene only after the foreground player registers an accessory.
    @ViewBuilder func gameExternalDisplay() -> some View {
        if #available(iOS 27.0, *) {
            sceneAccessory {
                ExternalNonInteractiveAccessory { ExternalGameAccessoryView() }
            }
        } else {
            self
        }
    }
}

private struct ExternalGameAccessoryView: View {
    @State private var receiverID = UUID()

    var body: some View {
        TVGameView(receiverID: receiverID)
            .onAppear { ExternalGameDisplay.shared.didConnect(receiverID) }
            .onDisappear { ExternalGameDisplay.shared.didDisconnect(receiverID) }
    }
}

private struct TVGameView: View {
    let receiverID: UUID
    var body: some View {
        ZStack {
            Color.black
            if !ExternalGameDisplay.shared.presents(on: receiverID) {
                Color.black
            } else if let session = ExternalGameDisplay.shared.session {
                if ExternalGameDisplay.shared.splitsDSScreens(for: session) {
                    DSSingleScreen(session: session, panel: .topOnTV)
                } else {
                    GameScreenView(session: session, external: true, acceptsTouch: false)
                        .aspectRatio(session.frameSize, contentMode: .fit)
                }
            } else if let wiiU = ExternalGameDisplay.shared.wiiU {
                WiiUScreenView(session: wiiU, external: true).aspectRatio(16/9, contentMode: .fit)
            } else if let web = ExternalGameDisplay.shared.webPS2 {
                PS2WebScreen(external: true, session: web).aspectRatio(web.displayAspect, contentMode: .fit)
            } else {
                Text("Open a game in Texel").font(.title2).foregroundStyle(.white)
            }
        }
        .ignoresSafeArea()
    }
}

/// A single core-owned drawing surface follows the active presentation window, including while paused.
struct GameDisplaySurface: UIViewRepresentable {
    let surface: UIView?

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ container: UIView, context: Context) {
        if let surface { Self.mount(surface, in: container) }
    }

    static func mount(_ surface: UIView, in container: UIView) {
        guard surface.superview !== container else { return }
        surface.frame = container.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(surface)
        surface.setNeedsLayout()
    }
}
