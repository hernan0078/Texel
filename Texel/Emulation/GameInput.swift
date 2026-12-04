import GameController

/// Collects the buttons held this frame from every source: a physical controller, the touch pad and the keyboard.
/// The result is a libretro joypad mask (bit `1 << RetroPad.rawValue`).
final class GameInput {
    /// Set from the main thread by the on-screen pad.
    var touchBits: UInt32 = 0
    /// Set from the main thread by hardware keyboard events.
    var keyBits: UInt32 = 0
    /// The mask the core reads, refreshed once per frame by `poll()`.
    private(set) var current: UInt32 = 0
    /// Set for cores with a full twin-stick pad: triggers, stick buttons and analog sticks are reported
    /// separately instead of being folded into L, R and the d-pad.
    var system: GameSystem = .gba
    private var extendedPad: Bool { system.hasExtendedPad }
    /// Left x, left y, right x, right y in libretro's range (-32768...32767, down and right positive).
    private var triggerPressure = SIMD2<Int16>(repeating: 0)
    private var axes: [Int16] = [0, 0, 0, 0]
    /// The UI writes each pair together. The emulation thread samples both sticks once per frame.
    private let stickLock = NSLock()
    private var touchAxes = SIMD4<Float>(repeating: 0)
    var touchStickValues: SIMD4<Float> { stickLock.withLock { touchAxes } }

    func setTouchStick(_ index: Int, x: Float, y: Float) {
        stickLock.withLock {
            touchAxes[2 * index] = x
            touchAxes[2 * index + 1] = y
        }
    }
    /// A finger on the game picture, for cores with a touch screen: x and y across the whole frame in
    /// libretro's pointer range (-32767...32767), and whether it is down. Set from the main thread.
    private(set) var pointer: (x: Int16, y: Int16, pressed: Bool) = (0, 0, false)
    /// The mapping profile in force, set before the game starts. Nil is the standard layout.
    var mapping: MappingProfile?
    /// Where on the picture the core's pointer is centred and how far half its range reaches, in picture
    /// fractions. The plain case is the centre with half the picture each way.
    var pointerCalibration: (centerX: Float, centerY: Float, halfWidth: Float, halfHeight: Float) = (0.5, 0.5, 0.5, 0.5)
    /// Set when a controller's right stick should move the pointer (Wii).
    var stickDrivesPointer = false
    /// The Wii controller the game is played with; decides the on-screen pad and what the menu button presses.
    var wiiController = WiiController.nunchuk
    private let vitaTouch = VitaTouchInput()
    var usesRearTouch: Bool { vitaTouch.rearOnly }
    var sticksSwing = false
    private var pulseBits: UInt32 = 0
    private var pulseFrames = 0

    /// Called on the emulation thread at the start of each frame.
    func poll(_ pad: GCExtendedGamepad? = (GCController.current ?? GCController.controllers().first)?.extendedGamepad, includeMenu: Bool = false) {
        if system == .vita { vitaTouch.poll() }
        var bits = touchBits | keyBits
        triggerPressure = SIMD2(bits & RetroPad.l2.bit == 0 ? 0 : Int16.max, bits & RetroPad.r2.bit == 0 ? 0 : Int16.max)
        if let pad {
            // A mapping profile decides each button's job; without one, buttons map by position
            // (south is libretro B, east is A, as on the original hardware).
            if includeMenu && pad.buttonMenu.isPressed { bits |= (system == .wii && wiiController == .nunchuk ? RetroPad.r : .start).bit }
            let profile = mapping
            for source in PadSource.allCases {
                let pressed = source.isPressed(on: pad)
                guard pressed || (extendedPad && (source == .l2 || source == .r2)),
                      let target = profile != nil ? profile?.target(for: source) : source.standardTarget(for: system) else { continue }
                if pressed { bits |= target.bit }
                if target == .l2 || target == .r2 {
                    let value: Float = switch source {
                    case .l2: pad.leftTrigger.value
                    case .r2: pad.rightTrigger.value
                    default: 1
                    }
                    let index = target == .l2 ? 0 : 1
                    triggerPressure[index] = max(triggerPressure[index], Self.axisValue(value))
                }
            }
            if extendedPad {
                if pad.dpad.up.isPressed { bits |= RetroPad.up.bit }
                if pad.dpad.down.isPressed { bits |= RetroPad.down.bit }
                if pad.dpad.left.isPressed { bits |= RetroPad.left.bit }
                if pad.dpad.right.isPressed { bits |= RetroPad.right.bit }
                // GameController's y axis points up; libretro's points down.
                axes = [
                    Self.axisValue(pad.leftThumbstick.xAxis.value), Self.axisValue(-pad.leftThumbstick.yAxis.value),
                    Self.axisValue(pad.rightThumbstick.xAxis.value), Self.axisValue(-pad.rightThumbstick.yAxis.value),
                ]
            } else {
                if pad.dpad.up.isPressed || pad.leftThumbstick.yAxis.value > 0.5 { bits |= RetroPad.up.bit }
                if pad.dpad.down.isPressed || pad.leftThumbstick.yAxis.value < -0.5 { bits |= RetroPad.down.bit }
                if pad.dpad.left.isPressed || pad.leftThumbstick.xAxis.value < -0.5 { bits |= RetroPad.left.bit }
                if pad.dpad.right.isPressed || pad.leftThumbstick.xAxis.value > 0.5 { bits |= RetroPad.right.bit }
            }
        } else if extendedPad {
            axes = [0, 0, 0, 0]
        }
        if extendedPad {
            // A finger on an on-screen stick wins over a resting controller stick.
            let touched = touchStickValues
            for index in 0..<4 where touched[index] != 0 { axes[index] = Self.axisValue(touched[index]) }
        }
        if stickDrivesPointer && !sticksSwing, abs(axes[2]) > 1500 || abs(axes[3]) > 1500 {
            setPointer(x: 0.5 + Float(axes[2]) / 65534, y: 0.5 + Float(axes[3]) / 65534, pressed: true)
        }
        if pulseFrames > 0 {
            bits |= pulseBits
            pulseFrames -= 1
        }
        current = bits
    }

