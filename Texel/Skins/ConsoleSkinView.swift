import SwiftUI

struct ConsoleSkinView<Screen: View>: View {
    let system: GameSystem
    let style: PadStyle
    let input: GameInput
    let presentation: ConsoleSkinLayout.Presentation
    var displayAspect: CGFloat?
    var dsTouchScreenOnly = false
    var overlayOpacity: Double?
    /// How the overlay's buttons look, and the colour of tinted glass.
    var overlayLook: OverlayLook = .clear
    var overlayTint: Color?
    var layout = TouchLayout()
    var editor: PadLayoutEditor?
    var overlayEditor: OverlayControlEditor?
    /// A second picture with its own view (the Wii U GamePad screen), shown in the layout's second screen.
    var secondScreen: AnyView?
    /// Shortcuts in the bezel under the picture.
    var quickActions: [QuickAction] = []
    var onQuickAction: (QuickAction) -> Void = { _ in }
    /// The Wii U skin's swap key: shows the GamePad picture where the TV picture is, and back.
    var onSwapScreens: (() -> Void)?
    let menu: () -> Void
    @ViewBuilder let screen: (CGSize) -> Screen

    private var wideAdvance: Bool { system == .gba && presentation == .landscape && overlayOpacity == nil }
    /// The overlay draws the console's own controls rather than glass.
    private var consoleOverlay: Bool { overlayOpacity != nil && overlayLook.usesConsoleButtons }
    private var glassTint: Color? { overlayLook == .tinted ? overlayTint : nil }
    /// The overlay's face buttons move as one set: the player's choice, or by default with the console's own look.
    private var facesTogether: Bool { overlayOpacity != nil && (layout.faceButtonsTogether ?? overlayLook.usesConsoleButtons) }
    @AppStorage(RGBStickLights.preference) private var stickLights = true
    /// A button's glass colour on the full-screen overlay: its own colour if it has one, otherwise the overall tint.
    private func glassTint(for id: String) -> Color? { layout.color(id: id) ?? glassTint }
    /// The stick button in the middle of the d-pad moves, sizes and selects with the d-pad.
    /// The full-screen overlay's shortcuts move and size by slot, so changing a slot's shortcut keeps its place.
    static func quickPlacementID(_ index: Int) -> String { "quick.\(index)" }

