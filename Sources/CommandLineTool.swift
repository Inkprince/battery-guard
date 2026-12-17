import AppKit
import Foundation

/// The `bguard` command. It is the app's own program started with --cli.
enum CommandLineTool {
    static let help = """
    bguard, the Battery Guard command

      bguard run [options] -- command ...   Run a job that saves its work before the battery runs low
          --at 25            Battery level to stop at (default: 5 above your shutdown level)
          --signal INT       Signal that tells the job to save and stop: INT, TERM, HUP, USR1, USR2
          --save "command"   Run this first. It gets the job's process ID in $BGUARD_JOB_PID
          --resume "command" Use this command to carry on, for example one with --resume
          --auto-resume      Wait and carry on as soon as the Mac charges
          --grace 60         Seconds the job gets to save
          --name text        Name shown in Battery Guard
      bguard jobs                           List running and paused jobs
      bguard resume [job]                   Carry on with a paused job
      bguard status                         Battery level and power use
      bguard save                           Remember the open apps, containers and dev servers
      bguard restore                        Open them again
      bguard land --dry-run                 Show what is asked to quit before a shutdown

    A job that was stopped to save its work ends with exit code 75.
    """

    static func run(_ args: [String]) -> Int32 {
        let rest = Array(args.dropFirst())
        switch args.first {
        case "run": return startJob(rest)
        case "jobs": return listJobs()
        case "resume": return resume(rest.first)
        case "status": return status()
        case "save": return saveSession()
        case "restore": return restoreSession()
        case "land": return land(rest)
        case nil, "help", "--help", "-h": print(help); return 0
        default: return fail("Unknown command \(args[0]). Try: bguard help", 64)
        }
    }

    private static func fail(_ text: String, _ code: Int32 = 1) -> Int32 {
        FileHandle.standardError.write(Data("bguard: \(text)\n".utf8))
        return code
    }

    /// The shutdown level from the helper's settings, which anyone may read.
    private static var threshold: Int {
        let text = (try? String(contentsOfFile: "/Library/Application Support/BatteryGuard/settings.conf", encoding: .utf8)) ?? ""
        let line = text.split(separator: "\n").first { $0.hasPrefix("threshold=") }
        return line.flatMap { Int($0.dropFirst(10)) } ?? 20
    }

    // MARK: Jobs

    private static func startJob(_ args: [String]) -> Int32 {
        let options: RunOptions
        do { options = try RunOptions.parse(args) } catch let problem as RunOptions.Problem { return fail(problem.text, 64) } catch { return 64 }
        guard let keeper = ProcessSampler.id(of: getpid()) else { return fail("Could not read process information.") }
        let environment = ProcessInfo.processInfo.environment.filter { keptEnvironment.contains($0.key) }
        let job = Job(id: String(UUID().uuidString.prefix(6)).lowercased(),
                      name: options.name ?? defaultJobName(options.command),
                      arguments: options.command, resumeCommand: options.resumeCommand,
                      directory: FileManager.default.currentDirectoryPath, environment: environment,
                      level: options.level ?? defaultJobLevel(threshold: threshold), signal: options.signal, grace: options.grace,
                      saveCommand: options.saveCommand, autoResume: options.autoResume,
                      status: .running, started: Date(), keeper: keeper)
        JobKeeper(job).run(resuming: false)
    }

    private static func resume(_ text: String?) -> Int32 {
        guard var job = JobStore.find(text) else { return fail(text.map { "No paused job called \($0)." } ?? "No paused jobs.") }
        guard let keeper = ProcessSampler.id(of: getpid()) else { return fail("Could not read process information.") }
        guard FileManager.default.changeCurrentDirectoryPath(job.directory) else { return fail("The folder \(job.directory) is gone.") }
        for (key, value) in job.environment { setenv(key, value, 1) }
        job.keeper = keeper
        JobKeeper(job).run(resuming: true)
    }

    private static func listJobs() -> Int32 {
        let jobs = JobStore.all()
        if jobs.isEmpty { print("No jobs. Start one with: bguard run -- command") }
        for job in jobs { print("\(job.id)  \(JobStore.isKept(job) ? job.status.rawValue : "stopped")  \(job.name)  \(job.directory)") }
        return 0
    }

    // MARK: Status

    private static func status() -> Int32 {
        guard let level = BatteryMonitor.level() else { return fail("No battery found.") }
        print("Battery     \(level.percent)%, \(level.onBattery ? "on battery" : "plugged in")")
        print("Shuts down  at \(threshold)%")
        if let power = BatteryMonitor.powerReading() {
            if let load = power.systemWatts { print(String(format: "Mac uses    %.1f W", load)) }
            print(String(format: "Battery     %+.1f W", power.batteryWatts))
            if let adapter = power.adapterWatts, adapter > 0 { print("Charger     \(adapter) W") }
        }
        return 0
    }

    // MARK: Session

    private static func saveSession() -> Int32 {
        let session = SavedSession.capture()
        guard !session.isEmpty else { print("Nothing to save."); return 0 }
        do { try Store.write(session, SavedSession.file) } catch { return fail("Could not save: \(error.localizedDescription)") }
        print("Saved \(session.summary).")
        return 0
    }

    private static func restoreSession() -> Int32 {
        guard let session: SavedSession = Store.read(SavedSession.file) else { return fail("Nothing was saved.") }
        let problems = session.restore()
        Store.remove(SavedSession.file)
        problems.forEach { _ = fail($0) }
        print("Restored \(session.summary).")
        return problems.isEmpty ? 0 : 1
    }

    // MARK: Before a shutdown

    /// Exit code 0 means every app closed, 10 that one stayed open.
    private static func land(_ args: [String]) -> Int32 {
        var seconds = 60.0, dryRun = false
        var only: Set<String>? // limits a test to its own app
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--dry-run": dryRun = true
            case "--timeout" where i + 1 < args.count: i += 1; seconds = Double(args[i]) ?? 60
            case "--only" where i + 1 < args.count: i += 1; only = (only ?? []).union([args[i]])
            default: return fail("Unknown option \(args[i]).", 64)
            }
            i += 1
        }
        if dryRun {
            let session = SavedSession.capture()
            print("Asks to quit: \(Landing.apps().compactMap(\.localizedName).sorted().joined(separator: ", "))")
            print("Remembers: \(session.summary)")
            print("Jobs told to save: \(JobStore.all().filter(JobStore.isKept).map(\.name).joined(separator: ", "))")
            return 0
        }
        let end = Date().addingTimeInterval(seconds)
        let session = SavedSession.capture().merged(with: Store.read(SavedSession.file))
        if !session.isEmpty { try? Store.write(session, SavedSession.file) }

        let saving = JobStore.all().filter { $0.status != .paused && JobStore.isKept($0) }
        saving.forEach { kill($0.keeper.pid, SIGUSR1) }
        let open = Landing.closeApps(only: only, until: end)
        func busy() -> Bool {
            JobStore.all().contains { job in saving.contains { $0.id == job.id } && job.status != .paused && JobStore.isKept(job) }
        }
        while busy(), Date() < end { usleep(250_000) }
        if !open.isEmpty { print("Still open: \(open.joined(separator: ", "))") }
        return open.isEmpty && !busy() ? 0 : 10
    }
}
