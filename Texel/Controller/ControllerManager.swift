import Foundation
import GameController
import Observation

/// What a controller press means on Texel's own screens (not inside a running game).
enum PadCommand {
    case up, down, left, right
    case confirm, back, menu, favorite, secondary, previousTab, nextTab
}

/// Tracks the connected controller and turns its input into navigation commands.
/// Screens push a handler while they are on top. Menu normally opens the global panel.
@Observable
final class ControllerManager {
    private(set) var portRevision = 0
    private(set) var navigationControllerID: ObjectIdentifier?
    @ObservationIgnored private(set) var playerControllers = [GCController?](repeating: nil, count: 4)

    var navigationUsesSecondarySeat: Bool {
        guard let boundGamepad else { return false }
        return playerControllers.dropFirst().contains { $0?.extendedGamepad === boundGamepad }
    }

    func gameControllers(touchPlayerOne: Bool) -> [GCController?] {
        guard touchPlayerOne else { return playerControllers }
        return [nil] + playerControllers.dropLast()
    }

    /// Keep seats stable when another player presses a button or a middle seat disconnects.
    func refreshPlayers(_ connected: [GCController]) {
        let pads = connected.filter { $0.extendedGamepad != nil }
        var seats = playerControllers.map { seat in seat.flatMap { pad in pads.contains(pad) ? pad : nil } }
        for pad in pads where !seats.contains(where: { $0 === pad }) {
            guard let seat = seats.firstIndex(where: { $0 == nil }) else { break }
            seats[seat] = pad
        }
        guard !zip(seats, playerControllers).allSatisfy({ $0 === $1 }) else { return }
        playerControllers = seats
        for (seat, pad) in seats.enumerated() {
            pad?.playerIndex = GCControllerPlayerIndex(rawValue: seat) ?? .indexUnset
        }
        portRevision &+= 1
    }

    private(set) var isConnected = false
    private(set) var hasBothTriggers = false
    private(set) var confirmSymbol = "a.circle"
    private(set) var backSymbol = "b.circle"
    private(set) var shoulderSymbols: (left: String, right: String)?
    private(set) var name = ""
    private(set) var battery: Float?

    @ObservationIgnored var onMenu: () -> Void = {}
    /// Called for every command before it is routed, for interface sounds.
    @ObservationIgnored var onCommand: (PadCommand) -> Void = { _ in }
    /// Set while a game is running, so menu navigation commands don't fire underneath it.
    @ObservationIgnored var suppressNavigation = false
    /// Let native fields and system file pickers process keyboard events without app shortcuts.
    @ObservationIgnored var editingNativeInput = false
    /// When set, the player receives the Menu button's press and release itself (tap is Start, hold opens the menu).
    @ObservationIgnored var onRawMenu: ((Bool) -> Void)?
    @ObservationIgnored var onRewindShortcut: (() -> Void)? {
        didSet { rewindHold?.cancel() }
    }
    @ObservationIgnored private weak var boundMicroPad: GCMicroGamepad?
    @ObservationIgnored private weak var boundGamepad: GCExtendedGamepad?
    @ObservationIgnored private var rewindHold: DispatchWorkItem?
    @ObservationIgnored private var handlers: [(id: String, capturesMenu: Bool, run: (PadCommand) -> Void)] = []
    @ObservationIgnored private var dpadDirection: PadCommand?
    @ObservationIgnored private var stickDirection: PadCommand?
    @ObservationIgnored private var heldDirection: PadCommand?
    @ObservationIgnored private var repeatTimer: Timer?

    init() {
        let center = NotificationCenter.default
        center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        center.addObserver(forName: .GCControllerDidBecomeCurrent, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in self?.bindKeyboard() }
        bindKeyboard()
        refresh()
    }

    // MARK: Handler stack

    func push(_ id: String, capturesMenu: Bool = false, _ run: @escaping (PadCommand) -> Void) {
        handlers.removeAll { $0.id == id }
        handlers.append((id, capturesMenu, run))
    }

    func pop(_ id: String) {
        handlers.removeAll { $0.id == id }
    }

    /// Entry point for controller buttons and for keyboard keys mapped to the same commands.
    func send(_ command: PadCommand) {
        if suppressNavigation && command != .menu { return }
        onCommand(command)
        if command == .menu, handlers.last?.capturesMenu != true {
            onMenu()
        } else {
            handlers.last?.run(command)
        }
    }

    // MARK: Controller wiring

    private func refresh() {
        refresh(connected: GCController.controllers())
    }

    func refresh(connected: [GCController]) {
        refreshPlayers(connected)
        // The remaining player can use the menus without changing their in-game port.
        let primary = playerControllers.compactMap { $0 }.first ?? connected.first(where: { $0.microGamepad != nil })
        if navigationControllerID != primary.map(ObjectIdentifier.init) {
            bind(controller: primary)
        }
    }