    /// The left and right safe-area insets of the window the game is shown in.
    static var windowSideInsets: (leading: CGFloat, trailing: CGFloat) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return (0, 0) }
        let insets = window.safeAreaInsets
        return window.effectiveUserInterfaceLayoutDirection == .rightToLeft ? (insets.right, insets.left) : (insets.left, insets.right)
    }

    static func placementID(_ control: ConsoleSkinLayout.Control) -> String {
        if case .nub(0) = control.part { return "Direction pad" }
        return control.id
    }

    var body: some View {
        GeometryReader { geo in
            let overlay = overlayOpacity != nil
            let model = ConsoleSkinLayout(system: system, presentation: overlay && presentation == .portrait ? .controls : presentation,
                                          displayAspect: displayAspect, dsTouchScreenOnly: dsTouchScreenOnly, overlayControls: overlay, fill: overlay ? nil : geo.size,
                                          quickActions: quickActions, wii: input.wiiController)
            let scale = min(overlay ? 1.12 : .greatestFiniteMagnitude, model.scale(in: geo.size))
            let width = overlay ? geo.size.width : model.size.width * scale
            let height = overlay ? geo.size.height : model.size.height * scale
            let insets = geo.safeAreaInsets
            // Over a full-screen picture the controls may be dragged into a side the safe area leaves out (the Duo's
            // cover screen keeps a whole strip for its corner camera); the screen's own edge is the limit. This view
            // usually sits inside the safe area already, where its own insets are zero, so the window's count too:
            // with only its own, the buttons stopped at the strip's edge.
            let window = Self.windowSideInsets
            let sideRoom = (leading: max(insets.leading, window.leading), trailing: max(insets.trailing, window.trailing))
            // Upright, the overlay's picture is centred on the whole screen, side strips included (the Duo's cover
            // screen keeps one beside its camera): MENU and the shortcuts centre on it too.
            let pictureShift = overlay && presentation != .landscape ? (sideRoom.trailing - sideRoom.leading) / 2 : 0
            let full = CGRect(x: -insets.leading, y: -insets.top, width: width + insets.leading + insets.trailing,
                              height: height + insets.top + insets.bottom)
            // With a second picture of its own, the main one fills only the first screen.
            let split = !overlay && secondScreen != nil && model.screens.count == 2
            // Under the overlay the picture stays clear of the shortcuts, scaled by the player's pinch setting.
            let shortcuts = quickActions.filter { $0 != .none }.isEmpty ? 0 : quickActions.count
            let rawViewport = overlay ? model.overlayPictureArea(full: full, available: geo.size, scale: scale, quickCount: shortcuts)
                : (split ? model.screens.first : model.window)?.applying(CGAffineTransform(scaleX: scale, y: scale))
            let screenScale = overlay ? layout.screenScale(landscape: model.wide) : 1
            let sized: CGRect? = rawViewport.map { rect in
                guard overlay, abs(screenScale - 1) > 0.005 else { return rect }
                let maxScale = min(full.width / max(1, rect.width), full.height / max(1, rect.height))
                let applied = min(maxScale, screenScale)
                let newW = rect.width * applied
                let newH = rect.height * applied
                let cx = min(max(rect.midX, full.minX + newW / 2), full.maxX - newW / 2)
                let cy = min(max(rect.midY, full.minY + newH / 2), full.maxY - newH / 2)
                return CGRect(x: cx - newW / 2, y: cy - newH / 2, width: newW, height: newH)
            }
            // The player may slide the picture up or down, but only as far as it stays inside the safe area.
            let travel: ClosedRange<CGFloat> = sized.map { rect in
                overlay ? -max(0, rect.minY)...max(0, geo.size.height - rect.maxY) : 0...0
            } ?? 0...0
            let viewport: CGRect? = sized.map { rect in
                let shift = min(max(layout.screenOffset(landscape: model.wide), travel.lowerBound), travel.upperBound)
                return rect.offsetBy(dx: 0, dy: shift)
            }
            let second = split ? model.screens[1].applying(CGAffineTransform(scaleX: scale, y: scale)) : nil
            // The housing continues to the screen's edges: under the status bar and home indicator, and across any
            // margin the scaled layout leaves.
            let marginX = max(0, (geo.size.width - width) / 2), marginY = max(0, (geo.size.height - height) / 2)
            let bleed = EdgeInsets(top: (insets.top + marginY) / scale, leading: (insets.leading + marginX) / scale,
                                   bottom: (insets.bottom + marginY) / scale, trailing: (insets.trailing + marginX) / scale)
            let shell = model.bleeding(bleed)
            ZStack(alignment: .topLeading) {
                if !overlay {
                    ShellBackdrop(model: shell, style: style, scale: scale).equatable()
                        .frame(width: width + (bleed.leading + bleed.trailing) * scale, height: height + (bleed.top + bleed.bottom) * scale)
                        .offset(x: -bleed.leading * scale, y: -bleed.top * scale)
                        // Lay out at the housing's own size so the overflow doesn't resize (and recentre) the stack.
                        .frame(width: width, height: height, alignment: .topLeading)
                }
                if let viewport {
                    screen(viewport.size)
                        .environment(\.overlayScreenTravel, travel)
                        .frame(width: viewport.width, height: viewport.height)
                        .clipped()
                        .position(x: viewport.midX, y: viewport.midY)
                }
                if let second, let secondScreen {
                    secondScreen
                        .frame(width: second.width, height: second.height)
                        .clipped()
                        .position(x: second.midX, y: second.midY)
                }
                if !overlay, ConsoleShellArtwork.screenGaps(model) != nil {
                    // Two-screen pictures leave black around the smaller screen; the shell and bezels cover it.
                    ShellBackdrop(model: shell, style: style, scale: scale, gapsOnly: true).equatable()
                        .frame(width: width + (bleed.leading + bleed.trailing) * scale, height: height + (bleed.top + bleed.bottom) * scale)
                        .offset(x: -bleed.leading * scale, y: -bleed.top * scale)
                        // Lay out at the housing's own size so the overflow doesn't resize (and recentre) the stack.
                        .frame(width: width, height: height, alignment: .topLeading)
                }
                if overlay {
                    // Together, the face buttons move as one cluster (on their plate or pod with the console's own look);
                    // apart, each has its own place.
                    let faces = model.controls.filter { $0.group == .faces }
                    if facesTogether && !faces.isEmpty {
                        let target = groupBounds(faces, scale: scale)
                        let facePlacement = layout.placement(id: "Face buttons", landscape: model.wide)
                        let effectiveOpacity = overlayEditor == nil ? (facePlacement.opacity ?? overlayOpacity ?? 1) : max(0.25, facePlacement.opacity ?? 1)
                        controlGroup(faces, scale: scale)
                            .opacity(effectiveOpacity)
                            .id(presentation)
                            .modifier(OverlayPlacement(id: "Face buttons", center: groupCenter(faces, model: model, available: geo.size, scale: scale, room: sideRoom), available: geo.size,
                                                       target: CGSize(width: target.width * scale, height: target.height * scale),
                                                       placement: facePlacement, editor: overlayEditor, sideRoom: sideRoom))
                    }
                    // The shortcuts float too: above the controls in portrait, beside the picture in landscape.
                    let lift = (geo.size.height - model.size.height * scale) / scale
                    let spots = model.overlayQuickSpots(quickActions.count, shift: lift)
                    let extra = geo.size.width - model.size.width * scale
                    ForEach(Array(zip(quickActions, spots).enumerated()), id: \.offset) { index, item in
                        // In the editor an empty slot shows too, so the player can give it a shortcut.
                        if item.0 != .none || overlayEditor != nil {
                            let id = Self.quickPlacementID(index)
                            let placement = layout.placement(id: id, landscape: model.wide)
                            let center = CGPoint(x: item.1.x * scale + (model.wide ? (item.1.x < model.size.width / 2 ? 0 : extra) : extra / 2 + pictureShift),
                                                 y: item.1.y * scale + (model.wide ? 0 : geo.size.height - model.size.height * scale))
                            // They fade with the other controls (the slider never goes below 10%).
                            let effectiveOpacity = overlayEditor == nil ? (placement.opacity ?? overlayOpacity ?? 1) : max(0.25, placement.opacity ?? 1)
                            Group {
                                if item.0 == .none {
                                    Image(systemName: "plus")
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.8))
                                        .frame(width: 44, height: 44)
                                        .background(Circle().strokeBorder(.white.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
                                } else {
                                    Button { onQuickAction(item.0) } label: { Color.clear }
                                        .buttonStyle(OverlayQuickButton(action: item.0,
                                                                        tint: layout.color(id: id) ?? (overlayLook == .tinted ? overlayTint : nil)))
                                        .frame(width: 44, height: 44)
                                }
                            }
                            .opacity(effectiveOpacity)
                            .accessibilityLabel(item.0 == .none ? "Empty shortcut" : item.0.name)
                            .accessibilityIdentifier("skin.quick." + (item.0 == .none ? "empty\(index)" : item.0.rawValue))
                            .id("\(presentation)-\(id)")
                            .modifier(OverlayPlacement(id: id, center: center, available: geo.size, target: CGSize(width: 44, height: 44),
                                                       placement: placement, editor: overlayEditor, sideRoom: sideRoom))
                        }
                    }
                    ForEach(model.controls.filter { !(facesTogether && $0.group == .faces) }) { control in
                        let target = hitRect(for: control, scale: scale)
                        let center = control.group == nil && model.overlayMenuAtTop ? CGPoint(x: width / 2 + pictureShift, y: 25)
                            : groupCenter([control], model: model, available: geo.size, scale: scale, room: sideRoom)
                        let placementID = Self.placementID(control)
                        let placement = layout.placement(id: placementID, landscape: model.wide)
                        let effectiveOpacity = overlayEditor == nil ? (placement.opacity ?? overlayOpacity ?? 1) : max(0.25, placement.opacity ?? 1)
                        Group {
                            if control.group == nil {
                                // MENU follows the opacity slider like every other control.
                                menuButton(control, target: target, scale: scale, outline: true, placement: placement)
                                    .opacity(effectiveOpacity)
                            } else {
                                controlView(control, target: target, scale: scale, placement: placement)
                                    .opacity(effectiveOpacity)
                            }
                        }
                        .id(presentation)
                        .modifier(OverlayPlacement(id: placementID, center: center, available: geo.size, target: CGSize(width: target.width * scale, height: target.height * scale),
                                                   placement: placement, editor: overlayEditor, sideRoom: sideRoom))
                    }
                    ForEach(layout.customButtons) { custom in
                        let placement = layout.placement(id: custom.id, landscape: model.wide)
                        let shownLabel = (placement.label?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? custom.label
                        let buttonWidth: CGFloat = max(56, min(116, CGFloat(shownLabel.count) * 11 + 28))
                        let buttonSize = CGSize(width: buttonWidth, height: 48)
                        let defaultCenter = CGPoint(x: width / 2, y: height * (model.wide ? 0.62 : 0.68))
                        let effectiveOpacity = overlayEditor == nil ? (placement.opacity ?? overlayOpacity ?? 1) : max(0.25, placement.opacity ?? 1)
                        PadComboButton(input: input, buttons: custom.retroPads, name: shownLabel) { pressed in
                            CustomOverlayCap(label: shownLabel, size: buttonSize, pressed: pressed, tint: glassTint(for: custom.id),
                                             corners: placement.roundedCorners, cornerRadius: placement.cornerRadius)
                        }
                        .opacity(effectiveOpacity)
                        .accessibilityIdentifier("skin.custom." + custom.id)
                        .id("\(presentation)-\(custom.id)")
                        .modifier(OverlayPlacement(id: custom.id, center: defaultCenter, available: geo.size,
                                                   target: buttonSize, placement: placement, editor: overlayEditor, sideRoom: sideRoom))
                    }
                } else {
                    ForEach(PadGroup.allCases, id: \.self) { group in
                    // From the bled housing: on a portrait Switch the Joy-Con controls spread with the Joy-Con art.
                    let controls = shell.controls.filter { $0.group == group }
                    if !controls.isEmpty {
                        controlGroup(controls, scale: scale)
                            .id(presentation)
                            .modifier(MovablePadGroup(group: group, layout: layout, landscape: model.wide, editor: editor))
                            .position(groupCenter(controls, model: model, available: geo.size, scale: scale))
                    }
                    }
                    if let button = shell.controls.first(where: { $0.group == nil }) {
                        let target = hitRect(for: button, scale: scale)
                        menuButton(button, target: target, scale: scale, outline: false)
                            .position(x: target.midX * scale, y: target.midY * scale)
                    }
                    if model.quickBar != nil || !model.sideQuickSlots.isEmpty {
                        let slots = model.quickBar.map { ConsoleShellArtwork.quickSlots(model.quickActions.count, in: $0) } ?? model.sideQuickSlots
                        ForEach(Array(zip(model.quickActions, slots).enumerated()), id: \.offset) { _, item in
                            if item.0 != .none {
                                Button { onQuickAction(item.0) } label: { Color.clear }
                                    .buttonStyle(QuickActionPress())
                                    .frame(width: item.1.width * scale, height: max(40, item.1.height * scale))
                                    .position(x: item.1.midX * scale, y: item.1.midY * scale)
                                    .accessibilityLabel(item.0.name)
                                    .accessibilityIdentifier("skin.quick." + item.0.rawValue)
                            }
                        }
                    }
                }
            }
            .frame(width: width, height: height)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }

    private func menuButton(_ control: ConsoleSkinLayout.Control, target: CGRect, scale: CGFloat, outline: Bool, placement: TouchLayout.Placement? = nil) -> some View {
        Button(action: menu) { Color.clear }
            .buttonStyle(ShellMenuButton(control: control, system: system, style: style, target: target, scale: scale, outline: outline, tint: glassTint(for: control.id),
                                         wideAdvance: wideAdvance, labelOverride: placement?.label, corners: placement?.roundedCorners, cornerRadius: placement?.cornerRadius))
            .accessibilityLabel("Game menu")
            .accessibilityIdentifier("skin.menu")
    }

    private func hitRect(for control: ConsoleSkinLayout.Control, scale: CGFloat) -> CGRect {
        let rect = control.frame
        let minimum = 44 / scale
        let target = rect.insetBy(dx: -max(0, (minimum - rect.width) / 2), dy: -max(0, (minimum - rect.height) / 2))
        if case .face = control.part, style.labelsOutside {
            return target.union(rect.insetBy(dx: 0, dy: -20))
        }
        if case .key(let key) = control.part, system == .n64 || system == .gamecube, key.pad == .start {
            // Room for the START label printed under the button.
            return target.union(rect.insetBy(dx: -6, dy: -16))
        }
        return target
    }

    private func groupBounds(_ controls: [ConsoleSkinLayout.Control], scale: CGFloat) -> CGRect {
        // The Genesis face buttons sit on a raised pod drawn round them, so their group needs room for it.
        // The Super NES plate reaches further still.
        let margin: CGFloat = controls.first?.group == .faces ? (system == .snes ? -22 : (system == .genesis ? -16 : (system == .nes ? -10 : -5))) : -5
        return controls.reduce(CGRect.null) { $0.union(hitRect(for: $1, scale: scale)) }.insetBy(dx: margin, dy: margin)
    }

    /// `room`: the side strips the safe area leaves out. Upright, the overlay's controls start out in them (the right-hand
    /// buttons beside the Duo cover screen's camera), the way the picture above them fills the whole width.
    private func groupCenter(_ controls: [ConsoleSkinLayout.Control], model: ConsoleSkinLayout, available: CGSize, scale: CGFloat,
                             room: (leading: CGFloat, trailing: CGFloat) = (0, 0)) -> CGPoint {
        let bounds = groupBounds(controls, scale: scale)
        var p = CGPoint(x: bounds.midX * scale, y: bounds.midY * scale)
        if overlayOpacity != nil {
            let extra = available.width - model.size.width * scale
            let left = bounds.midX < model.size.width * 0.42, right = bounds.midX > model.size.width * 0.58
            p.x += left ? 0 : (right ? extra : extra / 2)
            if !model.wide { p.x += left ? -room.leading : (right ? room.trailing : (room.trailing - room.leading) / 2) }
            // In landscape the shoulder buttons, and anything placed along the very top (the N64's START), stay at the
            // top edge; in portrait every control sits in the block at the bottom, under the picture.
            let shoulder = controls.first?.group == .leftShoulders || controls.first?.group == .rightShoulders
            if !model.wide || (!shoulder && bounds.midY > 40) {
                p.y += available.height - model.size.height * scale
            }
            // Room for the shortcuts under the shoulder buttons.
            if let first = controls.first, model.overlayLowered(first) {
                let lift = (available.height - model.size.height * scale) / scale
                p.y += model.overlayPush(left: bounds.midX < model.size.width / 2, shift: lift, quickCount: quickActions.count) * scale
            }
        }
        return p
    }

    private func controlGroup(_ controls: [ConsoleSkinLayout.Control], scale: CGFloat) -> some View {
        let bounds = groupBounds(controls, scale: scale)
        return ZStack(alignment: .topLeading) {
            if (overlayOpacity == nil || consoleOverlay) && !wideAdvance && controls.first?.group == .faces {
                Canvas { context, _ in
                    var c = context
                    c.scaleBy(x: scale, y: scale)
                    c.translateBy(x: -bounds.minX, y: -bounds.minY)
                    ConsoleControlArtwork.faceRecess(controls, system: system, style: style, in: c)
                }
                .allowsHitTesting(false)
            }
            ForEach(controls) { control in
                let rect = hitRect(for: control, scale: scale)
                controlView(control, target: rect, scale: scale)
                    .position(x: (rect.midX - bounds.minX) * scale, y: (rect.midY - bounds.minY) * scale)
            }
        }
        .frame(width: bounds.width * scale, height: bounds.height * scale)
    }

    @ViewBuilder
    private func controlView(_ control: ConsoleSkinLayout.Control, target: CGRect, scale: CGFloat, placement: TouchLayout.Placement? = nil) -> some View {
        switch control.part {
        case .dpad:
            SkinDPad(input: input, color: style.dpad, segmented: [.ps1, .ps2, .psp].contains(system), outline: overlayOpacity != nil && !consoleOverlay,
                     well: !wideAdvance && !consoleOverlay && ![.gb, .gbc, .nes, .nds, .n3ds, .wii, .wiiu, .nintendoSwitch].contains(system),
                     crystal: style.translucentResin, disc: system == .genesis, engraved: system == .gbc || system == .n64 || system == .snes, framed: system == .nes,
                     ridged: system == .gb, lined: [.nds, .n3ds, .wii, .wiiu].contains(system), rounded: system == .wii || system == .wiiu, paleLines: system == .n3ds,
                     cube: system == .gamecube, hollowArrows: system == .psp, joyCon: system == .nintendoSwitch, tint: glassTint(for: control.id),
                     housing: style.translucentResin ? style.shell?.last : nil)
                .frame(width: control.frame.width * scale, height: control.frame.height * scale)
        case .stick(let index):
            let color = index == 1 && system == .gamecube ? Color(hex: 0xE5B334) : style.stick
            ZStack {
                // An RGB finish lights a ring round the stick (not over a full-screen picture).
                if style.rgbLights && stickLights && overlayOpacity == nil {
                    RGBStickLights(size: control.frame.width * scale, offset: Double(index) * 0.5)
                }
                SkinStick(input: input, index: index, color: color, size: control.frame.width * scale, hardwareSystem: system,
                          outline: overlayOpacity != nil && !consoleOverlay, tint: glassTint(for: control.id))
            }
        case .face(let face):
            digital(face.pad, control: control, target: target, scale: scale, placement: placement)
        case .key(let key) where key.label == PadSpec.Key.swapScreens:
            Button { onSwapScreens?() } label: {
                ShellCap(control: control, system: system, style: style, target: target, scale: scale, pressed: false,
                         outline: overlayOpacity != nil && !consoleOverlay, tint: glassTint(for: control.id), wideAdvance: wideAdvance)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Swap TV and GamePad screens")
            .accessibilityIdentifier("skin.key.swap")
        case .key(let key):
            digital(key.pad, control: control, target: target, scale: scale, placement: placement)
        case .menu:
            EmptyView()
        case .nub(let index):
            SkinStickNub(input: input, index: index, size: control.frame.width * scale, tint: glassTint(for: Self.placementID(control)))
                .accessibilityIdentifier("skin.nub.\(index)")
        }
    }

    @ViewBuilder
    private func digital(_ button: RetroPad?, control: ConsoleSkinLayout.Control, target: CGRect, scale: CGFloat, placement: TouchLayout.Placement? = nil) -> some View {
        if let button {
            PadButton(input: input, button: button, name: placement?.label ?? control.id) { pressed in
                ShellCap(control: control, system: system, style: style, target: target, scale: scale, pressed: pressed,
                         outline: overlayOpacity != nil && !consoleOverlay, tint: glassTint(for: control.id), wideAdvance: wideAdvance,
                         labelOverride: placement?.label, corners: placement?.roundedCorners, cornerRadius: placement?.cornerRadius,
                         overPicture: consoleOverlay)
                    .equatable()
            }
            .accessibilityIdentifier("skin.key." + control.id)
        }
    }
}

/// The housing is the most expensive drawing on screen, so it redraws only when what it shows changes,
/// not every time the player view updates around it.
private struct ShellBackdrop: View, Equatable {
    let model: ConsoleSkinLayout
    let style: PadStyle
    let scale: CGFloat
    var gapsOnly = false

    static func == (a: Self, b: Self) -> Bool {
        a.gapsOnly == b.gapsOnly && a.style == b.style && a.scale == b.scale && a.model.system == b.model.system && a.model.presentation == b.model.presentation
            && a.model.size == b.model.size && a.model.window == b.model.window && a.model.screens == b.model.screens && a.model.bleed == b.model.bleed
            && a.model.quickActions == b.model.quickActions
    }

    var body: some View {
        Canvas { context, _ in
            var c = context
            c.scaleBy(x: scale, y: scale)
            c.translateBy(x: model.bleed?.leading ?? 0, y: model.bleed?.top ?? 0)
            if gapsOnly {
                guard let gaps = ConsoleShellArtwork.screenGaps(model) else { return }
                c.clip(to: gaps)
            }
            ConsoleShellArtwork.draw(in: c, layout: model, style: style)
        }
        .allowsHitTesting(false)
    }
}

/// A shortcut over the picture in the full-screen overlay.
private struct OverlayQuickButton: ButtonStyle {
    let action: QuickAction
    let tint: Color?
    func makeBody(configuration: Configuration) -> some View {
        Canvas { context, size in
            ConsoleControlArtwork.quickGlass(action, center: CGPoint(x: size.width / 2, y: size.height / 2), pressed: configuration.isPressed, tint: tint, context)
        }
        .contentShape(Circle())
        .onChange(of: configuration.isPressed) { _, pressed in
            if pressed { PadHaptics.press() } else { PadHaptics.release() }
        }
    }
}

/// A shortcut in the bezel lights up under the finger.
private struct QuickActionPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .background(Circle().fill(.white.opacity(configuration.isPressed ? 0.22 : 0)).frame(width: 34, height: 34))
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { PadHaptics.press() } else { PadHaptics.release() }
            }
    }
}