    /// One analog axis as the core asks for it: stick 0 is left, 1 is right; axis 0 is x, 1 is y.
    func axis(stick: UInt32, axis: UInt32) -> Int16 {
        guard extendedPad else { return 0 }
        if stick == 2 {
            if axis == RetroPad.l2.rawValue { return triggerPressure[0] }
            if axis == RetroPad.r2.rawValue { return triggerPressure[1] }
            return 0
        }
        guard stick < 2, axis < 2 else { return 0 }
        return axes[Int(stick * 2 + axis)]
    }

    private static func axisValue(_ value: Float) -> Int16 {
        Int16(max(-1, min(1, value)) * 32767)
    }

    /// `x` and `y` are 0...1 across the game picture, from its top left corner.
    func setPointer(x: Float, y: Float, pressed: Bool) {
        if system == .vita {
            vitaTouch.setPhone(x: x, y: y, pressed: pressed, rear: false)
            return
        }
        let c = pointerCalibration
        pointer = (Self.axisValue((x - c.centerX) / c.halfWidth), Self.axisValue((y - c.centerY) / c.halfHeight), pressed)
    }

    /// A second handset contact uses the rear panel independently of the front screen.
    func setRearPointer(x: Float, y: Float, pressed: Bool) {
        if system == .vita { vitaTouch.setPhone(x: x, y: y, pressed: pressed, rear: true) }
    }

    func bindVitaTouchpad(_ pad: VitaRearTouchpad?) { vitaTouch.bind(pad) }
    func setVitaRearOnly(_ rear: Bool) { vitaTouch.setRearOnly(rear) }
    func setVitaTouchPaused(_ paused: Bool) { vitaTouch.setPaused(paused) }
    func vitaPointerValue(panel: UInt32, id: UInt32) -> Int16 { vitaTouch.value(panel: panel, id: id) }

    /// One value of the libretro pointer device: id 0 is x, 1 is y, 2 is pressed.
    func pointerValue(id: UInt32) -> Int16 {
        switch id {
        case 0: pointer.x
        case 1: pointer.y
        case 2: pointer.pressed ? 1 : 0
        default: 0
        }
    }

    func setTouch(_ button: RetroPad, pressed: Bool) {
        if pressed { touchBits |= button.bit } else { touchBits &= ~button.bit }
    }

    /// Holds a button for a few frames. Used for Start, which shares the controller's Menu button with Texel's own menu.
    func pulse(_ button: RetroPad, frames: Int = 6) {
        pulseBits = button.bit
        pulseFrames = frames
    }

    func releaseAll() {
        touchBits = 0
        keyBits = 0
        stickLock.withLock { touchAxes = .zero }
        pulseFrames = 0
        pointer = (0, 0, false)
        if system == .vita { vitaTouch.reset() }
    }
}

/// Sony profiles publish first-finger axes and a separate touchpad button. Some also expose a
/// GCControllerTouchpad with explicit down/move/up. The button gates direction-only profiles
/// because their last axis value (including the exact centre) cannot identify a finger lift.
struct VitaRearTouchpad {
    let surface: GCControllerTouchpad?
    let position: GCControllerDirectionPad
    let button: GCControllerButtonInput

