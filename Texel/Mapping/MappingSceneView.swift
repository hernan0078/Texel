import SceneKit
import SwiftUI

/// The 3D mapping view: the console's own controller on the left and a modern controller on the right.
/// Drag to rotate, pinch to zoom. Tap a button on the modern controller, then tap the console button it should press.
struct MappingSceneView: UIViewRepresentable {
    let profile: MappingProfile
    @Binding var selection: PadSource?
    let onAssign: (PadSource, RetroPad) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.minimumVerticalAngle = -70
        view.defaultCameraController.maximumVerticalAngle = 70
        view.scene = context.coordinator.buildScene()
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:))))
        context.coordinator.refresh()
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.refresh()
    }

    final class Coordinator: NSObject {
        var parent: MappingSceneView
        private var sources: [PadSource: SCNNode] = [:]
        private var targets: [RetroPad: SCNNode] = [:]
        private var labels: [PadSource: SCNNode] = [:]
        /// Each console button's own colour, to return to when it is not lit.
        private var baseColors: [RetroPad: UIColor] = [:]

        private let accent = UIColor(Theme.v)
        private let plain = UIColor(white: 0.82, alpha: 1)

        init(_ parent: MappingSceneView) { self.parent = parent }

        // MARK: Scene

        func buildScene() -> SCNScene {
            let scene = SCNScene()
            let camera = SCNNode()
            camera.camera = SCNCamera()
            // Fit the pair of controllers to the view's width, whatever its shape.
            camera.camera?.projectionDirection = .horizontal
            camera.camera?.fieldOfView = 62
            camera.position = SCNVector3(0, 6.2, 8.6)
            camera.look(at: SCNVector3(0, 0.1, 0))
            scene.rootNode.addChildNode(camera)

            let modern = modernController()
            modern.position = SCNVector3(2.5, 0, 0)
            scene.rootNode.addChildNode(modern)

            let original = originalController()
            original.position = SCNVector3(-2.5, 0, 0)
            scene.rootNode.addChildNode(original)
            return scene
        }

        private func material(_ color: UIColor) -> SCNMaterial {
            let material = SCNMaterial()
            material.diffuse.contents = color
            material.lightingModel = .physicallyBased
            material.roughness.contents = 0.45
            return material
        }

        private func button(radius: CGFloat, height: CGFloat = 0.14, at position: SCNVector3, name: String) -> SCNNode {
            let node = SCNNode(geometry: SCNCylinder(radius: radius, height: height))
            node.geometry?.materials = [material(plain)]
            node.position = position
            node.name = name
            return node
        }

        private func bar(width: CGFloat, at position: SCNVector3, name: String) -> SCNNode {
            let node = SCNNode(geometry: SCNBox(width: width, height: 0.2, length: 0.34, chamferRadius: 0.08))
            node.geometry?.materials = [material(plain)]
            node.position = position
            node.name = name
            return node
        }

        /// A caption that always faces the camera.
        private func caption(_ text: String, size: CGFloat = 0.25) -> SCNNode {
            let node = SCNNode(geometry: SCNPlane(width: size * 2.4, height: size))
            node.geometry?.firstMaterial?.diffuse.contents = Self.image(for: text)
            node.geometry?.firstMaterial?.lightingModel = .constant
            node.geometry?.firstMaterial?.isDoubleSided = true
            node.constraints = [SCNBillboardConstraint()]
            node.position = SCNVector3(0, 0.3, 0)
            // Captions draw over the controllers so a nearer button never hides a name.
            node.renderingOrder = 10
            node.geometry?.firstMaterial?.readsFromDepthBuffer = false
            return node
        }

        private static func image(for text: String) -> UIImage {
            let size = CGSize(width: 240, height: 100)
            return UIGraphicsImageRenderer(size: size).image { _ in
                UIColor.black.withAlphaComponent(0.55).setFill()
                UIBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 14), cornerRadius: 30).fill()
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 38, weight: .bold), .foregroundColor: UIColor.white, .paragraphStyle: style,
                ]
                (text as NSString).draw(in: CGRect(x: 0, y: 26, width: size.width, height: 50), withAttributes: attributes)
            }
        }

        private func body(color: UIColor, width: CGFloat) -> SCNNode {
            let node = SCNNode()
            let slab = SCNNode(geometry: SCNBox(width: width, height: 0.5, length: 2.2, chamferRadius: 0.24))
            slab.geometry?.materials = [material(color)]
            node.addChildNode(slab)
            return node
        }

        private func modernController() -> SCNNode {
            let root = body(color: UIColor(white: 0.16, alpha: 1), width: 4.2)
            for side in [-1.0, 1.0] {
                let grip = SCNNode(geometry: SCNCapsule(capRadius: 0.5, height: 2.4))
                grip.geometry?.materials = [material(UIColor(white: 0.16, alpha: 1))]
                grip.eulerAngles = SCNVector3(Float.pi / 2, 0, 0)
                grip.position = SCNVector3(Float(side) * 1.75, -0.08, 0.9)
                root.addChildNode(grip)
            }
            // D-pad and sticks are shown but are not remappable.
            for size in [(0.9, 0.28), (0.28, 0.9)] {
                let arm = SCNNode(geometry: SCNBox(width: size.0, height: 0.12, length: size.1, chamferRadius: 0.04))
                arm.geometry?.materials = [material(UIColor(white: 0.4, alpha: 1))]
                arm.position = SCNVector3(-1.35, 0.3, -0.25)
                root.addChildNode(arm)
            }
            let places: [(PadSource, SCNVector3, CGFloat)] = [
                (.south, SCNVector3(1.35, 0.3, 0.1), 0.2), (.east, SCNVector3(1.72, 0.3, -0.25), 0.2),
                (.west, SCNVector3(0.98, 0.3, -0.25), 0.2), (.north, SCNVector3(1.35, 0.3, -0.6), 0.2),
                (.l3, SCNVector3(-0.6, 0.36, 0.5), 0.3), (.r3, SCNVector3(0.6, 0.36, 0.5), 0.3),
                (.options, SCNVector3(0, 0.3, -0.45), 0.13),
            ]
            for (source, position, radius) in places {
                let node = button(radius: radius, height: source == .l3 || source == .r3 ? 0.3 : 0.14, at: position, name: source.rawValue)
                add(node, for: source, to: root)
            }
            let bars: [(PadSource, SCNVector3)] = [
                (.l1, SCNVector3(-1.4, 0.2, -1.12)), (.r1, SCNVector3(1.4, 0.2, -1.12)),
                (.l2, SCNVector3(-1.4, -0.12, -1.3)), (.r2, SCNVector3(1.4, -0.12, -1.3)),
            ]
            for (source, position) in bars {
                add(bar(width: 1.0, at: position, name: source.rawValue), for: source, to: root)
            }
            return root
        }

        private func add(_ node: SCNNode, for source: PadSource, to root: SCNNode) {
            let label = caption("")
            node.addChildNode(label)
            labels[source] = label
            sources[source] = node
            root.addChildNode(node)
        }

        /// The families of original controller shapes.
        private enum Shape { case playStation, superNintendo, nintendo, handheld, nintendo64, gameCube, wiiRemote, genesis }

        private func shape(for system: GameSystem) -> Shape {
            switch system {
            case .ps1, .ps2: .playStation
            case .snes: .superNintendo
            case .nintendoSwitch: .handheld
            case .nes: .nintendo
            case .n64: .nintendo64
            case .gamecube, .dreamcast: .gameCube
            case .wii, .wiiu: .wiiRemote
            case .genesis: .genesis
            case .gb, .gbc, .gba, .nds, .n3ds, .psp, .vita: .handheld
            }
        }

        private func part(_ geometry: SCNGeometry, _ color: UIColor, at position: SCNVector3, tilt: SCNVector3 = SCNVector3Zero) -> SCNNode {
            let node = SCNNode(geometry: geometry)
            geometry.materials = [material(color)]
            node.position = position
            node.eulerAngles = tilt
            return node
        }

        private func cross(at position: SCNVector3, color: UIColor, in root: SCNNode) {
            for size in [(0.86, 0.27), (0.27, 0.86)] {
                root.addChildNode(part(SCNBox(width: size.0, height: 0.12, length: size.1, chamferRadius: 0.04), color, at: position))
            }
        }

        /// The console's own controller, shaped and coloured after the real one, with one tappable part per button.
        private func originalController() -> SCNNode {
            let system = parent.profile.system
            let shape = shape(for: system)
            let root = SCNNode()
            let half = Float.pi / 2
            func rgb(_ hex: UInt32) -> UIColor {
                UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
            }

            // Body, d-pad position and where the face buttons are centred.
            var face = SCNVector3(1.3, 0.3, -0.1)
            var pad = SCNVector3(-1.3, 0.3, -0.1)
            var colors: [RetroPad: UIColor] = [:]
            var spread: Float = 0.36
            switch shape {
            case .playStation:
                let grey = rgb(0x2A2A30)
                root.addChildNode(part(SCNBox(width: 3.5, height: 0.5, length: 1.6, chamferRadius: 0.25), grey, at: SCNVector3(0, 0, -0.2)))
                for side: Float in [-1, 1] {
                    // The long handles that splay outwards, and the round pods the d-pad and buttons sit on.
                    root.addChildNode(part(SCNCapsule(capRadius: 0.42, height: 2.5), grey, at: SCNVector3(side * 1.5, -0.1, 0.75),
                                           tilt: SCNVector3(half, 0, side * 0.22)))
                    root.addChildNode(part(SCNCylinder(radius: 0.78, height: 0.5), grey, at: SCNVector3(side * 1.3, 0.02, -0.1)))
                }
                colors = [.x: rgb(0x3FBF9F), .a: rgb(0xE8505B), .b: rgb(0x6C8CFF), .y: rgb(0xE08FD0)]
            case .superNintendo:
                let grey = rgb(0xC9C9CF)
                root.addChildNode(part(SCNBox(width: 2.6, height: 0.45, length: 1.5, chamferRadius: 0.15), grey, at: SCNVector3(0, 0, -0.1)))
                for side: Float in [-1, 1] {
                    root.addChildNode(part(SCNCylinder(radius: 0.95, height: 0.45), grey, at: SCNVector3(side * 1.3, 0, -0.1)))
                }
                colors = [.a: rgb(0xD8343C), .b: rgb(0xE9C63A), .x: rgb(0x3C61C8), .y: rgb(0x2F9A57)]
            case .nintendo:
                root.addChildNode(part(SCNBox(width: 3.8, height: 0.4, length: 1.7, chamferRadius: 0.06), rgb(0xBFBFC2), at: SCNVector3(0, 0, 0)))
                root.addChildNode(part(SCNBox(width: 3.5, height: 0.42, length: 1.1, chamferRadius: 0.04), rgb(0x1E1E22), at: SCNVector3(0, 0.01, 0.15)))
                face = SCNVector3(1.25, 0.26, 0.25); pad = SCNVector3(-1.25, 0.26, 0.15)
                colors = [.a: rgb(0xD0282E), .b: rgb(0xD0282E)]
            case .handheld:
                let tint = UIColor(system.colors.first ?? Theme.u)
                root.addChildNode(part(SCNBox(width: 4.2, height: 0.45, length: 2.0, chamferRadius: 0.3), tint, at: SCNVector3(0, 0, 0)))
                root.addChildNode(part(SCNBox(width: 1.7, height: 0.46, length: 1.2, chamferRadius: 0.04), rgb(0x0C0E14), at: SCNVector3(0, 0.01, -0.15)))
                face = SCNVector3(1.5, 0.28, -0.1); pad = SCNVector3(-1.5, 0.28, -0.1)
                spread = 0.3
            case .nintendo64:
                let grey = rgb(0x9B9BA1)
                root.addChildNode(part(SCNBox(width: 3.8, height: 0.5, length: 1.3, chamferRadius: 0.3), grey, at: SCNVector3(0, 0, -0.35)))
                for x: Float in [-1.5, 0, 1.5] {
                    root.addChildNode(part(SCNCapsule(capRadius: 0.42, height: 2.3), grey, at: SCNVector3(x, -0.1, 0.55), tilt: SCNVector3(half, 0, 0)))
                }
                root.addChildNode(part(SCNCylinder(radius: 0.2, height: 0.36), rgb(0x6A6A70), at: SCNVector3(0, 0.36, 0.2)))
                colors = [.a: rgb(0x2D62D8), .b: rgb(0x2FA05A), .start: rgb(0xD8343C)]
            case .gameCube:
                let indigo = rgb(0x5B4BB0)
                root.addChildNode(part(SCNBox(width: 3.4, height: 0.5, length: 1.4, chamferRadius: 0.3), indigo, at: SCNVector3(0, 0, -0.3)))
                for side: Float in [-1, 1] {
                    root.addChildNode(part(SCNCapsule(capRadius: 0.5, height: 2.3), indigo, at: SCNVector3(side * 1.45, -0.1, 0.45),
                                           tilt: SCNVector3(half, 0, side * 0.12)))
                }
                root.addChildNode(part(SCNCylinder(radius: 0.3, height: 0.34), rgb(0xD9D9DE), at: SCNVector3(-1.4, 0.36, -0.3)))
                root.addChildNode(part(SCNCylinder(radius: 0.24, height: 0.34), rgb(0xE6C23A), at: SCNVector3(0.6, 0.36, 0.5)))
                pad = SCNVector3(-0.6, 0.3, 0.5); face = SCNVector3(1.4, 0.3, -0.3)
                colors = [.a: rgb(0x28A57A), .b: rgb(0xD8343C), .r: rgb(0x6E5BD0)]
            case .wiiRemote:
                let white = rgb(0xF2F2F4)
                root.addChildNode(part(SCNBox(width: 1.1, height: 0.5, length: 3.6, chamferRadius: 0.16), white, at: SCNVector3(0.9, 0, 0)))
                root.addChildNode(part(SCNCapsule(capRadius: 0.5, height: 1.9), white, at: SCNVector3(-1.2, 0, 0.2), tilt: SCNVector3(half, 0, 0)))
                root.addChildNode(part(SCNCylinder(radius: 0.26, height: 0.36), rgb(0xC9C9CF), at: SCNVector3(-1.2, 0.4, -0.25)))
                pad = SCNVector3(0.9, 0.3, -1.25)
            case .genesis:
                let black = rgb(0x16161A)
                root.addChildNode(part(SCNBox(width: 2.6, height: 0.45, length: 1.5, chamferRadius: 0.3), black, at: SCNVector3(0, 0, -0.15)))
                for side: Float in [-1, 1] {
                    root.addChildNode(part(SCNCylinder(radius: 1.0, height: 0.45), black, at: SCNVector3(side * 1.25, 0, 0.05)))
                }
                pad = SCNVector3(-1.3, 0.3, 0.05); face = SCNVector3(1.25, 0.3, 0.05)
            }
            cross(at: pad, color: shape == .wiiRemote ? rgb(0xD0D0D6) : rgb(0x101014), in: root)

            func place(_ node: SCNNode, _ entry: (button: RetroPad, name: String)) {
                node.name = "target:\(entry.button.rawValue)"
                node.addChildNode(caption(entry.name, size: 0.22))
                targets[entry.button] = node
                baseColors[entry.button] = colors[entry.button] ?? plain
                root.addChildNode(node)
            }
            let all = system.padButtons
            func entry(_ button: RetroPad) -> (button: RetroPad, name: String)? { all.first { $0.button == button } }

            if shape == .wiiRemote {
                // The Remote from top to bottom: A, minus and plus, 1 and 2; B is the trigger underneath; C and Z are on the Nunchuk.
                let spots: [(RetroPad, SCNVector3, CGFloat)] = [
                    (.a, SCNVector3(0.9, 0.3, -0.55), 0.26), (.l, SCNVector3(0.6, 0.3, 0.1), 0.11), (.r, SCNVector3(1.2, 0.3, 0.1), 0.11),
                    (.start, SCNVector3(0.9, 0.3, 0.9), 0.17), (.select, SCNVector3(0.9, 0.3, 1.35), 0.17),
                    (.b, SCNVector3(0.9, -0.3, -0.9), 0.24), (.x, SCNVector3(-1.2, 0.2, -0.85), 0.16), (.y, SCNVector3(-1.2, -0.15, -0.85), 0.22),
                    (.r2, SCNVector3(1.9, 0.3, -1.3), 0.18), (.l2, SCNVector3(-2.1, 0.3, 0.2), 0.18),
                ]
                for (button, position, radius) in spots { if let found = entry(button) { place(self.button(radius: radius, at: position, name: ""), found) } }
                return root
            }

            // Face buttons. Four make the usual diamond (libretro A is the right one, B the bottom one);
            // two sit side by side; six are two rows of three.
            let diamond: [RetroPad: (Float, Float)] = [.a: (1, 0), .b: (0, 1), .x: (0, -1), .y: (-1, 0)]
            let faceButtons = all.filter { diamond[$0.button] != nil }
            let hasDiamond = faceButtons.count == 4 && shape != .genesis && shape != .gameCube
            if hasDiamond {
                for found in faceButtons {
                    let offset = diamond[found.button]!
                    place(button(radius: 0.19, at: SCNVector3(face.x + offset.0 * spread, face.y, face.z + offset.1 * spread), name: ""), found)
                }
            } else if shape == .gameCube {
                let spots: [(RetroPad, Float, Float, CGFloat)] = [(.a, 0, 0, 0.3), (.b, -0.5, 0.3, 0.16), (.x, 0.5, -0.1, 0.17), (.y, 0, -0.5, 0.17)]
                for (button, x, z, radius) in spots {
                    if let found = entry(button) { place(self.button(radius: radius, at: SCNVector3(face.x + x, face.y, face.z + z), name: ""), found) }
                }
            } else if shape == .genesis {
                // A B C along the bottom, X Y Z above them.
                let rows: [[RetroPad]] = [[.y, .b, .a], [.l, .x, .r]]
                for (row, buttons) in rows.enumerated() {
                    for (column, button) in buttons.enumerated() {
                        guard let found = entry(button) else { continue }
                        let x = face.x - 0.42 + Float(column) * 0.42
                        place(self.button(radius: row == 0 ? 0.18 : 0.14, at: SCNVector3(x, face.y, face.z + 0.25 - Float(row) * 0.45 - Float(column) * 0.08), name: ""), found)
                    }
                }
            } else {
                // Two buttons: B on the left, A on the right, A a little higher on the handhelds.
                if let b = entry(.b) { place(button(radius: 0.2, at: SCNVector3(face.x - 0.28, face.y, face.z + 0.12), name: ""), b) }
                if let a = entry(.a) { place(button(radius: 0.2, at: SCNVector3(face.x + 0.28, face.y, face.z - (shape == .nintendo ? -0.12 : 0.12)), name: ""), a) }
            }

            // Start and Select in the middle.
            let middle: [RetroPad] = shape == .nintendo64 ? [.start] : [.select, .start]
            let present = middle.compactMap(entry)
            for (index, found) in present.enumerated() {
                let x = present.count == 1 ? Float(0) : -0.3 + Float(index) * 0.6
                let z: Float = shape == .handheld ? 0.75 : (shape == .nintendo64 ? -0.45 : (shape == .gameCube ? -0.3 : 0.1))
                place(bar(width: 0.42, at: SCNVector3(x, shape == .playStation ? 0.28 : 0.26, z), name: ""), found)
            }

            // Stick presses (PlayStation) are the sticks themselves.
            for (button, x) in [(RetroPad.l3, Float(-0.62)), (.r3, 0.62)] {
                if let found = entry(button) { place(self.button(radius: 0.3, height: 0.3, at: SCNVector3(x, 0.36, 0.5), name: ""), found) }
            }

            // Shoulder buttons along the top edge, the second pair behind and below the first.
            let handled = Set(targets.keys)
            for found in all where !handled.contains(found.button) && [.l, .r, .l2, .r2].contains(found.button) {
                let left = found.button == .l || found.button == .l2
                var back = found.button == .l2 || found.button == .r2
                var x: Float = left ? -1.3 : 1.3
                var z: Float = shape == .handheld ? -1.02 : -1.0
                if shape == .nintendo64 {
                    // Z is the trigger under the middle handle.
                    if found.button == .l2 { x = 0; z = 0.3; back = true }
                } else if shape == .gameCube, found.button == .r {
                    // Z sits in front of the right trigger.
                    x = 1.3; z = -0.85; back = false
                }
                let node = bar(width: found.button == .l2 && shape == .nintendo64 ? 0.5 : 0.95, at: SCNVector3(x, back ? -0.14 : 0.18, back && shape != .nintendo64 ? z - 0.16 : z), name: "")
                place(node, found)
            }
            return root
        }

        // MARK: State

        /// Updates captions and highlights from the profile and the selection.
        func refresh() {
            let profile = parent.profile
            let chosen = parent.selection
            let lit = chosen.flatMap { profile.target(for: $0) }
            for (source, node) in sources {
                node.geometry?.firstMaterial?.diffuse.contents = source == chosen ? accent : plain
                node.geometry?.firstMaterial?.emission.contents = source == chosen ? accent.withAlphaComponent(0.5) : UIColor.black
                let name = profile.target(for: source).map { profile.system.padButtonName($0) } ?? "–"
                labels[source]?.geometry?.firstMaterial?.diffuse.contents = Self.image(for: name)
            }
            for (button, node) in targets {
                node.geometry?.firstMaterial?.diffuse.contents = button == lit ? accent : (baseColors[button] ?? plain)
                node.geometry?.firstMaterial?.emission.contents = button == lit ? accent.withAlphaComponent(0.5) : UIColor.black
            }
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? SCNView else { return }
            let hits = view.hitTest(gesture.location(in: view), options: [.searchMode: SCNHitTestSearchMode.all.rawValue])
            for hit in hits {
                // A caption belongs to the button it sits on.
                var node: SCNNode? = hit.node
                while let current = node, current.name == nil || current.name?.isEmpty == true { node = current.parent }
                guard let name = node?.name else { continue }
                if let source = PadSource(rawValue: name) {
                    parent.selection = parent.selection == source ? nil : source
                    return
                }
                if name.hasPrefix("target:"), let raw = UInt32(name.dropFirst(7)), let button = RetroPad(rawValue: raw),
                   let source = parent.selection {
                    parent.onAssign(source, button)
                    return
                }
            }
        }
    }
}
