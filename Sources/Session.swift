import AppKit
import Foundation

/// Where Battery Guard keeps its own files. Everything in here can name private
/// folders and commands, so only the user may read it.
enum Store {
    static let folder: String = ProcessInfo.processInfo.environment["BGUARD_HOME"]
        ?? NSHomeDirectory() + "/Library/Application Support/BatteryGuard"
    static let state = folder + "/State"
    static let toolPath = folder + "/bin/bguard"

    static func write<T: Encodable>(_ value: T, _ name: String) throws {
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = state + "/" + name, draft = state + "/." + name + ".\(getpid())"
        let data = try JSONEncoder().encode(value)
        guard FileManager.default.createFile(atPath: draft, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(draft, path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func read<T: Decodable>(_ name: String) -> T? {
        FileManager.default.contents(atPath: state + "/" + name).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    static func remove(_ name: String) { try? FileManager.default.removeItem(atPath: state + "/" + name) }

    /// A small script that runs this app as the `bguard` command. The helper
    /// uses it too, to close apps before a shutdown.
    static func installTool() {
        guard let program = Bundle.main.executablePath, Bundle.main.bundlePath.hasSuffix(".app") else { return }
        let text = "#!/bin/sh\n# Written by Battery Guard each time it opens.\nexec \(shellQuoted(program)) --cli \"$@\"\n"
        if (try? String(contentsOfFile: toolPath, encoding: .utf8)) == text { return }
        try? FileManager.default.createDirectory(atPath: folder + "/bin", withIntermediateDirectories: true)
        try? text.write(toFile: toolPath, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolPath)
    }

    /// Opens a command in a new Terminal window, where it can be seen and stopped.
    static func openInTerminal(title: String, directory: String, environment: [String: String], arguments: [String]) throws {
        let dir = folder + "/Start"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = "\(dir)/\(UUID().uuidString).command"
        let script = restartScript(title: title, directory: directory, environment: environment, arguments: arguments)
        guard FileManager.default.createFile(atPath: path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        NSWorkspace.shared.open([URL(fileURLWithPath: path)],
                                withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - What was open

struct SavedSession: Codable, Equatable {
    struct SavedService: Codable, Equatable {
        var title: String
        var directory: String
        var environment: [String: String]
        var arguments: [String]
    }

    static let file = "session.json"
    static let longestAge = 7.0 * 86400

    var date: Date
    var percent: Int?
    /// Paths of the apps that were open.
    var apps: [String] = []
    var containers: [String] = []
    var dockerApp: String?
    var services: [SavedService] = []

    var isEmpty: Bool { apps.isEmpty && containers.isEmpty && services.isEmpty }

    /// Reads what is open now. Nothing is stopped.
    static func capture() -> SavedSession {
        var session = SavedSession(date: Date(), percent: BatteryMonitor.level()?.percent)
        session.apps = Landing.apps().compactMap { $0.bundleURL?.path }
        let raw = ProcessSampler().sample()
        let keepers = Set(JobStore.all().map(\.keeper.pid))
        for service in raw.services {
            if service.match.kind == .docker {
                guard let path = raw.procs.first(where: { $0.id == service.root })?.path, let app = outermostApp(in: path) else { continue }
                session.dockerApp = app
                session.containers = ProcessSampler.docker(app: app, ["ps", "--format", "{{.Names}}"]) ?? []
                continue
            }
            guard service.match.kind != .adb, let proc = raw.procs.first(where: { $0.id == service.root }) else { continue }
            // Servers inside an app come back with the app, and jobs have their own list.
            if groupKey(for: proc).kind == .app || keepers.contains(proc.ppid) { continue }
            guard let info = ProcessSampler.launchInfo(of: service.root.pid) else { continue }
            session.services.append(SavedService(title: service.match.title, directory: info.directory,
                                                 environment: info.environment, arguments: info.arguments))
        }
        return session
    }

    /// A second attempt finds fewer apps open, so keep the ones from the first.
    func merged(with old: SavedSession?) -> SavedSession {
        guard let old, date.timeIntervalSince(old.date) < 12 * 3600 else { return self }
        var result = self
        result.apps = old.apps + apps.filter { !old.apps.contains($0) }
        result.containers = old.containers + containers.filter { !old.containers.contains($0) }
        result.dockerApp = dockerApp ?? old.dockerApp
        result.services = old.services + services.filter { !old.services.contains($0) }
        return result
    }

    var summary: String {
        var parts: [String] = []
        if !apps.isEmpty { parts.append(apps.count == 1 ? "1 app" : "\(apps.count) apps") }
        if !containers.isEmpty { parts.append(containers.count == 1 ? "1 container" : "\(containers.count) containers") }
        parts += services.map(\.title)
        return parts.joined(separator: ", ")
    }

    /// Opens what is not open yet. Waits for Docker, so call it off the main thread.
    func restore() -> [String] {
        var problems: [String] = []
        let open = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path })
        let group = DispatchGroup()
        let lock = NSLock()
        for path in apps where !open.contains(path) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            group.enter()
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration) { _, error in
                if error != nil { lock.withLock { problems.append("\((path as NSString).lastPathComponent) did not open.") } }
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 30)

        let running = Set(ProcessSampler().sample().services.compactMap { ProcessSampler.launchInfo(of: $0.root.pid) }.map { $0.directory + "\n" + $0.arguments.joined(separator: "\n") })
        for service in services where !running.contains(service.directory + "\n" + service.arguments.joined(separator: "\n")) {
            do {
                try Store.openInTerminal(title: service.title, directory: service.directory,
                                         environment: service.environment, arguments: service.arguments)
            } catch { lock.withLock { problems.append("\(service.title) did not start.") } }
        }

        if let dockerApp, !containers.isEmpty {
            if !open.contains(dockerApp) {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: dockerApp), configuration: configuration)
            }
            let end = Date().addingTimeInterval(120)
            while ProcessSampler.docker(app: dockerApp, ["info", "--format", "ok"]) == nil, Date() < end { sleep(3) }
            if ProcessSampler.docker(app: dockerApp, ["start", "--"] + containers, timeout: 60) == nil {
                lock.withLock { problems.append("Some containers did not start.") }
            }
        }
        return lock.withLock { problems }
    }
}

// MARK: - Closing apps

enum Landing {
    /// Closing a terminal asks about every running command, and it has no
    /// documents to save. It is left for the shutdown itself.
    static let terminals: Set = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
                                 "dev.warp.Warp-Stable", "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper"]
    static let docker = "com.docker.docker"

    /// The apps that are asked to quit.
    static func apps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular, app.processIdentifier != getpid(), let id = app.bundleIdentifier else { return false }
            return id != "com.apple.finder" && id != "com.fluxydev.batteryguard" && id != docker && !terminals.contains(id)
        }
    }

    /// Asks every app to quit and waits. Returns the names of those still open.
    static func closeApps(only: Set<String>? = nil, until end: Date) -> [String] {
        func allowed(_ app: NSRunningApplication) -> Bool { only.map { $0.contains(app.bundleIdentifier ?? "") } ?? true }
        func alive(_ app: NSRunningApplication) -> Bool { kill(app.processIdentifier, 0) == 0 }
        // Quitting lets Docker stop its containers properly. It holds no
        // documents, so a slow Docker does not count as unsaved work.
        NSRunningApplication.runningApplications(withBundleIdentifier: docker).filter(allowed).forEach { $0.terminate() }
        let asked = apps().filter(allowed)
        asked.forEach { $0.terminate() }
        while asked.contains(where: alive), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        return asked.filter(alive).map { $0.localizedName ?? "An app" }
    }
}