    func bind(controller pad: GCController?) {
        navigationControllerID = pad.map(ObjectIdentifier.init)
        rewindHold?.cancel()
        rewindHold = nil
        if let old = boundGamepad, old !== pad?.extendedGamepad {
            for button in [old.buttonA, old.buttonB, old.buttonX, old.buttonY, old.buttonMenu,
                           old.leftShoulder, old.rightShoulder, old.leftTrigger, old.rightTrigger] {
                button.pressedChangedHandler = nil
            }
            old.buttonOptions?.pressedChangedHandler = nil
            old.dpad.valueChangedHandler = nil
            old.leftThumbstick.valueChangedHandler = nil
        }
        if let old = boundMicroPad, old !== pad?.microGamepad {
            old.dpad.valueChangedHandler = nil
            for button in [old.buttonA, old.buttonX, old.buttonMenu] { button.pressedChangedHandler = nil }
        }
        boundMicroPad = pad?.microGamepad
        boundGamepad = pad?.extendedGamepad
        shoulderSymbols = boundGamepad.map {
            ($0.leftShoulder.sfSymbolsName ?? "l1.button.roundedbottom.horizontal",
             $0.rightShoulder.sfSymbolsName ?? "r1.button.roundedbottom.horizontal")
        }
        let micro = pad?.microGamepad
        isConnected = pad != nil
        hasBothTriggers = pad?.physicalInputProfile.buttons[GCInputLeftTrigger] != nil
            && pad?.physicalInputProfile.buttons[GCInputRightTrigger] != nil
        name = pad?.vendorName ?? ""
        battery = pad?.battery.map(\.batteryLevel)
        confirmSymbol = (boundGamepad?.buttonA ?? micro?.buttonA)?.sfSymbolsName ?? "a.circle"
        backSymbol = (boundGamepad?.buttonB ?? micro?.buttonX)?.sfSymbolsName
            ?? (boundGamepad == nil && micro != nil ? "x.circle" : "b.circle")
        dpadDirection = nil
        stickDirection = nil
        setHeld(nil)
        guard let gamepad = boundGamepad else {
            if let micro {
                bindDirections(micro.dpad)
                bind(micro.buttonA, to: .confirm)
                bind(micro.buttonX, to: .back)
                bindMenu(micro.buttonMenu)
            }
            return
        }

        bindDirections(gamepad.dpad)
        gamepad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
            self?.stickDirection = Self.direction(x: x, y: y, threshold: 0.6)
            self?.directionChanged()
        }
        bind(gamepad.buttonA, to: .confirm)
        bind(gamepad.buttonB, to: .back)
        bind(gamepad.buttonY, to: .favorite)
        bind(gamepad.buttonX, to: .secondary)
        bind(gamepad.leftShoulder, to: .previousTab)
        bind(gamepad.rightShoulder, to: .nextTab)
        bindMenu(gamepad.buttonMenu)
        gamepad.buttonOptions?.pressedChangedHandler = { [weak self] _, _, pressed in
            guard let self, self.onRawMenu == nil, pressed else { return }
            self.send(.menu)
        }
        let triggersChanged: GCControllerButtonValueChangedHandler = { [weak self, weak gamepad] _, _, _ in
            guard let self, let gamepad, gamepad === self.boundGamepad else { return }
            self.rewindHold?.cancel()
            self.rewindHold = nil
            guard self.onRewindShortcut != nil, gamepad.leftTrigger.isPressed, gamepad.rightTrigger.isPressed else { return }
            let hold = DispatchWorkItem { [weak self, weak gamepad] in
                guard let gamepad, gamepad.leftTrigger.isPressed, gamepad.rightTrigger.isPressed else { return }
                self?.onRewindShortcut?()
            }
            self.rewindHold = hold
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: hold)
        }
        gamepad.leftTrigger.pressedChangedHandler = triggersChanged
        gamepad.rightTrigger.pressedChangedHandler = triggersChanged
    }

    private func bindDirections(_ dpad: GCControllerDirectionPad) {
        dpad.valueChangedHandler = { [weak self] _, x, y in
            self?.dpadDirection = Self.direction(x: x, y: y, threshold: 0.5)
            self?.directionChanged()
        }
    }

    private func bindMenu(_ menu: GCControllerButtonInput) {
        menu.pressedChangedHandler = { [weak self] _, _, pressed in
            guard let self else { return }
            if let raw = self.onRawMenu { raw(pressed) } else if pressed { self.send(.menu) }
        }
    }

    /// A hardware keyboard drives the same commands as a controller: arrows, Return, Escape, M, F and the bracket keys.
    private func bindKeyboard() {
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = { [weak self] _, _, key, pressed in
            guard pressed, self?.editingNativeInput == false else { return }
            let command: PadCommand? = switch key {
            case .upArrow: .up
            case .downArrow: .down
            case .leftArrow: .left
            case .rightArrow: .right
            case .returnOrEnter, .spacebar: .confirm
            case .escape: .back
            case .keyM: .menu
            case .keyF: .favorite
            case .openBracket: .previousTab
            case .closeBracket: .nextTab
            default: nil
            }
            if let command { self?.send(command) }
        }
    }

    private func bind(_ button: GCControllerButtonInput, to command: PadCommand) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            if pressed { self?.send(command) }
        }
    }

    private static func direction(x: Float, y: Float, threshold: Float) -> PadCommand? {
        guard max(abs(x), abs(y)) >= threshold else { return nil }
        if abs(x) > abs(y) { return x > 0 ? .right : .left }
        return y > 0 ? .up : .down
    }

    private func directionChanged() {
        setHeld(dpadDirection ?? stickDirection)
    }

    /// Fires once on press, then repeats after a short hold so long lists scroll.
    private func setHeld(_ direction: PadCommand?) {
        guard direction != heldDirection else { return }
        heldDirection = direction
        repeatTimer?.invalidate()
        repeatTimer = nil
        guard let direction else { return }
        send(direction)
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.38, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.11, repeats: true) { [weak self] _ in
                guard let self, let held = self.heldDirection else { return }
                self.send(held)
            }
        }
    }
}
