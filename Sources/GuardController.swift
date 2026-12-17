import AppKit
import Foundation
import ServiceManagement

// The root helper (helper/battery-shutdown.sh) does the shutting down. This
// class reads and writes its settings file, watches its countdown state,
// reads its log, and installs, updates or stops it through the macOS
// administrator password prompt.
@MainActor
final class GuardController: ObservableObject {
    static let label = "com.fluxydev.battery-shutdown"
    static let plistPath = "/Library/LaunchDaemons/\(label).plist"
    static let scriptPath = "/usr/local/libexec/battery-shutdown.sh"
    static let confDir = "/Library/Application Support/BatteryGuard"
    static let confPath = confDir + "/settings.conf"
    static let statePath = "/var/run/battery-guard.state"
    static let logPath = "/var/log/battery-shutdown.log"

    enum HelperStatus: Equatable {
        case notInstalled, needsUpdate, stopped, running
    }

    struct Countdown: Equatable {
        /// First the warning, then the open apps are asked to quit.
        enum Phase { case warning, landing }
        let deadline: Date
        let percent: Int
        var phase = Phase.warning
    }

    struct LogEvent: Identifiable, Equatable {
        enum Kind { case warning, cancelled, shutdown, slept, other }
        let id: Int
        let date: Date?
        let message: String
        let kind: Kind
    }

    @Published var enabled = true { didSet { if enabled != oldValue { save() } } }
    @Published var threshold = 20 { didSet { if threshold != oldValue { save() } } }
    @Published var grace = 60 { didSet { if grace != oldValue { save() } } }
    /// Runs the user's own script before an automatic shutdown.
    @Published var runsHook = false { didSet { if runsHook != oldValue { save() } } }
    @Published var hookTimeout = 30 { didSet { if hookTimeout != oldValue { save() } } }
    /// Asks the open apps to quit before the shutdown.
    @Published var closesApps = true { didSet { if closesApps != oldValue { save() } } }
    @Published var landingTimeout = 60 { didSet { if landingTimeout != oldValue { save() } } }
    /// Sleeps instead of shutting down when an app stays open.
    @Published var sleepsWhenUnsaved = true { didSet { if sleepsWhenUnsaved != oldValue { save() } } }
    @Published var coversWeakCharger = true { didSet { if coversWeakCharger != oldValue { save() } } }
    @Published var lidGuard = false { didSet { if lidGuard != oldValue { save() } } }
    @Published private(set) var snoozeUntil: Date?

    @Published private(set) var helperStatus = HelperStatus.notInstalled
    @Published private(set) var installedVersion: Int?
    @Published private(set) var countdown: Countdown?
    @Published private(set) var events: [LogEvent] = []
    @Published private(set) var busy = false
    @Published var lastError: String?
    @Published private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled

    let bundledVersion: Int?
    private var timer: Timer?
    private var loading = false
    private var ticks = 0
    private var logStamp: (Date, Int)?
    private let writer = SettingsWriter(path: confPath)

    var protecting: Bool {
        helperStatus == .running && enabled && !isSnoozed
    }

    var isSnoozed: Bool {
        guard let snoozeUntil else { return false }
        return snoozeUntil > Date()
    }

    init() {
        bundledVersion = Self.version(of: Bundle.main.path(forResource: "battery-shutdown", ofType: "sh", inDirectory: "helper"))
        load()
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // Lets macOS group this wakeup with others, which costs less power.
        timer?.tolerance = 0.5
    }

    // MARK: Settings