private struct ShellCap: View, Equatable {
    let control: ConsoleSkinLayout.Control
    let system: GameSystem
    let style: PadStyle
    let target: CGRect
    let scale: CGFloat
    let pressed: Bool
    let outline: Bool
    var tint: Color?
    let wideAdvance: Bool
    var labelOverride: String? = nil
    var corners: TouchLayout.CornerMask? = nil
    var cornerRadius: CGFloat? = nil
    /// The console's own artwork drawn over the game picture (the overlay's console look).
    var overPicture = false

    static func == (a: Self, b: Self) -> Bool {
        a.overPicture == b.overPicture && a.control.id == b.control.id && a.control.frame == b.control.frame && a.system == b.system && a.style == b.style
            && a.target == b.target && a.scale == b.scale && a.pressed == b.pressed && a.outline == b.outline && a.tint == b.tint && a.wideAdvance == b.wideAdvance
            && a.labelOverride == b.labelOverride && a.corners == b.corners && a.cornerRadius == b.cornerRadius
    }

    /// Room round the touch area for printed names (HOME, MENU) and shadows, which may fall outside it.
    private static let bleed: CGFloat = 18

    var body: some View {
        let bleed = Self.bleed
        Canvas { context, _ in
            var c = context
            c.scaleBy(x: scale, y: scale)
            c.translateBy(x: bleed, y: bleed)
            let rect = control.frame.offsetBy(dx: -target.minX, dy: -target.minY)
            if outline {
                ConsoleControlArtwork.overlayCap(control, rect: rect, in: c, pressed: pressed, tint: tint,
                                                 labelOverride: labelOverride, corners: corners, cornerRadius: cornerRadius, system: system)
            } else {
                ConsoleControlArtwork.draw(control, rect: rect, system: system, style: style, in: c, pressed: pressed, wideAdvance: wideAdvance,
                                           overlay: overPicture)
            }
        }
        // Drawn larger than the touch area, which keeps its size: the overflow only shows, it never takes touches.
        .frame(width: (target.width + bleed * 2) * scale, height: (target.height + bleed * 2) * scale)
        .allowsHitTesting(false)
        .padding(-bleed * scale)
        .contentShape(Rectangle())
    }
}

