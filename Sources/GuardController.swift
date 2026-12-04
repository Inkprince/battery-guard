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
        let deadline: Date
        let percent: Int
    }

    struct LogEvent: Identifiable {
        enum Kind { case warning, cancelled, shutdown, other }
        let id: Int
        let date: Date?
        let message: String
        let kind: Kind
    }

    @Published var enabled = true { didSet { if enabled != oldValue { save() } } }
    @Published var threshold = 20 { didSet { if threshold != oldValue { save() } } }
    @Published var grace = 60 { didSet { if grace != oldValue { save() } } }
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
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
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
        if let v = values["snooze_until"], v > 0 { snoozeUntil = Date(timeIntervalSince1970: TimeInterval(v)) }
    }

    private func save() {
        guard !loading, FileManager.default.isWritableFile(atPath: Self.confDir) else { return }
        let snooze = isSnoozed ? Int(snoozeUntil!.timeIntervalSince1970) : 0
        let text = "enabled=\(enabled ? 1 : 0)\nthreshold=\(threshold)\ngrace=\(grace)\nsnooze_until=\(snooze)\n"
        do {
            try text.write(toFile: Self.confPath, atomically: true, encoding: .utf8)
        } catch {
            lastError = "Could not save settings: \(error.localizedDescription)"
        }
    }

    var canSaveSettings: Bool { FileManager.default.isWritableFile(atPath: Self.confDir) }

    func snooze(minutes: Int) {
        snoozeUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
        save()
    }

    func resume() {
        snoozeUntil = nil
        save()
    }

    // MARK: Polling

    private func poll() {
        countdown = Self.readCountdown()
        if ticks % 5 == 0 {
            refreshHelperStatus()
            readLog()
            if snoozeUntil != nil, !isSnoozed { snoozeUntil = nil }
        }
        ticks += 1
    }

    private static func readCountdown() -> Countdown? {
        guard let text = try? String(contentsOfFile: statePath, encoding: .utf8) else { return nil }
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 3, parts[0] == "countdown",
              let deadline = TimeInterval(parts[1]), let pct = Int(parts[2])
        else { return nil }
        return Countdown(deadline: Date(timeIntervalSince1970: deadline), percent: pct)
    }

    func refreshHelperStatus() {
        let fm = FileManager.default
        installedVersion = Self.version(of: Self.scriptPath)
        if !fm.fileExists(atPath: Self.plistPath) || !fm.fileExists(atPath: Self.scriptPath) {
            helperStatus = .notInstalled
        } else if installedVersion != bundledVersion || !fm.fileExists(atPath: Self.confPath) {
            helperStatus = .needsUpdate
        } else {
            helperStatus = Self.helperLoaded() ? .running : .stopped
        }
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
        guard let text = try? String(contentsOfFile: Self.logPath, encoding: .utf8) else {
            events = []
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
                message.contains("cancelled") ? .cancelled :
                message.contains("Shutting down in") ? .warning : .other
            if message.contains("DRY_RUN") { continue }
            parsed.append(LogEvent(id: i, date: date, message: message, kind: kind))
        }
        events = Array(parsed.reversed().prefix(200))
    }

    var lastShutdown: LogEvent? { events.first { $0.kind == .shutdown } }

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
