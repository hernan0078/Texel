import SwiftUI

struct OverlayControlEditor {
    let selection: Binding<String?>
    let movesControls: Bool
    let change: (String, TouchLayout.Placement) -> Void
    let openOptions: (String) -> Void
}

struct OverlayPlacement: ViewModifier {
    let id: String
    let center: CGPoint
    let available: CGSize
    let target: CGSize
    let placement: TouchLayout.Placement
    let editor: OverlayControlEditor?
    /// Room past the safe area's left and right edges a control may be dragged into: the iPhone Duo's cover screen
    /// reserves a whole 84-point strip for a camera that sits in one corner of it.
    var sideRoom: (leading: CGFloat, trailing: CGFloat) = (0, 0)
    @State private var start: TouchLayout.Placement?
    @State private var pinchStartScale: CGFloat?
    @State private var wasSelectedAtTouchDown = false

    private func clamped(_ p: TouchLayout.Placement) -> TouchLayout.Placement {
        var result = p
        let halfWidth = min(available.width / 2, target.width * p.scale / 2)
        let halfHeight = min(available.height / 2, target.height * p.scale / 2)
        result.dx = min(max(center.x + p.dx, halfWidth - sideRoom.leading), available.width + sideRoom.trailing - halfWidth) - center.x
        result.dy = min(max(center.y + p.dy, halfHeight), available.height - halfHeight) - center.y
        return result
    }

    func body(content: Content) -> some View {
        let p = clamped(placement)
        content
            .allowsHitTesting(editor == nil)
            .overlay {
                if let editor {
                    let selected = editor.selection.wrappedValue == id
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(selected ? Theme.v : .white.opacity(0.50), style: StrokeStyle(lineWidth: selected ? 2.2 : 1, dash: p.locked ? [] : [4, 3]))
                        .overlay(alignment: .topTrailing) {
                            if p.locked {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(3)
                                    .background(Theme.graphite.opacity(0.85), in: Circle())
                                    .offset(x: 4, y: -4)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                                .onChanged { value in
                                    if start == nil {
                                        wasSelectedAtTouchDown = editor.selection.wrappedValue == id
                                        editor.selection.wrappedValue = id
                                        start = p
                                    }
                                    guard !p.locked, let origin = start else { return }
                                    var moved = origin
                                    moved.dx += value.translation.width
                                    moved.dy += value.translation.height
                                    editor.change(id, clamped(moved))
                                }
                                .onEnded { value in
                                    let movedDistance = hypot(value.translation.width, value.translation.height)
                                    let reopen = wasSelectedAtTouchDown && movedDistance < 6
                                    start = nil
                                    wasSelectedAtTouchDown = false
                                    if reopen { editor.openOptions(id) }
                                }
                        )
                        .simultaneousGesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    guard editor.selection.wrappedValue == id, !p.locked else { return }
                                    let base = pinchStartScale ?? p.scale
                                    pinchStartScale = base
                                    var updated = p
                                    updated.scale = min(2.0, max(0.5, base * value.magnification))
                                    editor.change(id, clamped(updated))
                                }
                                .onEnded { _ in pinchStartScale = nil }
                        )
                        .accessibilityLabel(String(format: (p.locked ? "Locked %@" : "Move %@").localized, id))
                        .accessibilityIdentifier("overlay.control." + id)
                }
            }
            .allowsHitTesting(editor?.movesControls ?? true)
            .opacity(editor?.movesControls == false ? 0.35 : 1)
            .scaleEffect(p.scale)
            .position(x: center.x + p.dx, y: center.y + p.dy)
    }
}

struct InGameControls: ViewModifier {
    let game: Game
    @Binding var presented: Bool
    var supportsImports = true
    @Environment(SkinStore.self) private var skins
    @Environment(ProStore.self) private var pro
    @AppStorage(PadHaptics.preference) private var haptics = true
    @AppStorage(RGBStickLights.preference) private var stickLights = true
    @State private var editing = false
    @State private var editAfterDismiss = false
    @State private var showPaywall = false

