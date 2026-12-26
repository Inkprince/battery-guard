import AppKit
import Combine
import Foundation

/// Something that could be stopped to make the battery last longer.
struct PowerSaver: Identifiable, Equatable {
    enum Target: Equatable { case service(DevService), app(AppGroup) }
    let target: Target
    let name: String
    let watts: Double
    let minutes: Int

    var id: String { name }
}

// Watches power use, sleep and battery health, runs the user's smart plug
// shortcuts, and keeps track of saved sessions and jobs.
@MainActor
final class PowerMonitor: ObservableObject {
    @Published private(set) var loadWatts: Double?
    @Published private(set) var batteryWatts: Double?
    @Published private(set) var adapterWatts: Int?
    @Published private(set) var weak: WeakCharger?
    @Published private(set) var sleeps: [SleepReport] = []
    @Published private(set) var health = HealthHistory()
    @Published private(set) var session: SavedSession?
    @Published private(set) var restoring = false
    @Published private(set) var jobs: [Job] = []
    @Published private(set) var shortcuts: [String] = []
    @Published var message: String?

    /// Minute of the day the battery should last until.
    @Published var goalMinute: Int? { didSet { store(goalMinute, "lastUntilMinute") } }
    @Published var plugEnabled: Bool { didSet { store(plugEnabled, "plugEnabled"); plug = PlugRule() } }
    @Published var plugLow: Int { didSet { store(plugLow, "plugLow") } }
    @Published var plugHigh: Int { didSet { store(plugHigh, "plugHigh") } }
    @Published var plugOnShortcut: String? { didSet { store(plugOnShortcut, "plugOnShortcut") } }
    @Published var plugOffShortcut: String? { didSet { store(plugOffShortcut, "plugOffShortcut") } }

    private let battery: BatteryMonitor
    private let preview: Bool
    private let defaults = UserDefaults.standard
    private var history = PowerHistory()
    private var plug = PlugRule()
    private var timer: Timer?
    private var folder: DispatchSourceFileSystemObject?
    private var subscriptions: Set<AnyCancellable> = []
    private var sleepLogRead = Date.distantPast
    private var readingSleepLog = false
    private static let healthFile = "health.json"