    init(surface: GCControllerTouchpad?, position: GCControllerDirectionPad, button: GCControllerButtonInput) {
        self.surface = surface
        self.position = position
        self.button = button
    }

    init?(controller: GCController?) {
        guard let controller else { return nil }
        let profile = controller.physicalInputProfile
        let sony = controller.extendedGamepad as? GCDualShockGamepad
        let sense = controller.extendedGamepad as? GCDualSenseGamepad
        let primary = sony?.touchpadPrimary ?? sense?.touchpadPrimary ?? profile.dpads[GCInputDualShockTouchpadOne]
        let click = sony?.touchpadButton ?? sense?.touchpadButton ?? profile.buttons[GCInputDualShockTouchpadButton]
        let surfaces = profile.touchpads
        let surface = surfaces[GCInputDualShockTouchpadOne] ?? surfaces.values.first { $0.touchSurface === primary }
            ?? ((sony != nil || sense != nil) && surfaces.count == 1 ? surfaces.values.first : nil)
        guard let position = surface?.touchSurface ?? primary, let button = surface?.button ?? click else { return nil }
        self.init(surface: surface, position: position, button: button)
    }

    fileprivate var contact: VitaContact {
        let down: Bool
        if let surface { down = surface.touchState == .down || surface.touchState == .moving }
        else { down = button.isTouched || button.isPressed }
        return VitaContact(x: position.xAxis.value, y: -position.yAxis.value, down: down)
    }
}

private struct VitaContact {
    let x: Float
    let y: Float
    let down: Bool
    static let up = Self(x: 0, y: 0, down: false)

    func value(_ id: UInt32) -> Int16 {
        guard down else { return 0 }
        switch id {
        case 0: return Int16(max(-1, min(1, x)) * 32767)
        case 1: return Int16(max(-1, min(1, y)) * 32767)
        case 2: return 1
        default: return 0
        }
    }
}

private final class VitaTouchInput {
    /// UI writes handset contacts; the core's input poll freezes both panels for the next guest frame.
    private let lock = NSLock()
    private var phone = [VitaContact.up, .up]
    private var needsLift = [false, false]
    private var paused = false
    private var routesPhoneToRear = false
    private var controller: VitaRearTouchpad?
    private var restoresRelativeSurface = false
    private var controllerNeedsLift = false
    private var panels = [VitaContact.up, .up]
    var rearOnly: Bool { lock.withLock { routesPhoneToRear } }

    func bind(_ pad: VitaRearTouchpad?) {
        lock.withLock {
            if restoresRelativeSurface { controller?.surface?.reportsAbsoluteTouchSurfaceValues = false }
            controller = pad
            restoresRelativeSurface = pad?.surface?.reportsAbsoluteTouchSurfaceValues == false
            if restoresRelativeSurface { pad?.surface?.reportsAbsoluteTouchSurfaceValues = true }
            controllerNeedsLift = pad?.contact.down == true
            sample()
        }
    }

    func setPhone(x: Float, y: Float, pressed: Bool, rear: Bool) {
        lock.withLock {
            let index = rear ? 1 : 0
            if !pressed { needsLift[index] = false }
            else if paused { needsLift[index] = true }
            let accepted = pressed && !paused && !needsLift[index]
            phone[index] = accepted ? VitaContact(x: 2 * x - 1, y: 2 * y - 1, down: true) : .up
        }
    }

    func setRearOnly(_ rear: Bool) {
        lock.withLock {
            routesPhoneToRear = rear
            clearPhones()
            sample()
        }
    }

    func setPaused(_ value: Bool) {
        lock.withLock {
            paused = value
            clearPhones()
            controllerNeedsLift = controller?.contact.down == true
            sample()
        }
    }

    private func clearPhones() {
        for index in phone.indices {
            if phone[index].down { needsLift[index] = true }
            phone[index] = .up
        }
    }

    func reset() {
        bind(nil)
        lock.withLock {
            paused = false
            routesPhoneToRear = false
            phone = [.up, .up]
            panels = [.up, .up]
            needsLift = [false, false]
        }
    }

    func poll() { lock.withLock { sample() } }

    private func sample() {
        let pad = controller?.contact ?? .up
        if !pad.down { controllerNeedsLift = false }
        guard !paused else {
            panels[0] = .up
            panels[1] = .up
            return
        }
        panels[0] = routesPhoneToRear ? .up : phone[0]
        if phone[1].down { panels[1] = phone[1] }
        else if routesPhoneToRear && phone[0].down { panels[1] = phone[0] }
        else { panels[1] = controllerNeedsLift ? .up : pad }
    }

    func value(panel: UInt32, id: UInt32) -> Int16 {
        guard panel < 2 else { return 0 }
        return lock.withLock { panels[Int(panel)].value(id) }
    }
}
