import AppKit
import Combine
import Foundation
import UserNotifications

struct ResourceReport: Equatable {
    var groups: [AppGroup] = []
    var services: [DevService] = []
    var blockers: [SleepBlocker] = []
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var swapToday: UInt64 = 0
    var swapCountingSince: Date?
    var pressure = 1
    /// Apps that are playing audio, in a call or holding the Mac awake.
    var inUse: Set<String> = []
}

struct MemoryAlert: Equatable {
    let written: UInt64
    let advice: String
    let service: DevService?
    let date: Date
}

struct ResourceAction: Codable, Identifiable, Equatable {
    var id = UUID()
    let date: Date
    let text: String
}

// Watches what runs on the Mac and acts on the user's choices: stops idle
// developer services, slows chosen apps on battery and warns about swap.
// It samples once a minute, or every 5 seconds while its page is on screen.
@MainActor
final class ResourceMonitor: ObservableObject {
    @Published private(set) var report: ResourceReport?
    @Published private(set) var alert: MemoryAlert?
    @Published private(set) var actions: [ResourceAction] = []
    @Published private(set) var slowedApps: Set<String> = []
    @Published var message: String?
    /// Processes that were asked to quit and have not done so yet.
    @Published private(set) var stopping: Set<ProcID> = []

    @Published var autoStop: Set<String> { didSet { store(Array(autoStop), "autoStopServices") } }
    @Published var idleMinutes: Int { didSet { store(idleMinutes, "autoStopMinutes") } }
    @Published var slowApps: Set<String> {
        didSet {
            store(Array(slowApps), "slowApps")
            if slowApps != oldValue { applySlowdown() }
        }
    }
    @Published var notifies: Bool { didSet { store(notifies, "resourceNotifications") } }

    private let battery: BatteryMonitor
    private let preview: Bool
    private let defaults = UserDefaults.standard
    private let sampler = ProcessSampler()
    private let queue = DispatchQueue(label: "com.fluxydev.batteryguard.sampler", qos: .utility)

    private var timer: Timer?
    private var live = false
    private var sampling = false
    private var sampleAgain = false
    private var lastSample = Date.distantPast
    private var lastProcs: [ProcSample] = []
    private var ledger = SwapLedger()
    private var alarm = SwapAlarm()
    private var slowed: [ProcID: String] = [:]
    private var subscriptions: Set<AnyCancellable> = []
    private var exitWatchers: [ProcID: DispatchSourceProcess] = [:]

    private static let slowInterval = 60.0
    private static let liveInterval = 5.0