private struct CustomOverlayCap: View {
    let label: String
    let size: CGSize
    let pressed: Bool
    var tint: Color?
    var corners: TouchLayout.CornerMask?
    var cornerRadius: CGFloat?

    var body: some View {
        Canvas { context, canvasSize in
            let rect = CGRect(origin: .zero, size: canvasSize)
            ConsoleControlArtwork.customOverlayButton(label: label, rect: rect, in: context, pressed: pressed,
                                                      tint: tint, corners: corners, cornerRadius: cornerRadius)
        }
        .frame(width: size.width, height: size.height)
    }
}

private struct ShellMenuButton: ButtonStyle {
    let control: ConsoleSkinLayout.Control
    let system: GameSystem
    let style: PadStyle
    let target: CGRect
    let scale: CGFloat
    let outline: Bool
    var tint: Color?
    let wideAdvance: Bool
    var labelOverride: String? = nil
    var corners: TouchLayout.CornerMask? = nil
    var cornerRadius: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        ShellCap(control: control, system: system, style: style, target: target, scale: scale, pressed: configuration.isPressed, outline: outline, tint: tint,
                 wideAdvance: wideAdvance, labelOverride: labelOverride, corners: corners, cornerRadius: cornerRadius)
            .contentShape(Rectangle())
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { PadHaptics.press() } else { PadHaptics.release() }
            }
    }
}

