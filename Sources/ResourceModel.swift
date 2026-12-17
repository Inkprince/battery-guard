import Foundation

// Decisions about processes: how they group into apps, which are developer
// services, how long a service has been idle, how much has been swapped, and
// when to warn. Nothing here calls the system, so it can be tested directly
// (scripts/test-resources.sh).

/// Process IDs are reused, so a process is identified by its ID and start time.
struct ProcID: Hashable, Codable {
    let pid: Int32
    let start: UInt64
}

struct ProcSample: Equatable {
    var id: ProcID
    var ppid: Int32
    var name: String
    var path: String
    var args: [String] = []
    /// Path of the app macOS holds responsible, for system services that do an app's work.
    var ownerPath: String?
    var footprint: UInt64 = 0
    var written: UInt64 = 0
    var cpuSeconds: Double = 0
    /// Energy used since it started, in joules. Covers the CPU, not the GPU.
    var joules: Double = 0
    /// Slowed down from outside with the background policy.
    var slowed = false

    var pid: Int32 { id.pid }
}

// MARK: - Grouping into apps

struct GroupKey: Hashable {
    enum Kind { case app, tool, system }
    let kind: Kind
    /// Bundle path for apps, process name for tools.
    let id: String
    let name: String
}

func groupKey(for p: ProcSample) -> GroupKey {
    let path = p.ownerPath ?? p.path
    // Apple's own Python is inside Xcode.app, but a script it runs is not Xcode.
    let isInterpreter = path.contains("/Python.framework/") || path.contains("/Python3.framework/")
    if !isInterpreter, let bundle = outermostApp(in: path), !path.hasPrefix("/System/Library/") {
        let name = (bundle as NSString).lastPathComponent
        return GroupKey(kind: .app, id: bundle, name: String(name.dropLast(4)))
    }
    for prefix in ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"] where path.hasPrefix(prefix) {
        return GroupKey(kind: .system, id: "macOS", name: "macOS")
    }
    return GroupKey(kind: .tool, id: p.name, name: p.name)
}

func outermostApp(in path: String) -> String? {
    guard let range = path.range(of: ".app/") else { return nil }
    return String(path[..<range.lowerBound]) + ".app"
}

struct AppGroup: Identifiable, Equatable {
    let key: GroupKey
    var pids: [ProcID] = []
    var footprint: UInt64 = 0
    var written: UInt64 = 0
    /// Share of one core, in percent. Nil until two samples exist.
    var cpu: Double?
    /// CPU power since the previous sample. Nil until two samples exist.
    var watts: Double?

    var id: GroupKey { key }
}

// MARK: - Developer services

enum ServiceKind: String {
    case model, docker, web, adb

    var label: String {
        switch self {
        case .model: "Model server"
        case .docker: "Containers"
        case .web: "Dev server"
        case .adb: "Android debug bridge"
        }
    }
}

struct ServiceMatch: Equatable {
    let kind: ServiceKind
    let title: String
    /// Stays the same when the service restarts, so auto-stop choices stick.
    var key: String { kind.rawValue + ":" + title }
}

