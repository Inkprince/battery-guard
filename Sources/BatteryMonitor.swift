import Foundation
import IOKit
import IOKit.ps

enum PowerState: Equatable {
    case battery, charging, pluggedIn, charged, noBattery

    var label: String {
        switch self {
        case .battery: "On battery"
        case .charging: "Charging"
        case .pluggedIn: "Plugged in, not charging"
        case .charged: "Fully charged"
        case .noBattery: "No battery found"
        }
    }

    var onBattery: Bool { self == .battery }
}

// Live battery readings. Power-source changes arrive through an IOKit
// notification, and the slower health figures refresh every 30 seconds.
@MainActor
final class BatteryMonitor: ObservableObject {
    @Published private(set) var percent = 0
    @Published private(set) var state = PowerState.noBattery
    /// Minutes, nil while macOS is still estimating.
    @Published private(set) var minutesToEmpty: Int?
    @Published private(set) var minutesToFull: Int?
    @Published private(set) var cycleCount: Int?
    @Published private(set) var designCycleCount: Int?
    @Published private(set) var fullChargeCapacity: Int?
    @Published private(set) var designCapacity: Int?
    @Published private(set) var voltage: Double?

    var healthPercent: Double? {
        guard let full = fullChargeCapacity, let design = designCapacity, design > 0 else { return nil }
        return Double(full) / Double(design) * 100
    }

    private var runLoopSource: CFRunLoopSource?
    private var timer: Timer?

    init() {
        refresh()
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<BatteryMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.refresh() }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = source
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer?.tolerance = 5
    }

    func refresh() {
        readPowerSource()
        readRegistry()
    }

    /// Setting a published value redraws its views even when nothing changed.
    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<BatteryMonitor, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    private func readPowerSource() {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?
                .takeUnretainedValue() as? [String: Any],
                description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
            else { continue }

            let current = description[kIOPSCurrentCapacityKey] as? Int ?? 0
            let max = description[kIOPSMaxCapacityKey] as? Int ?? 100
            set(\.percent, max > 0 ? Int((Double(current) / Double(max) * 100).rounded()) : current)

            let onAC = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let charging = description[kIOPSIsChargingKey] as? Bool ?? false
            let charged = description[kIOPSIsChargedKey] as? Bool ?? false
            set(\.state, !onAC ? .battery : charging ? .charging : charged ? .charged : .pluggedIn)

            let toEmpty = description[kIOPSTimeToEmptyKey] as? Int ?? -1
            let toFull = description[kIOPSTimeToFullChargeKey] as? Int ?? -1
            set(\.minutesToEmpty, toEmpty > 0 ? toEmpty : nil)
            set(\.minutesToFull, toFull > 0 ? toFull : nil)
            return
        }
        set(\.state, .noBattery)
    }

    private func readRegistry() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = unmanaged?.takeRetainedValue() as? [String: Any]
        else { return }

        let data = props["BatteryData"] as? [String: Any] ?? [:]
        func int(_ key: String) -> Int? { props[key] as? Int ?? data[key] as? Int }

        set(\.cycleCount, int("CycleCount"))
        set(\.designCycleCount, int("DesignCycleCount9C"))
        set(\.fullChargeCapacity, int("NominalChargeCapacity") ?? int("AppleRawMaxCapacity"))
        set(\.designCapacity, int("DesignCapacity"))
        set(\.voltage, int("Voltage").map { Double($0) / 1000 })
    }
}

func formatMinutes(_ minutes: Int) -> String {
    let h = minutes / 60, m = minutes % 60
    if h == 0 { return "\(m) min" }
    return m == 0 ? "\(h) h" : "\(h) h \(m) min"
}