/// The picker uses the same molds, caps and coordinates as the player.
struct ConsoleSkinPreview: View {
    let system: GameSystem
    let style: PadStyle
    let presentation: ConsoleSkinLayout.Presentation
    var displayAspect: CGFloat?
    /// The screen the preview stands for; the housing stretches to fill it as it does in play.
    var fill: CGSize?
    var quickActions: [QuickAction] = []
    var wiiController = WiiController.nunchuk

    /// Game pictures for the review sheet, by system (a DS picture holds both screens, top above bottom). The app
    /// leaves this empty and shows an original pixel landscape.
    @MainActor static var samples: [GameSystem: CGImage] = [:]

    /// The full-screen overlay's controls as drawn artwork (the live ones are touch surfaces), for the review sheet.
    static func drawOverlay(_ layout: ConsoleSkinLayout, system: GameSystem, style: PadStyle, look: OverlayLook, tint: Color?,
                            quickActions: [QuickAction] = [], shift: CGFloat = 0, screenTop: CGFloat = 0, in base: GraphicsContext) {
        // As in play, everything below the shoulder buttons sits `shift` lower in landscape.
        for (action, spot) in zip(quickActions, layout.overlayQuickSpots(quickActions.count, shift: shift)) where action != .none {
            ConsoleControlArtwork.quickGlass(action, center: spot, tint: look == .tinted ? tint : nil, base)
        }
        var lowered = base
        lowered.translateBy(x: 0, y: shift)
        func pushed(_ control: ConsoleSkinLayout.Control) -> GraphicsContext {
            if control.frame.midY < 40 { return base }
            guard layout.overlayLowered(control) else { return lowered }
            var c = lowered
            c.translateBy(x: 0, y: layout.overlayPush(left: control.frame.midX < layout.size.width / 2, shift: shift, quickCount: quickActions.count))
            return c
        }
        let style = look == .white ? style.whiteButtons(for: system) : style
        if look.usesConsoleButtons, let face = layout.controls.first(where: { $0.group == .faces }) {
            ConsoleControlArtwork.faceRecess(layout.controls.filter { $0.group == .faces }, system: system, style: style, in: pushed(face))
        }
        for control in layout.controls {
            if control.group == nil && layout.overlayMenuAtTop {
                // In play MENU sits at the top centre of the screen.
                let r = control.frame
                ConsoleControlArtwork.overlayCap(control, rect: CGRect(x: layout.size.width / 2 - r.width / 2, y: screenTop + 25 - r.height / 2, width: r.width, height: r.height), in: base, pressed: false,
                                                 tint: look == .tinted ? tint : nil, system: system)
                continue
            }
            let c = control.group == .leftShoulders || control.group == .rightShoulders ? base : pushed(control)
            let pressed = false
            if look.usesConsoleButtons && control.group != nil {
                ConsoleControlArtwork.draw(control, rect: control.frame, system: system, style: style, in: c, pressed: pressed, overlay: true)
                continue
            }
            let glassTint = look == .tinted ? tint : nil
            switch control.part {
            case .dpad: ConsoleControlArtwork.dpad(in: control.frame, color: .white, bits: 0, outline: true, tint: glassTint, c)
            case .stick: ConsoleControlArtwork.stick(in: control.frame, color: .white, system: system, offset: .zero, held: false, outline: true, tint: glassTint, c)
            case .nub: ConsoleControlArtwork.stickNub(in: control.frame, tint: glassTint, c)
            default: ConsoleControlArtwork.overlayCap(control, rect: control.frame, in: c, pressed: pressed, tint: glassTint, system: system)
            }
        }
    }