    init(battery: BatteryMonitor, preview: Bool = false) {
        self.battery = battery
        self.preview = preview
        goalMinute = preview ? nil : defaults.object(forKey: "lastUntilMinute") as? Int
        plugEnabled = !preview && defaults.bool(forKey: "plugEnabled")
        plugLow = (preview ? nil : defaults.object(forKey: "plugLow") as? Int) ?? 30
        plugHigh = (preview ? nil : defaults.object(forKey: "plugHigh") as? Int) ?? 80
        plugOnShortcut = preview ? nil : defaults.string(forKey: "plugOnShortcut")
        plugOffShortcut = preview ? nil : defaults.string(forKey: "plugOffShortcut")
        if preview { return }

        health = Store.read(Self.healthFile) ?? HealthHistory()
        watchFolder()
        readFolder()
        tick()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        // Lets macOS group this wakeup with others, which costs less power.
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        battery.$state.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            .store(in: &subscriptions)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.sleepLogRead = .distantPast } }
            .store(in: &subscriptions)
    }

    private func store(_ value: Any?, _ key: String) {
        if !preview { defaults.set(value, forKey: key) }
    }

    /// Setting a published value redraws its views even when nothing changed.
    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<PowerMonitor, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    private func tick() {
        if let reading = BatteryMonitor.powerReading() {
            history.add(reading)
            // Tenths of a watt are noise, and every change redraws the page.
            func rounded(_ v: Double?) -> Double? { v.map { ($0 * 2).rounded() / 2 } }
            set(\.loadWatts, rounded(history.averageLoad))
            set(\.batteryWatts, rounded(history.averageBattery))
            set(\.adapterWatts, reading.adapterWatts.flatMap { $0 > 0 ? $0 : nil })
            let now = weakCharger(history)
            // Keep the same text while it stays true, so it does not flicker.
            if (now == nil) != (weak == nil) { weak = now }
        }
        if let percent = battery.healthPercent, let cycles = battery.cycleCount, let capacity = battery.fullChargeCapacity,
           health.record(now: Date(), health: percent, cycles: cycles, capacity: capacity, percent: battery.percent) {
            try? Store.write(health, Self.healthFile)
        }
        runPlug()
    }

    // MARK: Last until

    func runway(limit: Int) -> Runway? {
        guard battery.state.onBattery, let goalMinute, let loadWatts, let capacity = battery.capacityWh,
              let goal = nextOccurrence(ofMinute: goalMinute, after: Date()) else { return nil }
        return BatteryGuard.runway(percent: battery.percent, limit: limit, capacityWh: capacity, loadWatts: loadWatts, goal: goal, now: Date())
    }

    func unplugPlan(limit: Int) -> UnplugPlan? {
        let now = Date()
        guard !battery.state.onBattery, battery.state != .noBattery, let goalMinute,
              let goal = nextOccurrence(ofMinute: goalMinute, after: now),
              let capacity = battery.capacityWh else { return nil }
        let plugOff = plugEnabled && plugOffShortcut != nil ? plugHigh : nil
        return history.unplugPlan(percent: battery.percent, limit: limit, capacityWh: capacity,
                                  charging: battery.state == .charging, plugOff: plugOff, goal: goal, now: now)
    }

    /// What would help most. Only lists things that buy at least three minutes.
    func savers(_ runway: Runway, report: ResourceReport?) -> [PowerSaver] {
        guard let report else { return [] }
        var list: [PowerSaver] = report.services.map {
            PowerSaver(target: .service($0), name: $0.match.title, watts: $0.watts, minutes: minutesGained(stopping: $0.watts, runway: runway))
        }
        for group in report.groups where group.key.kind == .app && group.key.name != "Battery Guard" && group.key.name != "Docker" {
            let watts = group.watts ?? 0
            list.append(PowerSaver(target: .app(group), name: group.key.name, watts: watts, minutes: minutesGained(stopping: watts, runway: runway)))
        }
        return Array(list.filter { $0.minutes >= 3 }.sorted { $0.minutes > $1.minutes }.prefix(4))
    }

    func moveGoal(by minutes: Int) {
        guard let goalMinute else { return }
        self.goalMinute = (goalMinute + minutes + 1440) % 1440
    }

    func startGoal() {
        let now = Calendar.current.dateComponents([.hour, .minute], from: Date())
        goalMinute = (((now.hour ?? 0) + 3) * 60 + (now.minute ?? 0) / 30 * 30) % 1440
    }

    // MARK: Sleep

    /// Reading the sleep log takes two seconds of CPU, so it happens only when
    /// the page is open, and at most once per wakeup.
    func readSleepLog() {
        guard !preview, !readingSleepLog, Date().timeIntervalSince(sleepLogRead) > 6 * 3600 else { return }
        readingSleepLog = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reports = Self.output("/usr/bin/pmset", ["-g", "log"], timeout: 30).map { sleepReports(log: $0) } ?? []
            Task { @MainActor in
                self?.readingSleepLog = false
                self?.sleepLogRead = Date()
                self?.set(\.sleeps, Array(reports.suffix(5).reversed()))
            }
        }
    }

    /// Runs a program and returns what it prints, or nil if it fails.
    nonisolated private static func output(_ path: String, _ arguments: [String], timeout: Double) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let stop = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        stop.cancel()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    // MARK: Smart plug

    func loadShortcuts() {
        guard !preview else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let names = Self.output("/usr/bin/shortcuts", ["list"], timeout: 10)?.split(separator: "\n").map(String.init).sorted() ?? []
            Task { @MainActor in self?.set(\.shortcuts, names) }
        }
    }

    private func runPlug() {
        guard plugEnabled, battery.state != .noBattery else { return }
        let onAC = !battery.state.onBattery
        guard let action = plug.decide(percent: battery.percent, onAC: onAC, low: plugLow, high: plugHigh, now: Date()) else { return }
        runPlugShortcut(action)
    }

    func runPlugShortcut(_ action: PlugAction) {
        guard let name = action == .on ? plugOnShortcut : plugOffShortcut else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let worked = Self.output("/usr/bin/shortcuts", ["run", name], timeout: 60) != nil
            Task { @MainActor in if !worked { self?.message = "The shortcut \"\(name)\" failed. Run it once in the Shortcuts app to see why." } }
        }
    }

    // MARK: Session and jobs

    /// Jobs and the saved session are files that the `bguard` command writes.
    private func watchFolder() {
        try? FileManager.default.createDirectory(atPath: Store.state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let handle = open(Store.state, O_EVTONLY)
        guard handle >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: handle, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readFolder() } }
        source.setCancelHandler { close(handle) }
        source.resume()
        folder = source
    }

    private func readFolder() {
        set(\.jobs, JobStore.all())
        let saved: SavedSession? = Store.read(SavedSession.file)
        set(\.session, saved.flatMap { Date().timeIntervalSince($0.date) < SavedSession.longestAge ? $0 : nil })
    }

    func restoreSession() {
        guard let session, !restoring else { return }
        restoring = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let problems = session.restore()
            Store.remove(SavedSession.file)
            Task { @MainActor in
                self?.restoring = false
                if !problems.isEmpty { self?.message = problems.joined(separator: " ") }
            }
        }
    }

    func forgetSession() { Store.remove(SavedSession.file) }
    func forget(_ job: Job) { Store.remove(JobStore.file(job.id)) }

    func resume(_ job: Job) {
        do {
            try Store.openInTerminal(title: job.name, directory: job.directory, environment: job.environment,
                                     arguments: [Store.toolPath, "resume", job.id])
        } catch { message = "Could not open Terminal: \(error.localizedDescription)" }
    }

    // MARK: Sample data for screenshots

    static func sample(battery: BatteryMonitor) -> PowerMonitor {
        let monitor = PowerMonitor(battery: battery, preview: true)
        monitor.loadWatts = 14
        monitor.goalMinute = (Calendar.current.component(.hour, from: Date()) + 5) % 24 * 60
        monitor.batteryWatts = -14
        let now = Date(), day = 86400.0
        monitor.sleeps = [
            SleepReport(start: now - 10 * 3600, end: now - 2 * 3600, startPercent: 84, endPercent: 79, darkWakes: 31,
                        reasons: ["scheduled background work", "macOS maintenance"]),
            SleepReport(start: now - 34 * 3600, end: now - 26 * 3600, startPercent: 71, endPercent: 60, darkWakes: 68,
                        reasons: ["Wi-Fi", "scheduled background work"]),
        ]
        for i in stride(from: 240, through: 0, by: -4) {
            let wobble = [0.3, -0.2, 0.1, -0.4][i / 4 % 4]
            monitor.health.record(now: now - Double(i) * day, health: 96.5 + Double(i) * 0.012 + wobble,
                                  cycles: 50 - i / 6, capacity: 6018 + i, percent: 24 + i % 30)
        }
        monitor.session = SavedSession(date: now - 5400, percent: 20, apps: ["/Applications/Xcode.app", "/System/Applications/Notes.app"],
                                       containers: ["postgres"], services: [.init(title: "Vite", directory: "/", environment: [:], arguments: ["node"])])
        monitor.jobs = [
            Job(id: "a1b2c3", name: "train.py", arguments: ["python", "train.py"], directory: "/Users/me/model", environment: [:], level: 25,
                signal: "INT", status: .paused, started: now - 9000, pausedAt: now - 5500, pausedPercent: 25, keeper: ProcID(pid: 0, start: 0)),
        ]
        monitor.plugOnShortcut = "Desk plug on"
        monitor.plugOffShortcut = "Desk plug off"
        return monitor
    }
}