    private func load() {
        guard let text = try? String(contentsOfFile: Self.confPath, encoding: .utf8) else { return }
        var values: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let n = Int(parts[1]) { values[String(parts[0])] = n }
        }
        loading = true
        defer { loading = false }
        if let v = values["enabled"] { enabled = v == 1 }
        if let v = values["threshold"], (5...50).contains(v) { threshold = v }
        if let v = values["grace"], (10...600).contains(v) { grace = v }
        if let v = values["hook"] { runsHook = v == 1 }
        if let v = values["hook_timeout"], (5...120).contains(v) { hookTimeout = v }
        if let v = values["landing"] { closesApps = v == 1 }
        if let v = values["landing_timeout"], (10...300).contains(v) { landingTimeout = v }
        if let v = values["unsaved_sleeps"] { sleepsWhenUnsaved = v == 1 }
        if let v = values["weak_charger"] { coversWeakCharger = v == 1 }
        if let v = values["lid_guard"] { lidGuard = v == 1 }
        if let v = values["snooze_until"], v > 0 { snoozeUntil = Date(timeIntervalSince1970: TimeInterval(v)) }
    }

    private func save() {
        guard !loading else { return }
        let snooze = isSnoozed ? Int(snoozeUntil!.timeIntervalSince1970) : 0
        let text = "enabled=\(enabled ? 1 : 0)\nthreshold=\(threshold)\ngrace=\(grace)\nsnooze_until=\(snooze)\nhook=\(runsHook ? 1 : 0)\nhook_timeout=\(hookTimeout)\n"
            + "landing=\(closesApps ? 1 : 0)\nlanding_timeout=\(landingTimeout)\nunsaved_sleeps=\(sleepsWhenUnsaved ? 1 : 0)\n"
            + "weak_charger=\(coversWeakCharger ? 1 : 0)\nlid_guard=\(lidGuard ? 1 : 0)\n"
        writer.save(text) { [weak self] error in
            Task { @MainActor in self?.lastError = "Could not save settings: \(error.localizedDescription)" }
        }
    }

    /// Waits for a change that is still being saved. Called when the app quits.
    func finishSaving() { writer.finish() }

    var canSaveSettings: Bool { FileManager.default.isWritableFile(atPath: Self.confDir) }

    func snooze(minutes: Int) {
        snoozeUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
        save()
    }

    func resume() {
        snoozeUntil = nil
        save()
    }

    // MARK: Script before shutdown

    static let hookPath = NSHomeDirectory() + "/Library/Application Support/BatteryGuard/before-shutdown.sh"

    private static let hookTemplate = """
    #!/bin/zsh
    # Battery Guard runs this as you, just before it shuts the Mac down.
    # It has a time limit, set in the app. Output goes to
    # ~/Library/Logs/BatteryGuard-before-shutdown.log
    #
    # Examples. Remove the # to use one:
    # docker ps -q | xargs docker stop --time 10
    # cd ~/code/my-project && git stash push --include-untracked --message "Battery Guard"

    """

    /// Opens the script for editing and creates it first if there is none.
    func editHook() {
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: Self.hookPath) {
                try fm.createDirectory(atPath: (Self.hookPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try Self.hookTemplate.write(toFile: Self.hookPath, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Self.hookPath)
            }
        } catch {
            lastError = "Could not create the script: \(error.localizedDescription)"
            return
        }
        NSWorkspace.shared.open([URL(fileURLWithPath: Self.hookPath)],
                                withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Polling

    // Setting a published value redraws the menu bar item even when the value
    // is the same, so everything here is set only when it changed.
    private func poll() {
        let now = Self.readCountdown()
        let countdownChanged = now != countdown
        if countdownChanged { countdown = now }
        if snoozeUntil != nil, !isSnoozed { snoozeUntil = nil }
        if countdownChanged || ticks % 5 == 0 { readLog() }
        // This starts launchctl, so it runs twice a minute only.
        if ticks % 15 == 0 { refreshHelperStatus() }
        ticks += 1
    }

    private static func readCountdown() -> Countdown? {
        guard let text = try? String(contentsOfFile: statePath, encoding: .utf8) else { return nil }
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 3, parts[0] == "countdown" || parts[0] == "landing",
              let deadline = TimeInterval(parts[1]), let pct = Int(parts[2])
        else { return nil }
        return Countdown(deadline: Date(timeIntervalSince1970: deadline), percent: pct,
                         phase: parts[0] == "landing" ? .landing : .warning)
    }

    func refreshHelperStatus() {
        let fm = FileManager.default
        let version = Self.version(of: Self.scriptPath)
        let status: HelperStatus
        if !fm.fileExists(atPath: Self.plistPath) || !fm.fileExists(atPath: Self.scriptPath) {
            status = .notInstalled
        } else if version != bundledVersion || !fm.fileExists(atPath: Self.confPath) {
            status = .needsUpdate
        } else {
            status = Self.helperLoaded() ? .running : .stopped
        }
        if version != installedVersion { installedVersion = version }
        if status != helperStatus { helperStatus = status }
    }

    private static func helperLoaded() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["print", "system/\(label)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private static func version(of path: String?) -> Int? {
        guard let path, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("VERSION=") {
            return Int(line.dropFirst("VERSION=".count))
        }
        return 1 // the first script had no version line
    }

    // MARK: Activity log

    private func readLog() {
        let attributes = try? FileManager.default.attributesOfItem(atPath: Self.logPath)
        let stamp = (attributes?[.modificationDate] as? Date ?? .distantPast, attributes?[.size] as? Int ?? -1)
        if let logStamp, logStamp == stamp { return }
        logStamp = stamp
        guard let text = try? String(contentsOfFile: Self.logPath, encoding: .utf8) else {
            if !events.isEmpty { events = [] }
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var parsed: [LogEvent] = []
        // shutdown(8) wrote \r and bell characters into older logs.
        let junk = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        for (i, raw) in text.components(separatedBy: .newlines).enumerated() {
            let line = raw.trimmingCharacters(in: junk)
            // shutdown(8) prints these itself. They repeat the line before them.
            if line.isEmpty || line == "Shutdown NOW!" || line.hasPrefix("System shutdown time") { continue }
            var date: Date?
            var message = line
            if line.count > 20, let d = formatter.date(from: String(line.prefix(19))) {
                date = d
                message = String(line.dropFirst(20))
            }
            let kind: LogEvent.Kind =
                message.contains("Shutting down now") ? .shutdown :
                message.contains("Sleeping instead") ? .slept :
                message.contains("cancelled") ? .cancelled :
                message.contains("Shutting down in") ? .warning : .other
            if message.contains("DRY_RUN") { continue }
            parsed.append(LogEvent(id: i, date: date, message: message, kind: kind))
        }
        let latest = Array(parsed.reversed().prefix(200))
        if latest != events { events = latest }
    }

    var lastShutdown: LogEvent? { events.first { $0.kind == .shutdown } }

    /// Automatic shutdowns and sleeps. Counts one per half hour, because the
    /// Mac can wake up and try again, and leaves out old lines without a date.
    var drainsAvoided: Int {
        var last = Date.distantPast
        return events.filter { $0.kind == .shutdown || $0.kind == .slept }.compactMap(\.date).sorted()
            .reduce(0) { count, date in
                defer { last = date }
                return date.timeIntervalSince(last) > 1800 ? count + 1 : count
            }
    }

    // MARK: Install, update, stop, remove

    func installHelper() {
        guard let dir = Bundle.main.resourcePath.map({ $0 + "/helper" }) else { return }
        runAsAdmin(script: dir + "/install.sh", args: [NSUserName()],
                   prompt: "Battery Guard needs your password to install its shutdown helper.")
    }

    func stopHelper() {
        guard let dir = Bundle.main.resourcePath.map({ $0 + "/helper" }) else { return }
        runAsAdmin(script: dir + "/stop.sh", args: [],
                   prompt: "Battery Guard needs your password to stop its shutdown helper.")
    }

    func removeHelper() {
        guard let dir = Bundle.main.resourcePath.map({ $0 + "/helper" }) else { return }
        runAsAdmin(script: dir + "/uninstall.sh", args: [],
                   prompt: "Battery Guard needs your password to remove its shutdown helper.")
    }

    private func runAsAdmin(script: String, args: [String], prompt: String) {
        func quoted(_ s: String) -> String {
            "quoted form of \"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let command = (["\"/bin/sh\"", quoted(script)] + args.map(quoted)).joined(separator: " & \" \" & ")
        let source = "do shell script \(command) with administrator privileges with prompt \"\(prompt)\""

        busy = true
        lastError = nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice
        process.terminationHandler = { p in
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let status = p.terminationStatus
            Task { @MainActor in
                self.busy = false
                if status != 0 && !err.contains("-128") {
                    self.lastError = err.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.load()
                self.refreshHelperStatus()
            }
        }
        do { try process.run() } catch {
            busy = false
            lastError = error.localizedDescription
        }
    }

    // MARK: Open at login

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = "Could not change Open at login: \(error.localizedDescription)"
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }
}

/// Writes the settings file in the background so controls never wait for the
/// disk. Dragging the slider saves on every step, so only the newest text that
/// is still waiting gets written.
final class SettingsWriter: @unchecked Sendable {
    private let path: String
    private let queue = DispatchQueue(label: "com.fluxydev.batteryguard.settings", qos: .userInitiated)
    private let lock = NSLock()
    private var waiting: String?

    init(path: String) { self.path = path }

    func save(_ text: String, onError: @escaping @Sendable (Error) -> Void) {
        lock.withLock { waiting = text }
        queue.async { [self] in
            guard let text = lock.withLock({ () -> String? in defer { waiting = nil }; return waiting }) else { return }
            // Not writable means the helper is not installed. The page says so.
            guard FileManager.default.isWritableFile(atPath: (path as NSString).deletingLastPathComponent) else { return }
            do { try text.write(toFile: path, atomically: true, encoding: .utf8) } catch { onError(error) }
        }
    }

    func finish() { queue.sync {} }
}