    func body(content: Content) -> some View {
        content
            #if DEBUG
            // Test hook: `-openOverlayEditor` opens Move overlay buttons a few seconds after the game starts.
            .onAppear {
                if ProcessInfo.processInfo.arguments.contains("-openOverlayEditor") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { editing = true }
                }
            }
            #endif
            .sheet(isPresented: $presented, onDismiss: {
                if editAfterDismiss { editAfterDismiss = false; editing = true }
            }) { Group {
                NavigationStack {
                    AdaptiveForm {
                        Section(game.system.name) {
                            Picker("Display", selection: Binding(get: { skins.display(for: game.system) }, set: { skins.setDisplay($0, for: game.system) })) {
                                Text("Console skin").tag(ControllerDisplay.skin)
                                Text("Full-screen overlay").tag(ControllerDisplay.overlay)
                            }
                            .pickerStyle(.segmented)
                            if skins.display(for: game.system) == .overlay {
                                Picker("Buttons", selection: Binding(get: { skins.overlayLook(for: game.system) }, set: { skins.setOverlayLook($0, for: game.system) })) {
                                    ForEach(OverlayLook.allCases) { look in Text(look.name.localized).tag(look) }
                                }
                                .pickerStyle(.segmented)
                                .accessibilityIdentifier("overlay.look")
                                if skins.overlayLook(for: game.system) == .tinted {
                                    ColorPicker("Tint", selection: Binding(get: { skins.overlayTint(for: game.system) },
                                                                           set: { skins.setOverlayTint($0, for: game.system) }), supportsOpacity: false)
                                }
                                SliderRow(title: "Button opacity",
                                          value: Binding(get: { skins.opacity(for: game.system) }, set: { skins.setOpacity($0, for: game.system) }),
                                          range: 0.1...1)
                                Button {
                                    editAfterDismiss = true
                                    presented = false
                                } label: {
                                    Label(game.system == .nds ? "Move screens and buttons" : "Move overlay buttons", systemImage: "hand.draw")
                                }
                                .accessibilityIdentifier("overlay.editButtons")
                            } else {
                                Picker("Skin", selection: Binding(get: { skins.selection(for: game.system) }, set: select)) {
                                    ForEach(PadStyle.choices(for: game.system)) { style in
                                        Text(style.name.localized + (style.isPro && !pro.isPro ? " · Pro" : "")).tag("builtin:" + style.id)
                                    }
                                    if supportsImports {
                                        ForEach(skins.skins(for: game.system)) { skin in Text(skin.name).tag("import:" + skin.id) }
                                    }
                                }
                                // RGB finishes light a ring of colour round the sticks; players can turn it off.
                                if PadStyle.choices(for: game.system).first(where: { "builtin:" + $0.id == skins.selection(for: game.system) })?.rgbLights == true {
                                    Toggle("Stick lights", isOn: $stickLights)
                                        .accessibilityIdentifier("skin.stickLights")
                                }
                            }
                            if game.system == .nds || game.system == .n3ds { DualScreenPicker(system: game.system) }
                        }
                        Section {
                            Toggle("Touch control haptics", isOn: $haptics)
                        }
                    } trailing: {
                        do {
                            Section {
                                Toggle("Shortcuts under the screen", isOn: Binding(get: { skins.showsQuickActions }, set: { skins.setShowsQuickActions($0) }))
                                    .accessibilityIdentifier("quick.toggle")
                                if skins.showsQuickActions {
                                    ForEach(0..<4, id: \.self) { index in
                                        Picker("Button \(index + 1)", selection: Binding(get: { skins.quickActions[index] },
                                                                                          set: { skins.setQuickAction($0, at: index) })) {
                                            ForEach(QuickAction.allCases) { action in
                                                Label(action.name.localized, systemImage: action.symbol.isEmpty ? "circle.dashed" : action.symbol).tag(action)
                                            }
                                        }
                                    }
                                }
                            } header: {
                                // Every column starts with a header, so the two columns' cards line up.
                                Text("Shortcuts")
                            } footer: {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Built-in skins show these in the bezel under the game picture; the full-screen overlay floats them over it, and Move overlay buttons places and sizes each one.")
                                    if !game.supportsStateShortcuts {
                                        Text(String(format: "%@ games can't rewind, save states or run faster, so only the Touch controls and Game menu shortcuts appear in them.".localized, game.system.name))
                                    }
                                }
                            }
                        }
                    }
                    .navigationTitle("Touch controls")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { presented = false } }
                }
                .sheet(isPresented: $showPaywall) { PaywallView(highlight: .skins).texelEnvironment() }
            }.texelEnvironment() }
            .fullScreenCover(isPresented: $editing) { Group { OverlayLayoutEditor(game: game) }.texelEnvironment() }
    }

    private func select(_ value: String) {
        if !pro.isPro, PadStyle.choices(for: game.system).contains(where: { $0.isPro && value == "builtin:" + $0.id }) {
            showPaywall = true
        } else {
            skins.select(value, for: game.system)
        }
    }
}

struct OverlayEditorTutorialStep: Identifiable, Equatable {
    let id: Int
    let symbol: String
    let title: String
    let detail: String

    static let all: [OverlayEditorTutorialStep] = [
        .init(id: 0, symbol: "hand.tap", title: "Select a button",
              detail: "Touch any button on the screen to select it, then drag it anywhere you like."),
        .init(id: 1, symbol: "arrow.up.left.and.arrow.down.right", title: "Pinch to resize",
              detail: "Pinch a selected button with two fingers to make it larger or smaller."),
        .init(id: 2, symbol: "slider.horizontal.3", title: "Button options",
              detail: "Touch a selected button again to change its size, opacity, letters, rounded corners, or lock it in place."),
        .init(id: 3, symbol: "rectangle.arrowtriangle.2.outward", title: "Resize the game picture",
              detail: "Pinch on the game picture area to grow or shrink the screen."),
        .init(id: 4, symbol: "plus.circle", title: "Add extra and combo buttons",
              detail: "Press the Add button (+) to place extra buttons or combinations like A+B right on the overlay."),
        .init(id: 5, symbol: "arrow.counterclockwise", title: "Restore defaults",
              detail: "Open the editor menu anytime to restore default button positions, sizes and screen scale."),
    ]
}

