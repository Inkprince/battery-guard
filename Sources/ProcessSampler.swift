import Darwin
import Foundation
import IOKit.pwr_mgt

/// Everything read from the system in one pass.
struct RawSample {
    var procs: [ProcSample] = []
    /// CPU share of one core since the previous sample, in percent.
    var cpu: [ProcID: Double] = [:]
    var watts: [ProcID: Double] = [:]
    var services: [DevService] = []
    var blockers: [SleepBlocker] = []
    var swapCounter: UInt64 = 0
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var pressure = 1
    var boot = Date()
}

/// Reads processes, sockets, swap and sleep locks. Runs on one background
/// queue. It only sees details of the user's own processes, so it needs no
/// administrator rights.
final class ProcessSampler: @unchecked Sendable {
    private struct ArgsKey: Hashable {
        let id: ProcID
        let path: String
    }

    private var previousCPU: [ProcID: Double] = [:]
    private var previousJoules: [ProcID: Double] = [:]
    private var previousTime: UInt64?
    private var argsCache: [ArgsKey: [String]] = [:]
    private let argsLock = NSLock()
    private var idle = IdleTracker()
    private var containers: (checked: UInt64, count: Int?)?

    private let secondsPerTick: Double = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return Double(t.numer) / Double(t.denom) / 1e9
    }()

    func sample() -> RawSample {
        var raw = RawSample()
        // This clock stops while the Mac sleeps, so sleep never counts as idle.
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = previousTime.map { Double(now - $0) / 1e9 }

        raw.procs = readProcesses()
        if let elapsed, elapsed > 0.5 {
            for p in raw.procs {
                guard let before = previousCPU[p.id] else { continue }
                raw.cpu[p.id] = max(0, p.cpuSeconds - before) / elapsed * 100
                if let joules = previousJoules[p.id] { raw.watts[p.id] = max(0, p.joules - joules) / elapsed }
            }
        }
        previousCPU = Dictionary(raw.procs.map { ($0.id, $0.cpuSeconds) }, uniquingKeysWith: { a, _ in a })
        previousJoules = Dictionary(raw.procs.map { ($0.id, $0.joules) }, uniquingKeysWith: { a, _ in a })
        previousTime = now

        raw.services = findServices(in: raw.procs, cpu: raw.cpu, watts: raw.watts, elapsed: elapsed ?? 0, now: now)
        raw.blockers = readBlockers(procs: raw.procs)
        readMemory(into: &raw)
        return raw
    }

    // MARK: Processes

    /// Only the process list. Does not disturb CPU or idle tracking.
    func processes() -> [ProcSample] { readProcesses() }

    private func readProcesses() -> [ProcSample] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        size += 64 * stride // processes can start between the two calls
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
        guard sysctl(&mib, 3, &list, &size, nil, 0) == 0 else { return [] }

        let me = getuid()
        let argsCache = argsLock.withLock { self.argsCache }
        var liveArgs: [ArgsKey: [String]] = [:]
        var result: [ProcSample] = []
        result.reserveCapacity(size / stride)
        for k in list.prefix(size / stride) {
            let pid = k.kp_proc.p_pid
            let start = k.kp_proc.p_un.__p_starttime
            let id = ProcID(pid: pid, start: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec))
            let comm = withUnsafeBytes(of: k.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let path = Self.path(of: pid)
            let name = path.isEmpty ? comm : (path as NSString).lastPathComponent
            var p = ProcSample(id: id, ppid: k.kp_eproc.e_ppid, name: name, path: path)

            // Other users' processes stay in the list only to keep the family tree whole.
            if k.kp_eproc.e_ucred.cr_uid == me, let usage = Self.usage(of: pid) {
                p.footprint = usage.ri_phys_footprint
                p.written = usage.ri_diskio_byteswritten
                p.cpuSeconds = Double(usage.ri_user_time + usage.ri_system_time) * secondsPerTick
                p.joules = Double(usage.ri_energy_nj) / 1e9
                p.slowed = Self.isSlowed(pid)
                if path.hasPrefix("/System/Library/Frameworks/") {
                    p.ownerPath = Self.responsiblePath(for: pid)
                }
                if Self.mayBeService(name) {
                    let key = ArgsKey(id: id, path: path)
                    p.args = argsCache[key] ?? Self.arguments(of: pid)
                    liveArgs[key] = p.args
                }
            }
            result.append(p)
        }
        argsLock.withLock { self.argsCache = liveArgs }
        return result
    }

    private static func mayBeService(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.hasPrefix("python") || n.hasPrefix("next-server")
            || ["node", "bun", "deno", "adb", "ollama", "llama-server"].contains(n)
    }

    private static func path(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }

    private static func usage(of pid: Int32) -> rusage_info_v6? {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        return status == 0 ? info : nil
    }

    private static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    static func isSlowed(_ pid: Int32) -> Bool {
        // getpriority() does not report this for other processes; the flag does.
        (bsdInfo(pid)?.pbi_flags ?? 0) & UInt32(PROC_FLAG_EXT_DARWINBG) != 0
    }

    private static func arguments(of pid: Int32) -> [String] { startInfo(of: pid).arguments }

    /// The arguments and environment a process was started with.
    private static func startInfo(of pid: Int32) -> (arguments: [String], environment: [String]) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return ([], []) }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return ([], []) }
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // Layout: argc, program path, zero padding, the arguments, the environment.
        var i = 4
        while i < size, buffer[i] != 0 { i += 1 }
        while i < size, buffer[i] == 0 { i += 1 }
        var args: [String] = [], environment: [String] = []
        while i < size {
            let end = buffer[i..<size].firstIndex(of: 0) ?? size
            let text = String(decoding: buffer[i..<end], as: UTF8.self)
            if args.count < count { args.append(text) } else if text.isEmpty { break } else { environment.append(text) }
            i = end + 1
        }
        return (args, environment)
    }

    /// What is needed to start a process again. Only a few harmless variables
    /// are read from its environment, because the rest can hold passwords.
    static func launchInfo(of pid: Int32) -> (arguments: [String], directory: String, environment: [String: String])? {
        let info = startInfo(of: pid)
        var paths = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard !info.arguments.isEmpty, proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &paths, size) == size else { return nil }
        let directory = withUnsafeBytes(of: paths.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard !directory.isEmpty else { return nil }
        var kept: [String: String] = [:], arguments = info.arguments
        for line in info.environment {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals])
            let value = String(line[line.index(after: equals)...])
            if keptEnvironment.contains(key) { kept[key] = value }
            // Python on macOS replaces its own path and leaves the virtual environment's here.
            if key == "__PYVENV_LAUNCHER__", value.hasPrefix("/") { arguments[0] = value }
        }
        return (arguments, directory, kept)
    }

    private typealias ResponsibleCall = @convention(c) (pid_t) -> pid_t
    private static let responsibleCall: ResponsibleCall? = {
        // Not in the public headers, so look it up and do without it if it goes away.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleCall.self)
    }()

    private static func responsiblePath(for pid: Int32) -> String? {
        guard let owner = responsibleCall?(pid), owner > 0, owner != pid else { return nil }
        let path = path(of: owner)
        return path.isEmpty ? nil : path
    }

    // MARK: Services

    private func findServices(in procs: [ProcSample], cpu: [ProcID: Double], watts: [ProcID: Double], elapsed: Double, now: UInt64) -> [DevService] {
        let byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var matches: [Int32: ServiceMatch] = [:]
        for p in procs where !p.args.isEmpty {
            matches[p.pid] = classifyService(name: p.name, path: p.path, args: p.args)
        }
        var services: [DevService] = []
        for (pid, match) in matches {
            guard let root = byPid[pid] else { continue }
            // A reloader and its worker both match. Keep the topmost one.
            var parent = byPid[root.ppid], nested = false, hops = 0
            while let p = parent, p.pid > 1, hops < 64 {
                if matches[p.pid] != nil { nested = true; break }
                parent = byPid[p.ppid]
                hops += 1
            }
            if nested { continue }

            let tree = processTree(root: pid, in: procs)
            let sockets = Self.sockets(of: tree.map(\.pid))
            let load = tree.reduce(0) { $0 + (cpu[$1.id] ?? 0) }
            let use: DevService.Use
            if sockets.clients > 0 {
                use = .busy(sockets.clients == 1 ? "1 connection" : "\(sockets.clients) connections")
            } else if load >= IdleTracker.cpuLimit {
                use = .busy("working")
            } else {
                use = .idle
            }
            services.append(DevService(
                match: match, root: root.id,
                footprint: tree.reduce(0) { $0 + $1.footprint },
                cpuSeconds: tree.reduce(0) { $0 + $1.cpuSeconds },
                started: Date(timeIntervalSince1970: Double(root.id.start) / 1e6),
                ports: sockets.ports, use: use,
                watts: tree.reduce(0) { $0 + (watts[$1.id] ?? 0) }))
        }
        if let docker = dockerService(in: procs, watts: watts, now: now) { services.append(docker) }

        for i in services.indices {
            services[i].idleSeconds = idle.update(services[i].root, inUse: services[i].use != .idle, elapsed: elapsed)
        }
        idle.keep(only: Set(services.map(\.root)))
        return services.sorted { $0.footprint > $1.footprint }
    }

    private static func sockets(of pids: [Int32]) -> (ports: [Int], clients: Int) {
        var listening: Set<Int> = []
        var connected: [Int] = []
        for pid in pids {
            let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard bytes > 0 else { continue }
            let stride = MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride)
            let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bytes)
            guard used > 0 else { continue }
            for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      info.psi.soi_kind == SOCKINFO_TCP else { continue }
                let tcp = info.psi.soi_proto.pri_tcp
                let port = Int(UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport).byteSwapped)
                if tcp.tcpsi_state == TSI_S_LISTEN { listening.insert(port) }
                if tcp.tcpsi_state == TSI_S_ESTABLISHED { connected.append(port) }
            }
        }
        // Only connections coming in to the server count, not ones it opens itself.
        return (listening.sorted(), connected.filter(listening.contains).count)
    }

    private func dockerService(in procs: [ProcSample], watts: [ProcID: Double], now: UInt64) -> DevService? {
        let parts = procs.filter { groupKey(for: $0).id.hasSuffix("/Docker.app") }
        guard let root = parts.filter({ $0.name == "com.docker.backend" }).min(by: { $0.id.start < $1.id.start }),
              let app = outermostApp(in: root.path) else { return nil }
        if containers == nil || now - containers!.checked > 55_000_000_000 {
            containers = (now, Self.runningContainers(app: app))
        }
        let use: DevService.Use
        // A build does not show up as a running container, but its command does.
        if procs.contains(where: { ["docker", "docker-buildx", "docker-compose"].contains($0.name) }) {
            use = .busy("docker command running")
        } else if let count = containers?.count {
            use = count == 0 ? .idle : .busy(count == 1 ? "1 container running" : "\(count) containers running")
        } else {
            use = .unknown("could not check containers")
        }
        return DevService(match: ServiceMatch(kind: .docker, title: "Docker Desktop"), root: root.id,
                          footprint: parts.reduce(0) { $0 + $1.footprint },
                          cpuSeconds: parts.reduce(0) { $0 + $1.cpuSeconds },
                          started: Date(timeIntervalSince1970: Double(root.id.start) / 1e6), ports: [], use: use,
                          watts: parts.reduce(0) { $0 + (watts[$1.id] ?? 0) })
    }

    private static func runningContainers(app: String) -> Int? {
        docker(app: app, ["ps", "-q"])?.count
    }

    /// Runs a docker command and returns its output lines, or nil if it failed.
    static func docker(app: String, _ arguments: [String], timeout: Double = 5) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: app + "/Contents/Resources/bin/docker")
        process.arguments = ["-H", "unix://\(NSHomeDirectory())/.docker/run/docker.sock"] + arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n").map(String.init)
    }

    // MARK: Memory

    private func readMemory(into raw: inout RawSample) {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        mach_port_deallocate(mach_task_self_, host)
        if status == KERN_SUCCESS { raw.swapCounter = stats.swapouts * UInt64(vm_kernel_page_size) }

        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            raw.swapUsed = swap.xsu_used
            raw.swapTotal = swap.xsu_total
        }
        var level: Int32 = 1
        size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 { raw.pressure = Int(level) }
        var boot = timeval()
        size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 {
            raw.boot = Date(timeIntervalSince1970: Double(boot.tv_sec))
        }
    }

    // MARK: Sleep locks

    private func readBlockers(procs: [ProcSample]) -> [SleepBlocker] {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let all = unmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        let byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let system: Set = ["PreventUserIdleSystemSleep", "PreventSystemSleep"]
        let display = "PreventUserIdleDisplaySleep"

        var result: [SleepBlocker] = []
        for (number, locks) in all {
            for lock in locks {
                let type = lock["AssertionTrueType"] as? String ?? lock["AssertType"] as? String ?? ""
                guard system.contains(type) || type == display, lock["AssertLevel"] as? Int != 0 else { continue }
                let holder = lock["Process Name"] as? String ?? ""
                if holder == "powerd" { continue } // macOS keeping itself awake while the display is on
                let behalf = (lock["AssertionOnBehalfOfPID"] as? NSNumber)?.int32Value
                let isAudio = holder == "coreaudiod"
                let isCaffeinate = holder == "caffeinate"
                let pid = isAudio ? behalf ?? number.int32Value : number.int32Value
                guard let proc = byPid[pid] else { continue }

                var blocker = SleepBlocker(kind: .app, pids: [proc.id], name: groupKey(for: proc).name, reason: "",
                                           keepsDisplayOn: type == display, since: lock["AssertStartWhen"] as? Date ?? Date())
                if isCaffeinate {
                    let reason = caffeinateReason(details: lock["Details"] as? String ?? "", waitingFor: behalf.flatMap { byPid[$0]?.name })
                    blocker.kind = .caffeinate
                    blocker.name = "caffeinate"
                    blocker.reason = reason.text
                    blocker.forCommand = reason.forCommand
                } else if isAudio {
                    blocker.kind = .audio
                    let used = lock["ResourcesUsed"] as? [String] ?? []
                    blocker.reason = used.contains("audio-in") ? "using the microphone" : "playing audio"
                } else {
                    let name = lock["AssertName"] as? String ?? ""
                    if name.contains("WebRTC") { blocker.kind = .audio; blocker.reason = "in a call" }
                    else if name == "Playing audio" { blocker.kind = .audio; blocker.reason = "playing audio" }
                    else { blocker.reason = name.isEmpty || name.hasPrefix("com.") ? "working in the background" : name }
                }
                result.append(blocker)
            }
        }
        return mergeBlockers(result)
    }

    // MARK: Acting on a process

    static func id(of pid: Int32) -> ProcID? {
        bsdInfo(pid).map { ProcID(pid: pid, start: $0.pbi_start_tvsec * 1_000_000 + $0.pbi_start_tvusec) }
    }

    /// True while the same process, not a later one with the same ID, is running.
    static func isAlive(_ id: ProcID) -> Bool {
        guard let info = bsdInfo(id.pid) else { return false }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec == id.start && info.pbi_status != UInt32(SZOMB)
    }

    /// Asks a process to quit. Never forces it.
    static func askToQuit(_ id: ProcID) -> Bool {
        isAlive(id) && kill(id.pid, SIGTERM) == 0
    }

    static func setSlow(_ id: ProcID, _ slow: Bool) -> Bool {
        isAlive(id) && setpriority(PRIO_DARWIN_PROCESS, id_t(id.pid), slow ? PRIO_DARWIN_BG : 0) == 0
    }
}