    /// A sample picture in `rect`: the whole frame, or for the DS one screen of it (0 top, 1 touch screen).
    static func drawSample(_ image: CGImage, screen: Int? = nil, in rect: CGRect, context: GraphicsContext) {
        var c = context
        c.clip(to: Path(rect))
        let picture = Image(decorative: image, scale: 1).interpolation(.none)
        if let screen {
            c.draw(picture, in: CGRect(x: rect.minX, y: rect.minY - CGFloat(screen) * rect.height, width: rect.width, height: rect.height * 2))
        } else {
            c.draw(picture, in: rect)
        }
    }

    var body: some View {
        let sample = Self.samples[system]
        return Canvas { context, size in
            let base = ConsoleSkinLayout(system: system, presentation: presentation, displayAspect: displayAspect, fill: fill, quickActions: quickActions,
                                         wii: wiiController)
            let scale = base.scale(in: size)
            // As in play, the housing reaches the edges of the screen it stands for.
            let mx = (size.width / scale - base.size.width) / 2, my = (size.height / scale - base.size.height) / 2
            let layout = fill == nil ? base : base.bleeding(EdgeInsets(top: my, leading: mx, bottom: my, trailing: mx))
            var c = context
            c.translateBy(x: (size.width - layout.size.width * scale) / 2, y: (size.height - layout.size.height * scale) / 2)
            c.scaleBy(x: scale, y: scale)
            ConsoleShellArtwork.draw(in: c, layout: layout, style: style)
            if let window = layout.window {
                if let sample, system == .nds, layout.screens.count == 2 {
                    Self.drawSample(sample, screen: 0, in: layout.screens[0].insetBy(dx: 1, dy: 1), context: c)
                    Self.drawSample(sample, screen: 1, in: layout.screens[1].insetBy(dx: 1, dy: 1), context: c)
                } else if let sample, system == .nds, presentation == .keyboard {
                    Self.drawSample(sample, screen: 1, in: window, context: c)
                } else if let sample, system != .nds {
                    Self.drawSample(sample, in: window, context: c)
                } else if layout.screens.count == 2 {
                    Self.testPicture(in: layout.screens[0].insetBy(dx: 1, dy: 1), context: c, monochrome: false)
                    Self.testPicture(in: layout.screens[1].insetBy(dx: 1, dy: 1), context: c, monochrome: system != .wiiu)
                } else { Self.testPicture(in: window, context: c, monochrome: system == .gb) }
            }
            let wideAdvance = layout.wide && system == .gba
            if !wideAdvance { ConsoleControlArtwork.faceRecess(layout.controls.filter { $0.group == .faces }, system: system, style: style, in: c) }
            for control in layout.controls {
                ConsoleControlArtwork.draw(control, rect: control.frame, system: system, style: style, in: c, wideAdvance: wideAdvance)
            }
        }
        .accessibilityHidden(true)
    }