    init(battery: BatteryMonitor, preview: Bool = false) {
        self.battery = battery
        self.preview = preview
        autoStop = Set(preview ? [] : defaults.stringArray(forKey: "autoStopServices") ?? [])
        let minutes = defaults.integer(forKey: "autoStopMinutes")
        idleMinutes = !preview && [15, 30, 60, 120].contains(minutes) ? minutes : 30
        slowApps = Set(preview ? [] : defaults.stringArray(forKey: "slowApps") ?? [])
        notifies = !preview && defaults.bool(forKey: "resourceNotifications")
        if preview { return }

        ledger = load("swapLedger") ?? SwapLedger()
        actions = load("resourceActions") ?? []
        restoreAfterCrash()

        battery.$state.map(\.onBattery).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.powerChanged() } }
            .store(in: &subscriptions)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.frontAppChanged() } }
            .store(in: &subscriptions)
        schedule()
        sampleNow()
    }

    private func store(_ value: Any, _ key: String) {
        if !preview { defaults.set(value, forKey: key) }
    }

    private func load<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if !preview, let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    // MARK: Sampling

    func setLive(_ on: Bool) {
        guard !preview, live != on else { return }
        live = on
        schedule()
        if on { sampleNow() }
    }

    private func schedule() {
        timer?.invalidate()
        let interval = live ? Self.liveInterval : Self.slowInterval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Lets macOS group this wakeup with others, which costs less power.
        timer.tolerance = interval / 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        // A hidden or covered window does not need fresh numbers.
        if live, Date().timeIntervalSince(lastSample) < Self.slowInterval - 5, !windowVisible { return }
        sampleNow()
    }

    private var windowVisible: Bool {
        NSApp.windows.contains { $0.title == "Battery Guard" && $0.occlusionState.contains(.visible) }
    }

    func sampleNow() {
        guard !preview else { return }
        if sampling { sampleAgain = true; return }
        sampling = true
        let sampler = sampler
        queue.async { [weak self] in
            let raw = sampler.sample()
            // Loading an icon can take 90 ms, so do it here and not while a page opens.
            for path in Set(raw.procs.lazy.map(groupKey).filter { $0.kind == .app }.map(\.id)) { AppIcons.prepare(path) }
            Task { @MainActor in self?.receive(raw) }
        }
    }

    private func receive(_ raw: RawSample) {
        sampling = false
        lastSample = Date()
        lastProcs = raw.procs

        let before = ledger
        ledger.record(counter: raw.swapCounter, boot: raw.boot, now: Date())
        if ledger != before { save(ledger, "swapLedger") }

        var groups: [GroupKey: AppGroup] = [:]
        for p in raw.procs where p.footprint > 0 {
            let key = groupKey(for: p)
            var group = groups[key] ?? AppGroup(key: key)
            group.pids.append(p.id)
            group.footprint += p.footprint
            group.written += p.written
            if let cpu = raw.cpu[p.id] { group.cpu = (group.cpu ?? 0) + cpu }
            if let watts = raw.watts[p.id] { group.watts = (group.watts ?? 0) + watts }
            groups[key] = group
        }

        var new = ResourceReport()
        new.groups = groups.values.sorted { $0.footprint > $1.footprint }
        new.services = raw.services
        new.blockers = raw.blockers
        new.swapUsed = raw.swapUsed
        new.swapTotal = raw.swapTotal
        new.swapToday = ledger.bytesToday
        new.swapCountingSince = ledger.countingSince
        new.pressure = raw.pressure
        let busy = Set(raw.blockers.filter { $0.kind != .caffeinate }.flatMap(\.pids))
        new.inUse = Set(new.groups.filter { !busy.isDisjoint(with: $0.pids) }.map(\.key.id))
        if new != report { report = new }
        let gone = stopping.subtracting(raw.procs.map(\.id))
        if !gone.isEmpty { stopping.subtract(gone) }

        applySlowdown()
        stopIdleServices()
        checkSwap(raw.swapCounter)

        if sampleAgain {
            sampleAgain = false
            sampleNow()
        }
    }

    // MARK: Stopping services

    func stop(_ service: DevService) {
        guard !stopping.contains(service.root) else { return }
        if requestStop(service) { record("Asked \(service.match.title) to stop, \(formatBytes(service.footprint)) in use") }
        checkStopped(service)
    }

    private func stopIdleServices() {
        for service in report?.services ?? [] where shouldAutoStop(service, enabled: autoStop, idleMinutes: idleMinutes) {
            if service.match.kind == .docker, frontApp?.hasSuffix("/Docker.app") == true { continue }
            guard requestStop(service) else { continue }
            let text = "Stopped \(service.match.title) after \(formatSpan(service.idleSeconds)) idle, \(formatBytes(service.footprint)) in use"
            record(text)
            notify(title: "\(service.match.title) stopped", body: "It was idle for \(formatSpan(service.idleSeconds)) and held \(formatBytes(service.footprint)) of memory.")
            checkStopped(service)
        }
    }

    private func requestStop(_ service: DevService) -> Bool {
        if service.match.kind == .docker {
            // Quitting the app lets Docker shut its virtual machine down cleanly.
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.docker.docker")
            return apps.map { $0.terminate() }.contains(true)
        }
        return ProcessSampler.askToQuit(service.root)
    }

    private func checkStopped(_ service: DevService) {
        // Docker needs longer because it shuts a virtual machine down.
        let wait: Double = service.match.kind == .docker ? 40 : 8
        watchExit(of: service.root)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stopWatching(service.root)
                if ProcessSampler.isAlive(service.root) {
                    self.message = "\(service.match.title) is still running. It may be finishing work or need to be stopped where you started it."
                }
                self.sampleNow()
            }
        }
    }

    /// Shows "Stopping" at once and takes the row away the moment the process ends.
    private func watchExit(of id: ProcID) {
        guard exitWatchers[id] == nil else { return }
        stopping.insert(id)
        let source = DispatchSource.makeProcessSource(identifier: id.pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.exited(id) } }
        exitWatchers[id] = source
        source.resume()
        // It may have ended before the watcher was ready.
        if !ProcessSampler.isAlive(id) { exited(id) }
    }

    private func exited(_ id: ProcID) {
        guard exitWatchers[id] != nil else { return }
        stopWatching(id)
        if var now = report {
            now.services.removeAll { $0.root == id }
            for i in now.blockers.indices { now.blockers[i].pids.removeAll { $0 == id } }
            now.blockers.removeAll { $0.pids.isEmpty }
            if now != report { report = now }
        }
        sampleNow()
    }

    private func stopWatching(_ id: ProcID) {
        exitWatchers.removeValue(forKey: id)?.cancel()
        if stopping.contains(id) { stopping.remove(id) }
    }

    // MARK: Quitting apps

    func runningApp(_ group: AppGroup) -> NSRunningApplication? {
        guard group.key.kind == .app else { return nil }
        return NSWorkspace.shared.runningApplications.first {
            $0.bundleURL?.path == group.key.id && $0.activationPolicy == .regular && $0 != .current
        }
    }

    /// The app can still ask about unsaved work.
    func quit(_ group: AppGroup) {
        guard let app = runningApp(group) else { return }
        let main = group.pids.first { $0.pid == app.processIdentifier }
        guard app.terminate() else { return }
        record("Asked \(group.key.name) to quit")
        guard let main else { return }
        watchExit(of: main)
        // It may be asking about unsaved work, so let the button be used again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            MainActor.assumeIsolated { self?.stopWatching(main) }
        }
    }

    // MARK: Sleep blockers

    /// Ends caffeinate only. The script or command it was started for keeps running.
    func release(_ blocker: SleepBlocker) {
        guard blocker.kind == .caffeinate else { return }
        let asked = blocker.pids.filter(ProcessSampler.askToQuit)
        if !asked.isEmpty { record("Released caffeinate \(blocker.reason)") }
        asked.forEach(watchExit)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            MainActor.assumeIsolated {
                asked.forEach { self?.stopWatching($0) }
                self?.sampleNow()
            }
        }
    }

    // MARK: Slowing apps on battery

    private var frontApp: String? { NSWorkspace.shared.frontmostApplication?.bundleURL?.path }

    private func powerChanged() {
        applySlowdown()
        if !slowApps.isEmpty { sampleNow() }
    }

    private func frontAppChanged() {
        guard !slowApps.isEmpty, battery.state.onBattery || !slowed.isEmpty else { return }
        applySlowdown() // restores the app that came to the front right away
    }

    private func applySlowdown() {
        guard !preview, let report else { return }
        let targets = slowdownTargets(groups: report.groups, chosen: slowApps, onBattery: battery.state.onBattery,
                                      frontApp: frontApp, inUse: report.inUse)
        guard !targets.isEmpty || !slowed.isEmpty else { return }
        let before = slowed

        // Find inherited slowdowns before forgetting which apps were slow.
        let inherited = inheritedSlowdown(procs: lastProcs, slowed: Set(slowed.keys), targets: Set(targets.keys))
        for id in inherited { _ = ProcessSampler.setSlow(id, false) }
        for id in slowed.keys where targets[id] == nil {
            _ = ProcessSampler.setSlow(id, false)
            slowed[id] = nil
        }
        // Read the flag now. The last sample can be a minute old, and the app
        // may have been restored since. One that something else slowed is left alone.
        for (id, app) in targets where slowed[id] == nil && !ProcessSampler.isSlowed(id.pid) {
            if ProcessSampler.setSlow(id, true) { slowed[id] = app }
        }

        guard slowed != before else { return }
        save(Array(slowed.keys), "slowedProcesses")
        let apps = Set(slowed.values)
        if apps != slowedApps { slowedApps = apps }
        // A program started after the last sample may have inherited the
        // slowdown of an app that was just restored. Look once more.
        if !Set(before.keys).isSubset(of: slowed.keys) { restoreChildren(of: Set(before.keys).subtracting(slowed.keys)) }
    }

    private func restoreChildren(of restored: Set<ProcID>) {
        let sampler = sampler
        let keep = Set(slowed.keys)
        queue.async {
            for id in inheritedSlowdown(procs: sampler.processes(), slowed: restored, targets: keep) {
                _ = ProcessSampler.setSlow(id, false)
            }
        }
    }

    /// Called when the app quits. Nothing may stay slow without the app running.
    func restoreEverything() {
        guard !preview, !slowed.isEmpty else { return }
        let ids = Set(slowed.keys)
        for id in ids { _ = ProcessSampler.setSlow(id, false) }
        for id in inheritedSlowdown(procs: sampler.processes(), slowed: ids, targets: []) { _ = ProcessSampler.setSlow(id, false) }
        slowed = [:]
        defaults.removeObject(forKey: "slowedProcesses")
    }

    /// If the app was killed, the processes it slowed are still on record.
    private func restoreAfterCrash() {
        let ids: [ProcID] = load("slowedProcesses") ?? []
        guard !ids.isEmpty else { return }
        for id in ids { _ = ProcessSampler.setSlow(id, false) }
        restoreChildren(of: Set(ids))
        defaults.removeObject(forKey: "slowedProcesses")
    }

    // MARK: Memory alerts

    private func checkSwap(_ counter: UInt64) {
        if let alert, Date().timeIntervalSince(alert.date) > 3600 { self.alert = nil }
        if let service = alert?.service, !ProcessSampler.isAlive(service.root) { alert = nil }
        guard let written = alarm.check(counter: counter, now: Date()), let report else { return }

        let service = report.services.first { $0.use == .idle && $0.footprint > 300 << 20 }
        let app = report.groups.first {
            $0.key.kind == .app && $0.key.id != frontApp && !report.inUse.contains($0.key.id) && runningApp($0) != nil
        }
        let advice: String
        if let service {
            advice = "Stopping \(service.match.title) frees the most: it holds \(formatBytes(service.footprint)) and is idle."
        } else if let app {
            advice = "Closing \(app.key.name) frees the most: it holds \(formatBytes(app.footprint))."
        } else {
            advice = "Close apps or tabs you are not using."
        }
        alert = MemoryAlert(written: written, advice: advice, service: service, date: Date())
        notify(title: "Memory is full", body: "macOS wrote \(formatBytes(written)) of swap to the SSD in 10 minutes. \(advice)")
    }

    func dismissAlert() { alert = nil }

    // MARK: Notifications and history

    func setNotifies(_ on: Bool) {
        guard on else { notifies = false; return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { [weak self] granted, _ in
            Task { @MainActor in
                self?.notifies = granted
                if !granted { self?.message = "Allow notifications for Battery Guard in System Settings, then turn this on again." }
            }
        }
    }

    private func notify(title: String, body: String) {
        guard notifies else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func record(_ text: String) {
        actions = Array(([ResourceAction(date: Date(), text: text)] + actions).prefix(30))
        save(actions, "resourceActions")
    }

    // MARK: Sample data for screenshots

    /// Made-up processes, so screenshots never show what runs on a real Mac.
    static func sample(battery: BatteryMonitor) -> ResourceMonitor {
        let monitor = ResourceMonitor(battery: battery, preview: true)
        let gb: UInt64 = 1 << 30, mb: UInt64 = 1 << 20
        func id(_ n: Int32) -> ProcID { ProcID(pid: n, start: UInt64(n)) }
        func app(_ path: String, _ name: String, _ count: Int32, _ size: UInt64, _ cpu: Double, _ written: UInt64) -> AppGroup {
            let first = Int32(size / mb % 1000) * 100
            return AppGroup(key: GroupKey(kind: .app, id: path, name: name), pids: (0..<count).map { id(first + $0) },
                            footprint: size, written: written, cpu: cpu, watts: cpu / 9)
        }
        var report = ResourceReport()
        report.groups = [
            app("/Applications/Safari.app", "Safari", 34, 5 * gb, 12, 3 * gb),
            app("/Applications/Docker.app", "Docker", 11, 3 * gb, 14, 4 * gb),
            app("/Applications/Xcode.app", "Xcode", 9, 2 * gb, 6, 900 * mb),
            app("/System/Applications/Music.app", "Music", 3, 420 * mb, 3, 120 * mb),
            app("/System/Applications/Notes.app", "Notes", 2, 160 * mb, 0, 4 * mb),
        ]
        func service(_ kind: ServiceKind, _ title: String, _ n: Int32, _ size: UInt64, _ port: Int?, _ use: DevService.Use, _ idle: Double) -> DevService {
            DevService(match: ServiceMatch(kind: kind, title: title), root: id(n), footprint: size, cpuSeconds: 17,
                       started: Date().addingTimeInterval(-5 * 3600), ports: port.map { [$0] } ?? [], use: use, idleSeconds: idle)
        }
        report.services = [
            service(.model, "Llama-3.1-8B-4bit", 900, 5 * gb, 8081, .idle, 1500),
            service(.docker, "Docker Desktop", 901, 3 * gb, nil, .busy("2 containers running"), 0),
            service(.web, "Vite", 902, 240 * mb, 5173, .busy("1 connection"), 0),
        ]
        report.blockers = [
            SleepBlocker(kind: .caffeinate, pids: [id(910)], name: "caffeinate", reason: "for build.sh", keepsDisplayOn: false,
                         since: Date().addingTimeInterval(-2400), forCommand: true),
            SleepBlocker(kind: .audio, pids: [id(911)], name: "Music", reason: "playing audio", keepsDisplayOn: false,
                         since: Date().addingTimeInterval(-600)),
        ]
        report.swapUsed = 6 * gb
        report.swapTotal = 8 * gb
        report.swapToday = 24 * gb
        report.pressure = 2
        report.inUse = ["/System/Applications/Music.app"]
        monitor.report = report
        monitor.autoStop = ["model:Llama-3.1-8B-4bit"]
        monitor.slowApps = ["/Applications/Safari.app"]
        monitor.actions = [ResourceAction(date: Date().addingTimeInterval(-5400), text: "Stopped Jupyter after 30 min idle, 610 MB in use")]
        return monitor
    }
}