/// Looks at the program that is running, never only at the arguments, so
/// `grep mlx_lm.server` in a shell does not count as a model server.
func classifyService(name: String, path: String, args: [String]) -> ServiceMatch? {
    let program = (path as NSString).lastPathComponent.lowercased()
    let rest = Array(args.dropFirst())
    let words = rest.map { ($0 as NSString).lastPathComponent }

    func value(after flags: String...) -> String? {
        for (i, arg) in rest.enumerated() {
            for flag in flags {
                if arg == flag, i + 1 < rest.count { return rest[i + 1] }
                if arg.hasPrefix(flag + "=") { return String(arg.dropFirst(flag.count + 1)) }
            }
        }
        return nil
    }
    func model(_ fallback: String) -> ServiceMatch {
        let file = value(after: "--model", "-m", "--model-path").map { ($0 as NSString).lastPathComponent }
        return ServiceMatch(kind: .model, title: file.flatMap { $0.isEmpty ? nil : $0 } ?? fallback)
    }

    if program == "adb", rest.contains("fork-server") || rest.contains("server") {
        return ServiceMatch(kind: .adb, title: "adb")
    }
    if program == "ollama", rest.first == "serve" || rest.first == "runner" {
        return ServiceMatch(kind: .model, title: "Ollama")
    }
    if program == "llama-server" { return model("llama.cpp") }
    // Next.js renames its own process.
    if name.hasPrefix("next-server") || args.first?.hasPrefix("next-server") == true { return ServiceMatch(kind: .web, title: "Next.js") }

    if program.hasPrefix("python") {
        // Servers are started with -m, through a script, or from -c code that
        // imports them. Reading the import covers wrappers around mlx_lm.
        let module = rest.firstIndex(of: "-m").flatMap { $0 + 1 < rest.count ? rest[$0 + 1] : nil }
        let code = rest.firstIndex(of: "-c").flatMap { $0 + 1 < rest.count ? rest[$0 + 1] : nil } ?? ""
        if module == "mlx_lm.server" || words.contains("mlx_lm.server") || code.contains("from mlx_lm.server import") {
            // -m names the module here, so only --model is the model.
            let file = value(after: "--model").map { ($0 as NSString).lastPathComponent }
            return ServiceMatch(kind: .model, title: file ?? "MLX")
        }
        if module?.hasPrefix("vllm") == true || words.contains("vllm") {
            return ServiceMatch(kind: .model, title: value(after: "--model").map { ($0 as NSString).lastPathComponent } ?? "vLLM")
        }
        for server in ["uvicorn", "gunicorn", "hypercorn"] where module == server || words.contains(server) {
            let app = rest.first { $0.range(of: #"^[A-Za-z_][\w.]*:[A-Za-z_]\w*$"#, options: .regularExpression) != nil }
            let package = app?.split(whereSeparator: { $0 == "." || $0 == ":" }).first.map(String.init)
            return ServiceMatch(kind: .web, title: package ?? server)
        }
        if module == "http.server" { return ServiceMatch(kind: .web, title: "Python http.server") }
        if words.contains("manage.py"), rest.contains("runserver") { return ServiceMatch(kind: .web, title: "Django") }
        if module == "flask" || words.contains("flask"), rest.contains("run") { return ServiceMatch(kind: .web, title: "Flask") }
        if words.contains(where: { $0.hasPrefix("jupyter") }) || module?.hasPrefix("jupyter") == true {
            return ServiceMatch(kind: .web, title: "Jupyter")
        }
    }

    if program == "node" || program == "bun" || program == "deno" {
        let script = words.first { !$0.hasPrefix("-") }?.replacingOccurrences(of: #"\.(c|m)?js$"#, with: "", options: .regularExpression)
        switch script {
        case "vite" where !rest.contains("build"): return ServiceMatch(kind: .web, title: "Vite")
        case "next" where rest.contains("dev") || rest.contains("start"): return ServiceMatch(kind: .web, title: "Next.js")
        case "astro" where rest.contains("dev"): return ServiceMatch(kind: .web, title: "Astro")
        case "nuxt", "nuxi": return rest.contains("dev") ? ServiceMatch(kind: .web, title: "Nuxt") : nil
        case "storybook" where rest.contains("dev"): return ServiceMatch(kind: .web, title: "Storybook")
        case "expo" where rest.contains("start"): return ServiceMatch(kind: .web, title: "Expo")
        case "webpack-dev-server": return ServiceMatch(kind: .web, title: "webpack")
        case "webpack" where rest.contains("serve"): return ServiceMatch(kind: .web, title: "webpack")
        default: return nil
        }
    }
    return nil
}

/// Everything started by a process, including itself.
func processTree(root: Int32, in procs: [ProcSample]) -> [ProcSample] {
    var children: [Int32: [ProcSample]] = [:]
    for p in procs where p.pid != p.ppid { children[p.ppid, default: []].append(p) }
    var result = procs.filter { $0.pid == root }
    var seen: Set<Int32> = [root]
    var next = [root]
    while let pid = next.popLast() {
        for child in children[pid] ?? [] where seen.insert(child.pid).inserted {
            result.append(child)
            next.append(child.pid)
        }
    }
    return result
}

struct DevService: Identifiable, Equatable {
    /// How the service shows it is being used right now.
    enum Use: Equatable {
        case idle
        case busy(String)
        case unknown(String)
    }

    let match: ServiceMatch
    /// The topmost process of the service. Stopping it stops the rest.
    let root: ProcID
    var footprint: UInt64
    var cpuSeconds: Double
    var started: Date
    var ports: [Int]
    var use: Use
    var idleSeconds: Double = 0
    /// CPU power since the previous sample, including everything it started.
    var watts: Double = 0

    var id: ProcID { root }
}

/// Adds up how long each service has been idle. Any use resets it to zero.
struct IdleTracker {
    /// Below this share of one core a server is only keeping itself alive.
    static let cpuLimit = 1.0
    /// Time the Mac spent asleep between two samples must not count as idle.
    static let longestStep = 120.0

    private var idle: [ProcID: Double] = [:]

    mutating func update(_ id: ProcID, inUse: Bool, elapsed: Double) -> Double {
        let total = inUse ? 0 : (idle[id] ?? 0) + min(max(0, elapsed), Self.longestStep)
        idle[id] = total
        return total
    }

    mutating func keep(only ids: Set<ProcID>) {
        idle = idle.filter { ids.contains($0.key) }
    }
}

func shouldAutoStop(_ service: DevService, enabled: Set<String>, idleMinutes: Int) -> Bool {
    service.use == .idle && enabled.contains(service.match.key) && service.idleSeconds >= Double(idleMinutes * 60)
}

// MARK: - Slowing apps down on battery

/// The processes that should be slow right now.
func slowdownTargets(groups: [AppGroup], chosen: Set<String>, onBattery: Bool,
                     frontApp: String?, inUse: Set<String>) -> [ProcID: String] {
    guard onBattery else { return [:] }
    var targets: [ProcID: String] = [:]
    for group in groups where group.key.kind == .app && chosen.contains(group.key.id) {
        if group.key.id == frontApp || inUse.contains(group.key.id) { continue }
        for id in group.pids { targets[id] = group.key.id }
    }
    return targets
}

/// Programs started by a slowed app inherit the slowdown and would keep it
/// after the app is restored. Builds started from an editor must not.
func inheritedSlowdown(procs: [ProcSample], slowed: Set<ProcID>, targets: Set<ProcID>) -> [ProcID] {
    let byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    return procs.filter { p in
        guard p.slowed, !slowed.contains(p.id), !targets.contains(p.id) else { return false }
        var parent = byPid[p.ppid]
        var hops = 0
        while let current = parent, hops < 64 {
            if slowed.contains(current.id) { return true }
            parent = current.ppid == current.pid ? nil : byPid[current.ppid]
            hops += 1
        }
        return false
    }.map(\.id)
}

// MARK: - Swap

/// Turns the kernel's since-startup swap counter into bytes written per day.
struct SwapLedger: Codable, Equatable {
    private(set) var boot: Double = 0
    private(set) var lastCounter: UInt64 = 0
    private(set) var day = ""
    private(set) var bytesToday: UInt64 = 0
    /// Set when counting began partway through the day.
    private(set) var countingSince: Date?

    mutating func record(counter: UInt64, boot newBoot: Date, now: Date, calendar: Calendar = .current) {
        let c = calendar.dateComponents([.year, .month, .day], from: now)
        let today = "\(c.year!)-\(c.month!)-\(c.day!)"
        let bootStamp = newBoot.timeIntervalSince1970
        // The boot time drifts a little when the clock is corrected.
        let sameBoot = abs(bootStamp - boot) < 60 && counter >= lastCounter
        let bootedToday = calendar.isDate(newBoot, inSameDayAs: now)

        if day.isEmpty {
            bytesToday = bootedToday ? counter : 0
            countingSince = bootedToday ? nil : now
        } else {
            // After a restart the counter starts again from zero.
            let delta = sameBoot ? counter - lastCounter : counter
            if day == today {
                bytesToday += delta
            } else {
                bytesToday = bootedToday ? counter : delta
                countingSince = nil
            }
        }
        boot = bootStamp
        lastCounter = counter
        day = today
    }
}

/// Warns when swap is being written fast, at most once an hour.
struct SwapAlarm {
    static let window = 600.0
    static let limit: UInt64 = 2 << 30
    static let quiet = 3600.0

    private var history: [(Date, UInt64)] = []
    private var lastWarning: Date?

    /// Returns the bytes written in the last ten minutes when a warning is due.
    mutating func check(counter: UInt64, now: Date) -> UInt64? {
        if let last = history.last, counter < last.1 { history = [] }
        history.append((now, counter))
        history.removeAll { now.timeIntervalSince($0.0) > Self.window }
        guard let first = history.first else { return nil }
        let written = counter - first.1
        guard written >= Self.limit else { return nil }
        if let lastWarning, now.timeIntervalSince(lastWarning) < Self.quiet { return nil }
        lastWarning = now
        return written
    }
}

// MARK: - Sleep blockers

struct SleepBlocker: Identifiable, Equatable {
    enum Kind { case caffeinate, audio, app }
    var kind: Kind
    var pids: [ProcID]
    var name: String
    var reason: String
    var keepsDisplayOn: Bool
    var since: Date
    /// True when a command or script asked for it and may still be working.
    var forCommand = false

    var id: String { "\(name)|\(reason)|\(pids.first?.pid ?? 0)" }
}

/// Scripts often start one caffeinate each, and an app can hold several locks
/// at once. Show one line per script and one line per app.
func mergeBlockers(_ list: [SleepBlocker]) -> [SleepBlocker] {
    var order: [String] = []
    var merged: [String: SleepBlocker] = [:]
    for b in list {
        let key = b.kind == .caffeinate ? "\(b.name)|\(b.reason)" : b.name
        if var old = merged[key] {
            for id in b.pids where !old.pids.contains(id) { old.pids.append(id) }
            if !old.reason.components(separatedBy: ", ").contains(b.reason) { old.reason += ", " + b.reason }
            if b.kind == .audio { old.kind = .audio }
            old.keepsDisplayOn = old.keepsDisplayOn || b.keepsDisplayOn
            old.since = min(old.since, b.since)
            old.forCommand = old.forCommand || b.forCommand
            merged[key] = old
        } else {
            order.append(key)
            merged[key] = b
        }
    }
    return order.compactMap { merged[$0] }.sorted { $0.since < $1.since }
}

/// Turns caffeinate's own description into a short reason.
func caffeinateReason(details: String, waitingFor: String?) -> (text: String, forCommand: Bool) {
    if let open = details.range(of: "on behalf of '"), let close = details.range(of: "' (pid", range: open.upperBound..<details.endIndex) {
        let command = String(details[open.upperBound..<close.lowerBound])
        return ("for \((command as NSString).lastPathComponent)", true)
    }
    if details.contains("on behalf of Process ID") { return ("until \(waitingFor ?? "another process") exits", true) }
    if let range = details.range(of: #"\d+ secs"#, options: .regularExpression),
       let seconds = Double(details[range].dropLast(5)) {
        return ("for \(formatSpan(seconds))", false)
    }
    return ("until someone stops it", false)
}

// MARK: - Text

func formatBytes(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1_048_576
    if mb >= 10_240 { return String(format: "%.0f GB", mb / 1024) }
    if mb >= 1000 { return String(format: "%.1f GB", mb / 1024) }
    return String(format: "%.0f MB", mb)
}

func formatSpan(_ seconds: Double) -> String {
    let minutes = Int(seconds / 60)
    if minutes < 1 { return "under a minute" }
    if minutes < 60 { return "\(minutes) min" }
    return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
}