    /// An original four-colour pixel landscape makes the display opening visible in the picker.
    private static func testPicture(in rect: CGRect, context: GraphicsContext, monochrome: Bool) {
        let palette: [Color] = (monochrome ? [0xB2BF82, 0x91A568, 0x5D794F, 0x354B40] :
            [0xC6E3DB, 0x8DBCB6, 0x558988, 0x345B66]).map { Color(hex: $0) }
        var c = context
        c.clip(to: Path(rect))
        c.fill(Path(rect), with: .color(palette[0]))
        let pixel = rect.width / 100
        func block(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: Color) {
            c.fill(Path(CGRect(x: rect.minX + CGFloat(x) * pixel, y: rect.minY + CGFloat(y) * pixel,
                               width: CGFloat(w) * pixel, height: CGFloat(h) * pixel)), with: .color(color))
        }
        let rows = Int(ceil(rect.height / pixel))
        let sun = Int(Double(rows) * 0.24)
        for (i, span) in [6, 10, 12, 12, 10, 6].enumerated() { block(73 - span / 2, sun + i * 2, span, 2, .white.opacity(0.65)) }
        for x in stride(from: 0, to: 100, by: 2) {
            let ridge = CGFloat(abs((x + 9) % 54 - 27)) * 0.78 + CGFloat(abs((x + 7) % 16 - 8)) * 0.4
            let shore = CGFloat(abs((x + 6) % 76 - 38)) * 0.29
            let distant = Int(CGFloat(rows) * 0.66 - ridge)
            let near = Int(CGFloat(rows) * 0.80 - shore)
            block(x, distant, 2, rows - distant, palette[1])
            block(x, near, 2, rows - near, palette[2])
            let front = Int(CGFloat(rows) * 0.90) + (x / 3) % 4
            block(x, front, 2, rows - front, palette[3])
        }
    }
}

