import Foundation

// Run with scripts/test-resources.sh. Nothing is stopped or slowed down.
@main
enum ResourceModelTests {
    static var checks = 0

    static func expect(_ ok: Bool, _ message: String, line: Int = #line) {
        checks += 1
        if !ok {
            print("FAILED line \(line): \(message)")
            exit(1)
        }
    }

    static func proc(_ pid: Int32, parent: Int32 = 1, name: String = "x", path: String = "/bin/x",
                     slowed: Bool = false) -> ProcSample {
        ProcSample(id: ProcID(pid: pid, start: UInt64(pid)), ppid: parent, name: name, path: path, slowed: slowed)
    }

    static func main() {
        grouping()
        services()
        trees()
        idle()
        slowdown()
        swap()
        blockers()
        expect(formatBytes(1000 << 20) == "1.0 GB" && formatBytes(999 << 20) == "999 MB", "sizes switch to GB at 1000 MB")
        expect(formatSpan(59) == "under a minute" && formatSpan(5400) == "1 h 30 min", "time spans")
        print("Resource tests passed (\(checks) checks)")
    }

    static func grouping() {
        let apple = "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
        expect(groupKey(for: proc(1, name: "Python", path: apple)).kind == .tool, "Python from the developer tools is not Xcode")
        let chrome = "/Applications/Google Chrome.app"
        let helper = proc(2, path: chrome + "/Contents/Frameworks/F.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/h")
        expect(groupKey(for: helper) == GroupKey(kind: .app, id: chrome, name: "Google Chrome"), "helpers belong to the outer app")
        var vm = proc(3, path: "/System/Library/Frameworks/Virtualization.framework/X.xpc/Contents/MacOS/X")
        expect(groupKey(for: vm).kind == .system, "an unowned system service is macOS")
        vm.ownerPath = "/Applications/Docker.app/Contents/MacOS/com.docker.backend"
        expect(groupKey(for: vm).name == "Docker", "the VM belongs to Docker")
        let python = proc(4, name: "Python", path: "/opt/homebrew/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python")
        expect(groupKey(for: python).kind == .tool, "an interpreter is not an app")
        expect(groupKey(for: proc(5, path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder")).kind == .system,
               "Finder is part of macOS and cannot be chosen")
        expect(groupKey(for: proc(6, path: "/System/Applications/Preview.app/Contents/MacOS/Preview")).kind == .app, "Preview is an app")
    }

    static func services() {
        func match(_ path: String, _ args: String...) -> ServiceMatch? {
            classifyService(name: (path as NSString).lastPathComponent, path: path, args: [path] + args)
        }
        let code = "\nimport sys\nfrom mlx_lm.server import main\nmain()\n"
        expect(match("/x/Python", "-c", code, "512", "--model", "mlx-community/Qwen3.5-9B-6bit", "--port", "8081")
            == ServiceMatch(kind: .model, title: "Qwen3.5-9B-6bit"), "MLX started from code")
        expect(match("/x/python3.12", "-m", "mlx_lm.server")?.title == "MLX", "MLX without a model")
        expect(match("/x/Python", "-m", "uvicorn", "open_webui.main:app", "--host", "127.0.0.1")
            == ServiceMatch(kind: .web, title: "open_webui"), "uvicorn is named after its app")
        expect(match("/x/llama-server", "-m", "/models/phi.gguf")?.title == "phi.gguf", "llama.cpp model file")
        expect(match("/x/adb", "-L", "tcp:5037", "fork-server", "server")?.kind == .adb, "adb server")
        expect(match("/x/node", "/p/node_modules/.bin/vite")?.title == "Vite", "Vite dev server")
        expect(match("/x/node", "/p/node_modules/vite/bin/vite.js", "--port", "3000")?.title == "Vite", "Vite by script path")

        expect(match("/bin/zsh", "-c", "pkill -f mlx_lm.server") == nil, "a shell that mentions a server is not one")
        expect(match("/x/node", "/p/node_modules/.bin/vite", "build") == nil, "a build is never a service")
        expect(match("/x/node", "/p/node_modules/.bin/next", "build") == nil, "a Next.js build is never a service")
        expect(match("/x/adb", "logcat") == nil, "an adb command is not the server")
        expect(match("/x/Python", "train.py") == nil, "a script is not a service")
        expect(match("/x/Python", "-m", "pytest", "tests/test_uvicorn.py") == nil, "a test run is not a service")
    }

    static func trees() {
        let procs = [proc(10), proc(11, parent: 10), proc(12, parent: 11), proc(20), proc(0, parent: 0)]
        expect(Set(processTree(root: 10, in: procs).map(\.pid)) == [10, 11, 12], "children and grandchildren")
        expect(processTree(root: 99, in: procs).isEmpty, "a process that is gone has no tree")
    }

    static func idle() {
        let id = ProcID(pid: 1, start: 1)
        var tracker = IdleTracker()
        expect(tracker.update(id, inUse: false, elapsed: 60) == 60, "idle time adds up")
        expect(tracker.update(id, inUse: false, elapsed: 60) == 120, "idle time adds up again")
        expect(tracker.update(id, inUse: false, elapsed: 8 * 3600) == 240, "a night asleep counts as one step")
        expect(tracker.update(id, inUse: true, elapsed: 60) == 0, "use resets it")
        expect(tracker.update(ProcID(pid: 1, start: 2), inUse: false, elapsed: 5) == 5, "a reused process ID starts over")

        func service(_ use: DevService.Use, idle: Double) -> DevService {
            DevService(match: ServiceMatch(kind: .model, title: "Q"), root: id, footprint: 0, cpuSeconds: 0,
                       started: .now, ports: [], use: use, idleSeconds: idle)
        }
        expect(shouldAutoStop(service(.idle, idle: 1800), enabled: ["model:Q"], idleMinutes: 30), "idle long enough")
        expect(!shouldAutoStop(service(.idle, idle: 1799), enabled: ["model:Q"], idleMinutes: 30), "not yet")
        expect(!shouldAutoStop(service(.idle, idle: 9999), enabled: [], idleMinutes: 30), "only when the user chose it")
        expect(!shouldAutoStop(service(.busy("1 client"), idle: 9999), enabled: ["model:Q"], idleMinutes: 30), "never while used")
        expect(!shouldAutoStop(service(.unknown("?"), idle: 9999), enabled: ["model:Q"], idleMinutes: 30), "never when unsure")
    }

    static func slowdown() {
        let app = GroupKey(kind: .app, id: "/A.app", name: "A")
        let tool = GroupKey(kind: .tool, id: "node", name: "node")
        let a = ProcID(pid: 10, start: 10)
        let groups = [AppGroup(key: app, pids: [a]), AppGroup(key: tool, pids: [ProcID(pid: 11, start: 11)])]
        func targets(battery: Bool = true, front: String? = nil, inUse: Set<String> = []) -> [ProcID: String] {
            slowdownTargets(groups: groups, chosen: ["/A.app", "node"], onBattery: battery, frontApp: front, inUse: inUse)
        }
        expect(targets() == [a: "/A.app"], "chosen apps only, never command line tools")
        expect(targets(battery: false).isEmpty, "nothing on the charger")
        expect(targets(front: "/A.app").isEmpty, "never the app in front")
        expect(targets(inUse: ["/A.app"]).isEmpty, "never during audio or a call")

        // 10 is the slowed editor, 11 a shell in it, 12 a build, 30 unrelated.
        let procs = [proc(10, slowed: true), proc(11, parent: 10), proc(12, parent: 11, slowed: true), proc(30, slowed: true)]
        expect(inheritedSlowdown(procs: procs, slowed: [a], targets: [a]).map(\.pid) == [12],
               "a build that inherited the slowdown is restored, others are left alone")
        expect(inheritedSlowdown(procs: procs, slowed: [a], targets: [a, ProcID(pid: 12, start: 12)]).isEmpty,
               "the app's own processes stay slow")
    }

    static func swap() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let day1 = Date(timeIntervalSince1970: 1_000_000 * 86_400 / 1000 + 8 * 3600) // 08:00 UTC
        func at(_ hours: Double) -> Date { day1.addingTimeInterval(hours * 3600) }

        var ledger = SwapLedger()
        ledger.record(counter: 500, boot: at(0), now: at(2), calendar: utc)
        expect(ledger.bytesToday == 500 && ledger.countingSince == nil, "started today: the whole counter is today's")
        ledger.record(counter: 700, boot: at(0).addingTimeInterval(1), now: at(3), calendar: utc)
        expect(ledger.bytesToday == 700, "grows with the counter despite clock drift")
        ledger.record(counter: 100, boot: at(4), now: at(5), calendar: utc)
        expect(ledger.bytesToday == 800, "a restart adds to the same day")
        ledger.record(counter: 160, boot: at(4), now: at(20), calendar: utc)
        expect(ledger.bytesToday == 60, "a new day starts over")

        var late = SwapLedger()
        late.record(counter: 9000, boot: at(-48), now: at(2), calendar: utc)
        expect(late.bytesToday == 0 && late.countingSince == at(2), "older swap is not claimed as today's")

        var alarm = SwapAlarm()
        let gb: UInt64 = 1 << 30
        expect(alarm.check(counter: 100 * gb, now: at(0)) == nil, "a high total alone is no warning")
        expect(alarm.check(counter: 101 * gb, now: at(0.1)) == nil, "slow growth is no warning")
        expect(alarm.check(counter: 103 * gb, now: at(0.15)) == 3 * gb, "fast growth warns")
        expect(alarm.check(counter: 109 * gb, now: at(0.2)) == nil, "not again within the hour")
        expect(alarm.check(counter: 110 * gb, now: at(5)) == nil, "growth while asleep is not fast growth")
    }

    static func blockers() {
        func caffeinate(_ pid: Int32, at t: Double, display: Bool = false) -> SleepBlocker {
            SleepBlocker(kind: .caffeinate, pids: [ProcID(pid: pid, start: 1)], name: "caffeinate", reason: "for build.sh",
                         keepsDisplayOn: display, since: Date(timeIntervalSince1970: t), forCommand: true)
        }
        let merged = mergeBlockers([caffeinate(1, at: 50), caffeinate(2, at: 20), caffeinate(2, at: 20, display: true)])
        expect(merged.count == 1 && merged[0].pids.count == 2, "same reason, one line, each process once")
        expect(merged[0].keepsDisplayOn && merged[0].since == Date(timeIntervalSince1970: 20), "keeps the strongest facts")

        func chrome(_ kind: SleepBlocker.Kind, _ reason: String) -> SleepBlocker {
            SleepBlocker(kind: kind, pids: [ProcID(pid: 9, start: 1)], name: "Chrome", reason: reason, keepsDisplayOn: false, since: .now)
        }
        let app = mergeBlockers([chrome(.app, "in a call"), chrome(.audio, "using the microphone"), chrome(.audio, "in a call")])
        expect(app.count == 1 && app[0].reason == "in a call, using the microphone" && app[0].kind == .audio, "one line per app")

        let script = caffeinateReason(details: "caffeinate asserting on behalf of 'scripts/verify.sh' (pid 48152)", waitingFor: nil)
        expect(script.text == "for verify.sh" && script.forCommand, "names the script")
        expect(caffeinateReason(details: "caffeinate asserting on behalf of Process ID 47453", waitingFor: "tmux").text == "until tmux exits", "names the process")
        expect(caffeinateReason(details: "caffeinate asserting for 300 secs", waitingFor: nil).text == "for 5 min", "timed")
        expect(!caffeinateReason(details: "caffeinate asserting forever", waitingFor: nil).forCommand, "forever")
    }
}
