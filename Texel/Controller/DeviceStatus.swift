import Network
import Observation
import UIKit

/// Battery and network state for the status row in the quick menu and the grid's top bar.
@Observable
final class DeviceStatus {
    enum Link { case wifi, cellular, wired, offline }

    private(set) var batteryLevel: Float = -1
    private(set) var isCharging = false
    private(set) var link: Link = .offline

    @ObservationIgnored private let monitor = NWPathMonitor()

    func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        readBattery()
        let center = NotificationCenter.default
        center.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.readBattery() }
        center.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.readBattery() }

        monitor.pathUpdateHandler = { [weak self] path in
            let link: Link
            if path.status != .satisfied {
                link = .offline
            } else if path.usesInterfaceType(.wifi) {
                link = .wifi
            } else if path.usesInterfaceType(.cellular) {
                link = .cellular
            } else {
                link = .wired
            }
            DispatchQueue.main.async { self?.link = link }
        }
        monitor.start(queue: DispatchQueue(label: "texel.network"))
    }

    private func readBattery() {
        batteryLevel = UIDevice.current.batteryLevel
        isCharging = [.charging, .full].contains(UIDevice.current.batteryState)
    }

    /// Nil when the level is unknown, as in the simulator.
    var batteryPercent: Int? {
        batteryLevel < 0 ? nil : Int((batteryLevel * 100).rounded())
    }

    var batterySymbol: String {
        guard batteryLevel >= 0 else { return "battery.0percent" }
        if isCharging { return "battery.100percent.bolt" }
        switch batteryLevel {
        case ..<0.13: return "battery.0percent"
        case ..<0.38: return "battery.25percent"
        case ..<0.63: return "battery.50percent"
        case ..<0.88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    var linkSymbol: String {
        switch link {
        case .wifi: "wifi"
        case .cellular: "antenna.radiowaves.left.and.right"
        case .wired: "cable.connector"
        case .offline: "wifi.slash"
        }
    }

    var linkLabel: String {
        switch link {
        case .wifi: "Wi-Fi"
        case .cellular: "Cellular"
        case .wired: "Wired"
        case .offline: "Offline"
        }
    }

    /// One three-wave symbol for every audible level; draw it with `variableValue: level` so the waves fill in.
    /// Swapping between the one-, two- and three-wave symbols changed the icon's width at each step, and the
    /// replace animation clipped the waves while the volume bar moved.
    static func speakerSymbol(for level: Double) -> String {
        level <= 0.001 ? "speaker.slash.fill" : "speaker.wave.3.fill"
    }
}