struct OverlayLayoutEditor: View {
    let game: Game
    @Environment(TouchLayoutStore.self) private var store
    @Environment(SkinStore.self) private var skins
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @AppStorage("overlayEditor.seenTutorial") private var seenTutorial = false
    @State private var draft = TouchLayout()
    @State private var selection: String?
    @State private var activeScreen: String?
    @State private var optionsControlID: String?
    @State private var showAddButton = false
    @State private var tutorialStep: Int?
    @State private var input = GameInput()

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            let editor = OverlayControlEditor(
                selection: $selection,
                movesControls: activeScreen == nil && tutorialStep == nil,
                change: { id, p in draft.set(p, id: id, landscape: wide) },
                openOptions: { id in optionsControlID = id }
            )
            ZStack {
                Color(hex: 0x161C29).ignoresSafeArea()
                ConsoleSkinView(system: game.system, style: skins.overlayLook(for: game.system) == .white ? PadStyle.original(for: game.system).whiteButtons(for: game.system)
                                    : .original(for: game.system), input: input, presentation: wide ? .landscape : .portrait,
                                overlayOpacity: skins.opacity(for: game.system), overlayLook: skins.overlayLook(for: game.system), overlayTint: skins.overlayTint(for: game.system),
                                layout: draft, overlayEditor: editor, quickActions: skins.quickActions(for: game),
                                menu: {}) { screenSize in
                    if game.system == .nds {
                        ScreenPlacementEditor(system: game.system, landscape: wide, activeScreen: activeScreen, draft: $draft)
                    } else {
                        gamePicturePreview(size: screenSize, wide: wide)
                    }
                }
                editorToolbar(wide: wide)
                    .position(x: geo.size.width / 2, y: geo.size.height * (wide ? 0.36 : 0.24))

                if let step = tutorialStep {
                    OverlayEditorTutorialCard(step: step, total: OverlayEditorTutorialStep.all.count) {
                        if step > 0 { tutorialStep = step - 1 }
                    } onNext: {
                        if step + 1 < OverlayEditorTutorialStep.all.count {
                            tutorialStep = step + 1
                        } else {
                            seenTutorial = true
                            tutorialStep = nil
                        }
                    } onSkip: {
                        seenTutorial = true
                        tutorialStep = nil
                    }
                }
            }
            .onChange(of: wide) { _, _ in selection = activeScreen }
            .sheet(isPresented: Binding(get: { optionsControlID != nil }, set: { if !$0 { optionsControlID = nil } })) { Group {
                if let controlID = optionsControlID {
                    OverlayButtonOptionsSheet(
                        controlID: controlID,
                        defaultTitle: title(controlID),
                        defaultOpacity: skins.opacity(for: game.system),
                        isCustomButton: draft.customButtons.contains { $0.id == controlID },
                        overallColor: skins.overlayLook(for: game.system) == .tinted ? skins.overlayTint(for: game.system) : nil,
                        consoleLook: skins.overlayLook(for: game.system).usesConsoleButtons,
                        color: Binding(get: { draft.color(id: controlID) }, set: { draft.setColor($0, id: controlID) }),
                        placement: Binding(
                            get: { draft.placement(id: controlID, landscape: wide) },
                            set: { draft.set($0, id: controlID, landscape: wide) }
                        ),
                        customLabel: Binding(
                            get: { draft.customButtons.first { $0.id == controlID }?.label ?? "" },
                            set: { newLabel in
                                if let idx = draft.customButtons.firstIndex(where: { $0.id == controlID }) {
                                    draft.customButtons[idx].label = newLabel
                                }
                            }
                        ),
                        quickAction: quickSlot(controlID).map { index in
                            Binding(get: { skins.quickActions[index] }, set: { skins.setQuickAction($0, at: index) })
                        },
                        onDelete: {
                            draft.removeCustomButton(id: controlID)
                            if selection == controlID { selection = nil }
                            optionsControlID = nil
                        }
                    )
                }
            }.texelEnvironment() }
            .sheet(isPresented: $showAddButton) { Group {
                OverlayAddButtonSheet(system: game.system) { button in
                    draft.addCustomButton(button)
                    selection = button.id
                    showAddButton = false
                }
            }.texelEnvironment() }
        }
        .onAppear {
            draft = store.layout(for: game, isPro: false, overlay: true)
            if game.system == .wii {
                // Edit the pad for the Wii controller this game is played with.
                input.wiiController = GamePreferences.read(game.id).wiiController
                    ?? WiiController.suggested(forGameID: GameIdentifier.serial(primary: library.fileURL(for: game), extras: [], system: .wii))
            }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-showOverlayTutorial") {
                tutorialStep = 0
                return
            }
            if ProcessInfo.processInfo.arguments.contains("-forceTouchPad") {
                return
            }
            #endif
            if !seenTutorial { tutorialStep = 0 }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }

    private func gamePicturePreview(size: CGSize, wide: Bool) -> some View {
        OverlayPicturePreview(size: size, wide: wide, draft: $draft)
    }

    private func editorToolbar(wide: Bool) -> some View {
        let selectedPlacement = selection.map { draft.placement(id: $0, landscape: wide) }
        let isLocked = selectedPlacement?.locked == true
        let canEditOptions = selection != nil && !DualScreenLayout.screenIDs.contains(selection ?? "")
        return VStack(spacing: 8) {
            if game.system == .nds {
                Picker("Move", selection: $activeScreen) {
                    Text("Controls").tag(nil as String?)
                    ForEach(DualScreenLayout.screenIDs, id: \.self) { id in
                        Text(title(id)).tag(Optional(id))
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .onChange(of: activeScreen) { _, id in selection = id }
            }
            HStack(spacing: 6) {
                if isLocked {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(Theme.v)
                }
                Text((selection.map(title) ?? "Touch a button to select").localized).font(.headline)
            }
            // The face buttons move as one set or one by one; the choice shows while one of them is selected.
            if let id = selection, id == Self.faceSetID || faceIDs(wide: wide).contains(id) {
                Picker("Face buttons", selection: Binding(
                    get: { draft.faceButtonsTogether ?? skins.overlayLook(for: game.system).usesConsoleButtons },
                    set: { together in
                        draft.faceButtonsTogether = together
                        selection = together ? Self.faceSetID : faceIDs(wide: wide).sorted().first
                    })) {
                    Text("Move together").tag(true)
                    Text("One by one").tag(false)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier("overlay.editor.faceGrouping")
            }
            HStack(spacing: 8) {
                Button { resize(-0.1, wide: wide) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(selection == nil || isLocked)
                    .accessibilityLabel("Smaller")
                Button { resize(0.1, wide: wide) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(selection == nil || isLocked)
                    .accessibilityLabel("Larger")
                Button("Reset") {
                    draft.resetDefaults(landscape: wide, removeCustomButtons: false)
                    selection = activeScreen
                }
                if canEditOptions, let id = selection {
                    Button { optionsControlID = id } label: { Label("Options", systemImage: "slider.horizontal.3") }
                        .accessibilityIdentifier("overlay.editor.options")
                }
                Button { showAddButton = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add button or combo")
                    .accessibilityIdentifier("overlay.editor.add")
                Menu {
                    Button {
                        draft.resetDefaults(landscape: wide, removeCustomButtons: false)
                        selection = activeScreen
                    } label: {
                        Label("Restore default positions & sizes", systemImage: "arrow.counterclockwise")
                    }
                    if !draft.customButtons.isEmpty {
                        Button(role: .destructive) {
                            draft.resetDefaults(landscape: wide, removeCustomButtons: true)
                            selection = activeScreen
                        } label: {
                            Label("Reset all & remove extra buttons", systemImage: "trash")
                        }
                    }
                    if !draft.colors.isEmpty {
                        Button {
                            draft.colors = [:]
                        } label: {
                            Label("Give every button the overall colour", systemImage: "paintpalette")
                        }
                    }
                    Divider()
                    Button { tutorialStep = 0 } label: {
                        Label("Guided tutorial", systemImage: "questionmark.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Editor menu")
                .accessibilityIdentifier("overlay.editor.menu")
            }
            // One colour for every button (the overlay's tint); a button's own colour, set in its options, wins.
            HStack(spacing: 10) {
                ColorPicker(selection: Binding(get: { skins.overlayTint(for: game.system) },
                                               set: { color in
                                                   skins.setOverlayTint(color, for: game.system)
                                                   skins.setOverlayLook(.tinted, for: game.system)
                                               }), supportsOpacity: false) {
                    Label("All buttons", systemImage: "paintpalette")
                }
                .fixedSize()
                .accessibilityIdentifier("overlay.editor.masterColor")
                if skins.overlayLook(for: game.system) == .tinted {
                    Button("No colour") { skins.setOverlayLook(.clear, for: game.system) }
                        .accessibilityIdentifier("overlay.editor.masterColor.clear")
                }
            }
            HStack(spacing: 10) {
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("overlay.editor.cancel")
                Button("Save") { store.save(draft, for: game, thisGameOnly: false, overlay: true); dismiss() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("overlay.editor.save")
            }
        }
        .buttonStyle(.bordered)
        .padding(10)
        .glassCard(cornerRadius: 16)
    }

    /// The placement id of the face buttons moved as one set.
    static let faceSetID = "Face buttons"

    /// The face buttons' own placement ids (A, B, X, Y…), for moving them one by one.
    private func faceIDs(wide: Bool) -> Set<String> {
        let model = ConsoleSkinLayout(system: game.system, presentation: wide ? .landscape : .controls, overlayControls: true,
                                      wii: input.wiiController)
        return Set(model.controls.filter { $0.group == .faces }.map(\.id))
    }

    private func title(_ id: String) -> String {
        switch id {
        case "screen.top": return "Top screen"
        case "screen.touch": return "Touch screen"
        default:
            if let slot = quickSlot(id) {
                let action = skins.quickActions[slot]
                return action == .none ? String(format: "Shortcut %lld (empty)".localized, slot + 1) : action.name
            }
            if let custom = draft.customButtons.first(where: { $0.id == id }) {
                return custom.label.isEmpty ? "Custom button" : custom.label
            }
            return id
        }
    }

    /// The shortcut slot a control id names ("quick.2" is the third), if it is one.
    private func quickSlot(_ id: String) -> Int? {
        guard id.hasPrefix("quick."), let index = Int(id.dropFirst(6)), (0..<4).contains(index) else { return nil }
        return index
    }

    private func resize(_ step: CGFloat, wide: Bool) {
        guard let selection else { return }
        var p = draft.placement(id: selection, landscape: wide)
        guard !p.locked else { return }
        // Screens may grow until they meet the edges of the device; buttons stay within a comfortable range.
        let screen = DualScreenLayout.screenIDs.contains(selection)
        p.scale = min(screen ? 3 : 2.0, max(screen ? 0.3 : 0.5, p.scale + step * (screen ? 2 : 1)))
        draft.set(p, id: selection, landscape: wide)
    }
}

/// The game picture in the overlay editor: pinch to resize it, drag to move it up or down. It never leaves the safe
/// area; `ConsoleSkinView` works out how far it can go.
private struct OverlayPicturePreview: View {
    let size: CGSize
    let wide: Bool
    @Binding var draft: TouchLayout
    @Environment(\.overlayScreenTravel) private var travel
    @State private var pinchStart: CGFloat?
    @State private var dragStart: CGFloat?

    var body: some View {
        let scalePercent = Int((draft.screenScale(landscape: wide) * 100).rounded())
        let offset = min(max(draft.screenOffset(landscape: wide), travel.lowerBound), travel.upperBound)
        let movable = travel.upperBound - travel.lowerBound > 1
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.black.opacity(0.62))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.white.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
            .overlay {
                VStack(spacing: 4) {
                    Image(systemName: movable ? "arrow.up.and.down.and.arrow.left.and.right" : "rectangle.arrowtriangle.2.outward")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Game picture · \(scalePercent)%")
                        .font(Theme.mono(12, weight: .semibold))
                    Text(movable ? "Pinch to resize · drag to move up or down" : "Pinch to resize")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .foregroundStyle(.white.opacity(0.75))
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        let base = pinchStart ?? draft.screenScale(landscape: wide)
                        pinchStart = base
                        draft.setScreenScale(base * value.magnification, landscape: wide)
                    }
                    .onEnded { _ in pinchStart = nil }
            )
            .simultaneousGesture(
                // Global space: the picture moves under the finger, so local translation would feed back on itself.
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { value in
                        guard pinchStart == nil else { return }
                        // Start from where the picture is drawn, so an old value past the limit doesn't stick.
                        let base = dragStart ?? offset
                        dragStart = base
                        let moved = min(max(base + value.translation.height, travel.lowerBound), travel.upperBound)
                        draft.setScreenOffset(moved, landscape: wide)
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Game picture, \(scalePercent) percent")
            .accessibilityHint(movable ? "Pinch to resize. Drag to move it up or down." : "Pinch to resize.")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? -20 : 20
                draft.setScreenOffset(min(max(offset + step, travel.lowerBound), travel.upperBound), landscape: wide)
            }
            .accessibilityIdentifier("overlay.picturePreview")
    }
}

private struct OverlayEditorTutorialCard: View {
    let step: Int
    let total: Int
    let onBack: () -> Void
    let onNext: () -> Void
    let onSkip: () -> Void

    var body: some View {
        let info = OverlayEditorTutorialStep.all[min(max(0, step), total - 1)]
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()
            VStack(spacing: 16) {
                HStack {
                    Text("Step \(step + 1) of \(total)")
                        .font(Theme.mono(12, weight: .semibold))
                        .foregroundStyle(Theme.v)
                    Spacer()
                    Button("Skip", action: onSkip)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("overlay.tutorial.skip")
                }
                Image(systemName: info.symbol)
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(Theme.brand)
                    .frame(height: 44)
                Text(info.title.localized)
                    .font(Theme.display(20))
                    .multilineTextAlignment(.center)
                Text(info.detail.localized)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ForEach(0..<total, id: \.self) { index in
                        Circle()
                            .fill(index == step ? Theme.v : .white.opacity(0.25))
                            .frame(width: 7, height: 7)
                    }
                }
                .padding(.top, 2)
                HStack(spacing: 12) {
                    if step > 0 {
                        Button("Back", action: onBack)
                            .buttonStyle(.bordered)
                    }
                    Button(step + 1 == total ? "Start editing" : "Next", action: onNext)
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.v)
                        .foregroundStyle(Theme.graphite)
                        .accessibilityIdentifier("overlay.tutorial.next")
                }
            }
            .padding(22)
            .frame(maxWidth: 340)
            .glassCard(cornerRadius: 24)
            .padding(24)
        }
    }
}

private struct OverlayButtonOptionsSheet: View {
    let controlID: String
    let defaultTitle: String
    let defaultOpacity: Double
    let isCustomButton: Bool
    /// The colour every button takes (the overlay's tint), or nil on the clear look.
    let overallColor: Color?
    /// The console look draws buttons in the console's own colours, so a chosen colour shows only on Clear and Tinted.
    let consoleLook: Bool
    /// This button's own colour, or nil to use the overall one.
    @Binding var color: Color?
    @Binding var placement: TouchLayout.Placement
    @Binding var customLabel: String
    /// For one of the overlay's shortcut slots: which shortcut it runs. Shortcuts have no label or shape of their own.
    var quickAction: Binding<QuickAction>? = nil
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var activeLabel: Binding<String> {
        Binding(
            get: {
                if let override = placement.label, !override.isEmpty { return override }
                return isCustomButton ? customLabel : ""
            },
            set: { value in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if isCustomButton {
                    customLabel = trimmed.isEmpty ? defaultTitle : trimmed
                    placement.label = trimmed.isEmpty ? nil : trimmed
                } else {
                    placement.label = trimmed.isEmpty ? nil : trimmed
                }
            }
        )
    }

    private var activeOpacity: Binding<Double> {
        Binding(
            get: { placement.opacity ?? defaultOpacity },
            set: { placement.opacity = min(1, max(0.1, $0)) }
        )
    }

    private var cornerMask: TouchLayout.CornerMask {
        placement.roundedCorners ?? .all
    }

    private var cornerRadius: Binding<CGFloat> {
        Binding(
            get: { placement.cornerRadius ?? 0.5 },
            set: { value in
                if placement.roundedCorners == nil { placement.roundedCorners = .all }
                placement.cornerRadius = min(0.5, max(0, value))
            }
        )
    }

    private func cornerBinding(_ corner: TouchLayout.CornerMask) -> Binding<Bool> {
        Binding(
            get: { cornerMask.contains(corner) },
            set: { enabled in
                var mask = placement.roundedCorners ?? .all
                if enabled { mask.insert(corner) } else { mask.remove(corner) }
                placement.roundedCorners = mask
                if placement.cornerRadius == nil { placement.cornerRadius = 0.35 }
            }
        )
    }

    var body: some View {
        NavigationStack {
            AdaptiveForm {
                if let quickAction {
                    Section {
                        Picker("Action", selection: quickAction) {
                            ForEach(QuickAction.allCases) { action in
                                Label(action.name.localized, systemImage: action.symbol.isEmpty ? "circle.dashed" : action.symbol).tag(action)
                            }
                        }
                        .accessibilityIdentifier("overlay.options.quickAction")
                    } header: {
                        Text("Shortcut")
                    } footer: {
                        Text("Nothing hides this button during play. The four shortcuts are shared by every console.")
                    }
                }
                Section("Position & size") {
                    Toggle("Lock button", isOn: $placement.locked)
                        .accessibilityIdentifier("overlay.options.lock")
                    SliderRow("Size", value: $placement.scale, in: 0.5...2.0)
                        .disabled(placement.locked)
                        .accessibilityIdentifier("overlay.options.size")
                }

                if quickAction == nil { appearanceSection }
            } trailing: {
                if quickAction != nil { appearanceSection }
                if quickAction == nil {
                    Section {
                        cornerEditor
                        SliderRow("Roundness", value: cornerRadius, in: 0...0.5,
                                  text: { "\(Int(($0 * 200).rounded()))%" })
                        if placement.roundedCorners != nil || placement.cornerRadius != nil {
                            Button("Reset button shape") {
                                placement.roundedCorners = nil
                                placement.cornerRadius = nil
                            }
                        }
                    } header: {
                        Text("Shape")
                    } footer: {
                        Text("Tap a corner to round it or make it square.")
                    }
                }

                if isCustomButton {
                    Section {
                        Button(role: .destructive, action: onDelete) {
                            Label("Delete button", systemImage: "trash")
                        }
                        .accessibilityIdentifier("overlay.options.delete")
                    }
                }
            }
            .navigationTitle(defaultTitle.localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var appearanceSection: some View {
        Section {
            if quickAction == nil {
                HStack {
                    Text("Label")
                    TextField(defaultTitle.localized, text: activeLabel)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("overlay.options.label")
                }
                if placement.label != nil && !isCustomButton {
                    Button("Reset label") { placement.label = nil }
                }
            }
            SliderRow(title: "Opacity", value: activeOpacity, range: 0.1...1.0)
                .accessibilityIdentifier("overlay.options.opacity")
            if placement.opacity != nil {
                Button("Use default overlay opacity") { placement.opacity = nil }
            }
            ColorPicker("Button colour", selection: Binding(get: { color ?? overallColor ?? .white },
                                                            set: { color = $0 }), supportsOpacity: false)
                .accessibilityIdentifier("overlay.options.color")
            if color != nil {
                Button("Use the overall colour") { color = nil }
                    .accessibilityIdentifier("overlay.options.color.reset")
            }
        } header: {
            Text("Appearance")
        } footer: {
            Text(consoleLook && quickAction == nil
                 ? "Button colours show with the Clear and Tinted looks. The Console and White looks keep their own colours."
                 : "Set one colour for every button with All buttons in the editor; a colour chosen here is for this button only.")
        }
    }

    /// The button's shape with a switch at each corner, instead of four full-width rows.
    private var cornerEditor: some View {
        let previewMask = placement.roundedCorners ?? .all
        let previewRadius = placement.cornerRadius ?? 0.5
        func corner(_ mask: TouchLayout.CornerMask, _ symbol: String, _ name: String, _ id: String) -> some View {
            Toggle(isOn: cornerBinding(mask)) {
                Image(systemName: symbol).font(.system(size: 13, weight: .bold)).frame(width: 22, height: 22)
            }
            .toggleStyle(.button)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Round the \(name.localized) corner")
            .accessibilityIdentifier("overlay.options.corner." + id)
        }
        return HStack(spacing: 14) {
            Spacer(minLength: 0)
            VStack(spacing: 18) {
                corner(.topLeading, "arrow.up.left", "top-left", "tl")
                corner(.bottomLeading, "arrow.down.left", "bottom-left", "bl")
            }
            UnevenRoundedRectangle(cornerRadii: previewMask.radii(for: 48 * previewRadius), style: .continuous)
                .fill(.white.opacity(0.16))
                .overlay {
                    UnevenRoundedRectangle(cornerRadii: previewMask.radii(for: 48 * previewRadius), style: .continuous)
                        .strokeBorder(.white.opacity(0.85), lineWidth: 1.5)
                }
                .overlay {
                    Text(activeLabel.wrappedValue.isEmpty ? defaultTitle : activeLabel.wrappedValue)
                        .font(Theme.display(14, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                }
                .frame(width: 96, height: 48)
                .opacity(activeOpacity.wrappedValue)
            VStack(spacing: 18) {
                corner(.topTrailing, "arrow.up.right", "top-right", "tr")
                corner(.bottomTrailing, "arrow.down.right", "bottom-right", "br")
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

private struct OverlayAddButtonSheet: View {
    let system: GameSystem
    let onAdd: (TouchLayout.CustomButton) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<RetroPad> = []
    @State private var customLabel = ""

    private struct ButtonChoice: Identifiable {
        let pad: RetroPad
        let title: String
        var id: UInt32 { pad.rawValue }
    }

    private var availableButtons: [ButtonChoice] {
        let spec = PadSpec.spec(for: system)
        var choices: [ButtonChoice] = []
        var seen = Set<RetroPad>()
        func add(_ pad: RetroPad?, _ title: String) {
            guard let pad, seen.insert(pad).inserted else { return }
            choices.append(ButtonChoice(pad: pad, title: title))
        }
        for face in spec.faces { add(face.pad, face.label) }
        for shoulder in spec.leftShoulders + spec.rightShoulders { add(shoulder.pad, shoulder.label) }
        for key in spec.keys { add(key.pad, key.label) }
        for dir: (RetroPad, String) in [(.up, "Up"), (.down, "Down"), (.left, "Left"), (.right, "Right")] {
            add(dir.0, dir.1)
        }
        return choices
    }

    private var orderedSelection: [ButtonChoice] {
        availableButtons.filter { selected.contains($0.pad) }
    }

    private var suggestedLabel: String {
        let parts = orderedSelection.map(\.title)
        return parts.isEmpty ? "" : parts.joined(separator: "+")
    }

    private var quickCombos: [(title: String, pads: [RetroPad])] {
        let byPad = Dictionary(availableButtons.map { ($0.pad, $0.title) }, uniquingKeysWith: { a, _ in a })
        var presets: [(String, [RetroPad])] = []
        if let a = byPad[.a], let b = byPad[.b] { presets.append(("\(a)+\(b)", [.a, .b])) }
        if let x = byPad[.x], let y = byPad[.y] { presets.append(("\(x)+\(y)", [.x, .y])) }
        if let l = byPad[.l], let r = byPad[.r] { presets.append(("\(l)+\(r)", [.l, .r])) }
        if let l2 = byPad[.l2], let r2 = byPad[.r2] { presets.append(("\(l2)+\(r2)", [.l2, .r2])) }
        return presets
    }

    var body: some View {
        NavigationStack {
            Form {
                if !quickCombos.isEmpty {
                    Section("Quick combos") {
                        ForEach(quickCombos, id: \.title) { combo in
                            Button {
                                onAdd(TouchLayout.CustomButton(label: combo.title, buttons: combo.pads))
                            } label: {
                                HStack {
                                    Text(combo.title.localized).font(Theme.display(15, weight: .semibold))
                                    Spacer()
                                    Image(systemName: "plus.circle.fill").foregroundStyle(Theme.v)
                                }
                            }
                            .accessibilityIdentifier("overlay.add.preset." + combo.title)
                        }
                    }
                }

                Section {
                    TextField(suggestedLabel.isEmpty ? "Button label (e.g. A+B)" : suggestedLabel, text: $customLabel)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("overlay.add.label")
                } header: {
                    Text("Custom button or combo")
                } footer: {
                    Text("Select one button for a duplicate, or multiple buttons to press them together.")
                }

                Section("Buttons to press") {
                    ForEach(availableButtons) { choice in
                        Button {
                            if selected.contains(choice.pad) { selected.remove(choice.pad) }
                            else { selected.insert(choice.pad) }
                        } label: {
                            HStack {
                                Text(choice.title.localized)
                                Spacer()
                                if selected.contains(choice.pad) {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.v)
                                } else {
                                    Image(systemName: "circle").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("overlay.add.choice." + choice.title)
                    }
                }
            }
            .navigationTitle("Add button")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let chosen = orderedSelection.map(\.pad)
                        let trimmed = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                        let title = trimmed.isEmpty ? suggestedLabel : trimmed
                        onAdd(TouchLayout.CustomButton(label: title, buttons: chosen))
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityIdentifier("overlay.add.confirm")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The two DS screens as draggable frames in the overlay editor. They move and resize but never turn, and always
/// stay wholly on the device.
private struct ScreenPlacementEditor: View {
    let system: GameSystem
    let landscape: Bool
    let activeScreen: String?
    @Binding var draft: TouchLayout
    @Environment(SkinStore.self) private var skins
    @State private var start: TouchLayout.Placement?
    @State private var pinchStart: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let base = skins.screenLayout(for: system).dsScreens(in: geo.size, landscape: landscape)
            ZStack(alignment: .topLeading) {
                ForEach(0..<2, id: \.self) { index in
                    let id = DualScreenLayout.screenIDs[index]
                    let placement = draft.placement(id: id, landscape: landscape)
                    let frame = DualScreenLayout.place(base[index], placement, in: geo.size)
                    let selected = activeScreen == id
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.black)
                        .overlay {
                            VStack(spacing: 4) {
                                Image(systemName: index == 0 ? "rectangle.inset.filled" : "hand.point.up.left")
                                Text(index == 0 ? "Top screen" : "Touch screen").font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(.white.opacity(0.7))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(selected ? Theme.v : .white.opacity(0.5), style: StrokeStyle(lineWidth: selected ? 2.5 : 1.2, dash: [6, 4]))
                        }
                        .frame(width: frame.width, height: frame.height)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { value in
                                // Start from where the screen is actually shown, so a clamped screen moves at once.
                                let shown = DualScreenLayout.place(base[index], placement, in: geo.size)
                                var origin = start ?? placement
                                if start == nil {
                                    origin.dx = shown.midX - base[index].midX
                                    origin.dy = shown.midY - base[index].midY
                                    origin.scale = shown.width / base[index].width
                                    start = origin
                                }
                                var moved = origin
                                moved.dx += value.translation.width
                                moved.dy += value.translation.height
                                let kept = DualScreenLayout.place(base[index], moved, in: geo.size)
                                moved.dx = kept.midX - base[index].midX
                                moved.dy = kept.midY - base[index].midY
                                draft.set(moved, id: id, landscape: landscape)
                            }
                            .onEnded { _ in start = nil })
                        .simultaneousGesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    guard selected else { return }
                                    let baseScale = pinchStart ?? placement.scale
                                    pinchStart = baseScale
                                    var updated = placement
                                    updated.scale = min(3, max(0.3, baseScale * value.magnification))
                                    draft.set(updated, id: id, landscape: landscape)
                                }
                                .onEnded { _ in pinchStart = nil }
                        )
                        .allowsHitTesting(selected)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(String(format: "%@. Drag to move or pinch to resize.".localized, (index == 0 ? "Top screen" : "Touch screen").localized))
                        .accessibilityIdentifier("editor." + id)
                        .position(x: frame.midX, y: frame.midY)
                        .zIndex(selected ? 1 : 0)
                }
            }
        }
    }
}
