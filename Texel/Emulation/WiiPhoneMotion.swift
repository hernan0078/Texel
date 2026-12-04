import CoreMotion

/// The top edge of the phone points at the TV, like the nose of a Wii Remote.
final class WiiPhoneMotion {
    static let shared = WiiPhoneMotion()
    private let motion = CMMotionManager()
    private var enabled = false
    private var paused = false
    private var requested: Set<UInt32> = []
    private let lock = NSLock()

    func configure(enabled: Bool, paused: Bool = false) {
        lock.withLock {
            self.enabled = enabled
            self.paused = paused
            if !enabled { requested.removeAll() }
            update()
        }
    }

    func request(port: UInt32, action: UInt32) -> Bool {
        lock.withLock {
            guard port == 0, enabled, motion.isDeviceMotionAvailable, action < 4 else { return false }
            if action % 2 == 0 { requested.insert(action) } else { requested.remove(action - 1) }
            update()
            return true
        }
    }

    private func update() {
        if enabled && !paused && !requested.isEmpty {
            if !motion.isDeviceMotionActive {
                motion.deviceMotionUpdateInterval = 1 / 60.0
                motion.startDeviceMotionUpdates()
            }
        } else if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
    }

    func value(port: UInt32, id: UInt32) -> Float {
        guard port == 0, id < 6 else { return 0 }
        let sample: CMDeviceMotion? = lock.withLock {
            guard enabled, !paused, requested.contains(id < 3 ? 0 : 2) else {
                return nil
            }
            return motion.deviceMotion
        }
        guard let sample else { return 0 }
        let a = sample.userAcceleration, g = sample.gravity, r = sample.rotationRate
        switch id {
        case 0: return Float(a.x + g.x)
        case 1: return Float(a.y + g.y)
        case 2: return Float(-a.z - g.z)
        case 3: return Float(-r.x)
        case 4: return Float(-r.y)
        case 5: return Float(r.z)
        default: return 0
        }
    }
}