/// Shared by the libretro, WebKit PS2 and native Wii U players.
struct BuiltInPlayArea<Screen: View>: View {
    let size: CGSize
    let system: GameSystem
    let style: PadStyle
    let input: GameInput
    let showsPad: Bool
    var displayAspect: CGFloat?
    var dsTouchScreenOnly = false
    var overlayOpacity: Double?
    var overlayLook: OverlayLook = .clear
    var overlayTint: Color?
    var layout = TouchLayout()
    var editor: PadLayoutEditor?
    /// The Wii U GamePad screen, when the skin shows it beside the TV picture.
    var secondScreen: AnyView?
    var quickActions: [QuickAction] = []
    var onQuickAction: (QuickAction) -> Void = { _ in }
    var onSwapScreens: (() -> Void)?
    /// The half-open iPhone Duo: the picture above the fold, the controls below it (both in this view's coordinates).
    var hinge: (screen: CGRect, controls: CGRect)?
    let menu: () -> Void
    @ViewBuilder let screen: (CGSize) -> Screen

    var body: some View {
        let wide = size.width > size.height
        if !showsPad {
            screen(size)
        } else if let hinge, overlayOpacity == nil, style.usesButtonColors {
            ZStack {
                screen(hinge.screen.size)
                    .frame(width: hinge.screen.width, height: hinge.screen.height)
                    .position(x: hinge.screen.midX, y: hinge.screen.midY)
                ConsoleSkinView(system: system, style: style, input: input, presentation: .controls,
                                layout: layout, editor: editor, quickActions: quickActions, onQuickAction: onQuickAction,
                                menu: menu) { _ in EmptyView() }
                    .frame(width: hinge.controls.width, height: hinge.controls.height)
                    .position(x: hinge.controls.midX, y: hinge.controls.midY)
            }
            .frame(width: size.width, height: size.height)
        } else if style.usesButtonColors || overlayOpacity != nil {
            // On a squarer portrait screen (the open iPhone Duo, an iPad) the picture takes the top and the
            // controller sits below it.
            let pad = overlayOpacity == nil && ConsoleSkinLayout.usesPad(system, in: size)
            // The overlay's White look: the console's own buttons in white.
            ConsoleSkinView(system: system, style: overlayOpacity != nil && overlayLook == .white ? style.whiteButtons(for: system) : style, input: input,
                            presentation: wide ? .landscape : (pad ? .pad : .portrait),
                            displayAspect: displayAspect, dsTouchScreenOnly: dsTouchScreenOnly, overlayOpacity: overlayOpacity, overlayLook: overlayLook, overlayTint: overlayTint,
                            layout: layout, editor: editor, secondScreen: secondScreen, quickActions: quickActions, onQuickAction: onQuickAction,
                            onSwapScreens: onSwapScreens, menu: menu, screen: screen)
        } else if wide {
            ZStack {
                screen(size)
                SkinnedPad(input: input, style: style, system: system, compact: true, layout: layout, editor: editor)
                    .padding(.horizontal, 18).padding(.bottom, 10)
            }
        } else {
            let viewport = CGSize(width: size.width, height: size.height * 0.46)
            VStack(spacing: 0) {
                screen(viewport).frame(width: viewport.width, height: viewport.height)
                SkinnedPad(input: input, style: style, system: system, compact: false, layout: layout, editor: editor)
                    .padding(.horizontal, 18).padding(.vertical, 12)
            }
        }
    }
}

extension EnvironmentValues {
    /// How far the overlay's game picture can move up (negative) and down without leaving the safe area.
    @Entry var overlayScreenTravel: ClosedRange<CGFloat> = 0...0
}
