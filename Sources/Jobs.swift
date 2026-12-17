import Darwin
import Foundation

enum JobStore {
    static func file(_ id: String) -> String { "job-\(id).json" }

    static func all() -> [Job] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Store.state)) ?? []
        return names.filter { $0.hasPrefix("job-") && $0.hasSuffix(".json") }
            .compactMap { Store.read($0) }
            .sorted { (a: Job, b: Job) in a.started < b.started }
    }

    static func find(_ text: String?) -> Job? {
        let jobs = all().filter { !isKept($0) }
        guard let text else { return jobs.last }
        return jobs.first { $0.id == text } ?? jobs.last { $0.name == text }
    }

    /// False after a crash or restart. The job can then be started again.
    static func isKept(_ job: Job) -> Bool { ProcessSampler.isAlive(job.keeper) }
}

/// Runs a command in the current terminal and looks after it: when the battery
/// reaches the job's level it lets the job save, and it can carry on later.
/// Everything here happens on the main queue, and nothing polls faster than
/// every ten seconds.
final class JobKeeper {
    /// Exit code for "stopped early, try again later", EX_TEMPFAIL.
    static let pausedCode: Int32 = 75

    private var job: Job
    private var child: pid_t = 0
    private var gaveUp = false
    private var sources: [DispatchSourceProtocol] = []
    private var exitSource: DispatchSourceProcess?

    init(_ job: Job) { self.job = job }

    private func say(_ text: String) { FileHandle.standardError.write(Data("bguard: \(text)\n".utf8)) }
    private func save() {
        do { try Store.write(job, JobStore.file(job.id)) } catch { say("Could not save the job: \(error.localizedDescription)") }
    }

    func run(resuming: Bool) -> Never {
        // Ctrl-C reaches the job directly because it shares the terminal. This
        // process must outlive it to report how it ended.
        for number in [SIGINT, SIGQUIT, SIGTERM, SIGUSR1, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [self] in received(number) }
            source.resume()
            sources.append(source)
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 10, leeway: .seconds(2))
        timer.setEventHandler { [self] in check() }
        timer.resume()
        sources.append(timer)
        start(resuming ? job.resumeArguments : job.arguments)
        dispatchMain()
    }

    private func start(_ arguments: [String]) {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // The job must not inherit the ignored signals.
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attributes, &all)
        // Queue threads run with signals blocked, and a job started from one
        // would never hear Ctrl-C or the request to save.
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let status = posix_spawnp(&child, argv[0], nil, &attributes, &argv, environ)
        guard status == 0 else {
            say("Could not start \(arguments[0]): \(String(cString: strerror(status)))")
            Store.remove(JobStore.file(job.id))
            exit(status == ENOENT ? 127 : 126)
        }
        gaveUp = false
        job.status = .running
        job.pausedAt = nil
        save()

        let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .main)
        source.setEventHandler { [self] in ended() }
        exitSource = source
        source.resume()
        // It may have ended before the watcher was ready.
        DispatchQueue.main.async { [self] in ended() }
    }

    private func received(_ number: Int32) {
        if number == SIGUSR1 { pause(reason: "Battery Guard is about to shut the Mac down"); return }
        if child != 0 {
            if number == SIGTERM || number == SIGHUP { kill(child, number) }
        } else {
            // Waiting for the charger. Ctrl-C ends the wait and keeps the job on the list.
            exit(Self.pausedCode)
        }
    }

    private func check() {
        guard let battery = BatteryMonitor.level() else { return }
        if child != 0 {
            if battery.onBattery == false { gaveUp = false }
            if shouldPause(percent: battery.percent, onBattery: battery.onBattery, level: job.level) {
                pause(reason: "Battery at \(battery.percent)%")
            }
        } else if job.autoResume, mayResume(percent: battery.percent, onBattery: battery.onBattery, level: job.level) {
            say("Charging again. Starting \(job.name).")
            start(job.resumeArguments)
        }
    }

    private func pause(reason: String) {
        guard child != 0, job.status == .running, !gaveUp else { return }
        job.status = .saving
        job.pausedPercent = BatteryMonitor.level()?.percent
        save()
        let target = child
        say("\(reason). Asking \(job.name) to save and stop.")
        let number = RunOptions.signals[job.signal] ?? SIGINT
        if let command = job.saveCommand {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.environment = ProcessInfo.processInfo.environment.merging(["BGUARD_JOB_PID": String(target)]) { $1 }
            process.terminationHandler = { _ in
                DispatchQueue.main.async { [self] in if child == target { kill(target, number) } }
            }
            do { try process.run() } catch { kill(target, number) }
        } else {
            kill(target, number)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(job.grace)) { [self] in
            guard child == target, job.status == .saving else { return }
            say("\(job.name) did not stop within \(job.grace) seconds, so it keeps running.")
            gaveUp = true
            job.status = .running
            save()
        }
    }

    private func ended() {
        var status: Int32 = 0
        guard child != 0, waitpid(child, &status, WNOHANG) == child else { return }
        exitSource?.cancel()
        exitSource = nil
        child = 0
        let code = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        guard job.status == .saving else {
            Store.remove(JobStore.file(job.id))
            exit(code)
        }
        job.status = .paused
        job.pausedAt = Date()
        save()
        if job.autoResume {
            say("\(job.name) stopped. It starts again when the Mac charges.")
        } else {
            say("\(job.name) stopped. Start it again with: bguard resume \(job.id)")
            exit(Self.pausedCode)
        }
    }
}
