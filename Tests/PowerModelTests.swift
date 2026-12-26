import Foundation

// Run with scripts/test-power.sh. Nothing is started, stopped or switched.
@main
enum PowerModelTests {
    static var checks = 0

    static func expect(_ ok: Bool, _ message: String, line: Int = #line) {
        checks += 1
        if !ok { print("FAILED line \(line): \(message)"); exit(1) }
    }

    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static func history(_ n: Int, onAC: Bool, battery: Double, load: Double?, adapter: Int? = nil, step: Double = 30) -> PowerHistory {
        var h = PowerHistory()
        for i in 0..<n { h.add(PowerReading(date: t0 + Double(i) * step, onAC: onAC, batteryWatts: battery, systemWatts: load, adapterWatts: adapter)) }
        return h
    }

    static func main() {
        charger(); lastUntil(); unplug(); sleep(); plug(); health(); commands(); jobs()
        print("Power tests passed (\(checks) checks)")
    }

    static func charger() {
        let weak = weakCharger(history(12, onAC: true, battery: -9, load: 42, adapter: 30))
        expect(weak != nil, "steady drain on the charger")
        expect(describe(weak!) == "Your 30 W charger can't keep up. The Mac uses 42 W, so 9 W comes from the battery.", "names the numbers")
        expect(weakCharger(history(5, onAC: true, battery: -9, load: 42)) == nil, "needs five minutes")
        expect(weakCharger(history(12, onAC: false, battery: -9, load: 9)) == nil, "not on battery")
        expect(weakCharger(history(12, onAC: true, battery: 20, load: 9)) == nil, "not while charging")
        var peak = history(12, onAC: true, battery: -9, load: 42)
        peak.add(PowerReading(date: t0 + 360, onAC: true, batteryWatts: 5, systemWatts: 20, adapterWatts: 30))
        expect(weakCharger(peak) == nil, "a peak that is over")
        let cable = weakCharger(history(12, onAC: true, battery: -9, load: 12, adapter: 96))!
        expect(describe(cable).contains("Check the cable"), "a strong charger that does not deliver")
        var slept = history(12, onAC: true, battery: -9, load: 42)
        slept.add(PowerReading(date: t0 + 9000, onAC: true, batteryWatts: -9, systemWatts: 42, adapterWatts: 30))
        expect(slept.readings.count == 1, "starts over after sleep")
        expect(history(5, onAC: false, battery: -11, load: nil).averageLoad == 11, "on battery the battery is the load")
        expect(history(5, onAC: true, battery: -11, load: nil).averageLoad == nil, "unknown on the charger")
    }

    static func lastUntil() {
        let r = runway(percent: 70, limit: 20, capacityWh: 70, loadWatts: 10, goal: t0 + 5 * 3600, now: t0)!
        expect(abs(r.hours - 3.5) < 0.001 && abs(r.budgetWatts - 7) < 0.001, "35 Wh at 10 W")
        expect(!r.reachesGoal && r.missingMinutes == 90, "90 minutes short")
        expect(minutesGained(stopping: 3, runway: r) == 90, "stopping 3 of 10 W closes the gap")
        expect(minutesGained(stopping: 0, runway: r) == 0 && minutesGained(stopping: -1, runway: r) == 0, "nothing gained")
        expect(minutesGained(stopping: 50, runway: r) == 840, "never more than 80% of the load")
        expect(runway(percent: 20, limit: 20, capacityWh: 70, loadWatts: 10, goal: t0 + 60, now: t0)!.hours == 0, "at the limit")
        expect(runway(percent: 50, limit: 0, capacityWh: 70, loadWatts: 0, goal: t0 + 60, now: t0) == nil, "no load known")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let next = nextOccurrence(ofMinute: 0, after: t0, calendar: calendar)!
        expect(next > t0 && next.timeIntervalSince(t0) <= 86400 && calendar.component(.hour, from: next) == 0, "midnight is tomorrow")
    }

    static func unplug() {
        let now = t0 + 60
        let ac = history(3, onAC: true, battery: 24, load: 12, adapter: 96)
        func advice(_ readings: PowerHistory, percent: Int = 40, limit: Int = 20,
                    charging: Bool = true, plugOff: Int? = nil, minutes: Double = 150,
                    at date: Date? = nil, capacity: Double = 60) -> UnplugPlan.Advice? {
            let start = date ?? now
            return readings.unplugPlan(percent: percent, limit: limit, capacityWh: capacity, charging: charging,
                                       plugOff: plugOff, goal: start + minutes * 60, now: start)?.advice
        }

        // 12 Wh usable now. In 30 minutes the battery gains 12 Wh and
        // the remaining two hours need 24 Wh, regardless of adapter rating.
        expect(advice(ac) == .wait(until: now + 1800, percent: 60), "charging and a shorter trip both help")
        expect(advice(ac, minutes: 60) == .ready, "exactly enough with the reserve")
        expect(advice(ac, limit: 0, minutes: 120) == .ready, "no reserve when protection is off")
        expect(advice(ac, percent: 10) == .wait(until: now + 3600, percent: 50), "recover the reserve first")
        expect(advice(ac, minutes: 360) == .wait(until: now + 7200, percent: 100), "at most four hours at full charge")
        expect(advice(ac, charging: false) == .wait(until: now + 5400, percent: 40), "ignore old charge rates during a hold")
        expect(advice(ac, percent: 20, charging: false) == .stayPluggedIn, "nothing above the limit")
        expect(advice(ac, at: now + 1) == .wait(until: now + 1860, percent: 61), "never round departure down")
        expect(advice(ac, plugOff: 80, minutes: 300) == .plugTurnsOff(at: 80), "plug would cut charging short")
        expect(advice(ac, plugOff: 80) == advice(ac), "enough before the plug switches off")
        let drain = history(3, onAC: true, battery: -4, load: 12)
        expect(advice(drain) == .draining, "no departure time on a draining charger")
        expect(advice(drain, minutes: 30) == .ready, "can already leave despite weak charger")
        expect(advice(ac, minutes: 0) == nil && advice(ac, capacity: 0) == nil, "invalid goal or capacity")
        expect(advice(ac, at: now + 180) == nil, "no stale estimate after sleep")
        expect(advice(history(2, onAC: true, battery: 24, load: 12)) == nil, "wait for a minute of readings")
        expect(advice(history(3, onAC: true, battery: 24, load: nil)) == nil, "missing system load")
        var sparse = history(2, onAC: true, battery: 24, load: nil)
        sparse.add(PowerReading(date: now, onAC: true, batteryWatts: 24, systemWatts: 12, adapterWatts: nil))
        expect(advice(sparse) == nil, "a single system load sample is not a trend")
        expect(advice(history(3, onAC: false, battery: -12, load: 12)) == nil, "only on AC")
    }

    static func sleep() {
        let log = """
        2026-12-16 23:00:00 +0100 Sleep               \tEntering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active Using Batt (Charge:80%) 900 secs
        2026-12-16 23:00:02 +0100 Wake Requests       \t[process=dasd request=SleepService deltaSecs=901]
        2026-12-16 23:15:00 +0100 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to NUB.SPMI0.SW3 rtc/SleepService Using BATT (Charge:80%) 2 secs
        2026-12-16 23:15:02 +0100 Sleep               \tEntering Sleep state due to 'Sleep Service Back to Sleep':TCPKeepAlive=active Using Batt (Charge:79%) 900 secs
        2026-12-17 03:00:00 +0100 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to rtc/SleepService Using BATT (Charge:77%) 2 secs
        2026-12-17 03:00:02 +0100 Sleep               \tEntering Sleep state due to 'Maintenance Sleep' Using Batt (Charge:77%) 900 secs
        2026-12-17 05:00:00 +0100 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to rtc/Maintenance Using BATT (Charge:75%) 2 secs
        2026-12-17 07:00:00 +0100 Wake                \tWake from Deep Idle [CDNVA] : due to lid Using BATT (Charge:74%) 110 secs
        2026-12-17 08:00:00 +0100 Sleep               \tEntering Sleep state due to 'Idle Sleep' Using Batt (Charge:70%) 7 secs
        2026-12-17 08:00:09 +0100 Wake                \tWake from Deep Idle [CDNVA] : due to keyboard Using BATT (Charge:70%)
        2026-12-17 09:00:00 +0100 Sleep               \tEntering Sleep state due to 'Idle Sleep' Using AC (Charge:70%) 7 secs
        2026-12-17 12:00:00 +0100 Wake                \tWake from Deep Idle [CDNVA] : due to keyboard Using AC (Charge:100%)
        """
        let reports = sleepReports(log: log)
        expect(reports.count == 1, "one night, not the short nap or the one on the charger")
        let night = reports[0]
        expect(night.lost == 6 && night.hours == 8 && night.percentPerHour == 0.75, "6% in 8 hours")
        expect(night.darkWakes == 3 && night.reasons.first == "scheduled background work", "counts what woke it")
        expect(sleepReports(log: "junk\n\n2026-12-17").isEmpty, "ignores junk")
    }

    static func plug() {
        var rule = PlugRule()
        func go(_ percent: Int, _ ac: Bool, _ at: Double) -> PlugAction? { rule.decide(percent: percent, onAC: ac, low: 30, high: 80, now: t0 + at) }
        expect(go(50, false, 0) == nil && go(30, false, 10) == .on, "on at the low level")
        expect(go(30, false, 40) == nil, "only once")
        expect(go(29, false, 1000) == .on, "again when the charger did not follow")
        expect(go(50, true, 2000) == nil && go(80, true, 3000) == .off, "off at the high level")
        expect(go(80, false, 3030) == nil, "then rests")
        expect(go(30, false, 3100) == .on, "the other way is never held back")
    }

    static func health() {
        var h = HealthHistory()
        let calendar = Calendar(identifier: .gregorian)
        expect(h.record(now: t0, health: 96, cycles: 50, capacity: 6000, percent: 60, calendar: calendar), "first day")
        expect(!h.record(now: t0, health: 96, cycles: 50, capacity: 6000, percent: 70, calendar: calendar), "nothing new")
        expect(h.record(now: t0, health: 96, cycles: 50, capacity: 6000, percent: 40, calendar: calendar) && h.days.count == 1 && h.days[0].lowest == 40, "lowest of the day")
        expect(!h.record(now: t0 - 5 * 86400, health: 90, cycles: 1, capacity: 1, percent: 1, calendar: calendar) && h.days.count == 1, "a clock set back")
        expect(h.healthPerYear == nil, "no trend from one day")
        for i in 1...200 { h.record(now: t0 + Double(i) * 86400, health: 96 - Double(i) * 0.01, cycles: 50, capacity: 6000, percent: 50, calendar: calendar) }
        expect(abs(h.healthPerYear! + 3.65) < 0.05, "loses 3.65% per year")
    }

    static func commands() {
        // Run the script for real: odd folder names must not become commands.
        let dir = NSTemporaryDirectory() + "bg test '$(touch pwned)'; \(UUID().uuidString)"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let script = restartScript(title: "x\n$(touch pwned)", directory: dir, environment: ["PATH": "/bin:/usr/bin", "TOKEN": "secret"],
                                   arguments: ["/bin/echo", "it's", "$HOME", "`id`"])
        expect(!script.contains("secret"), "other variables are left out")
        let file = dir + "/run.sh"
        try! script.write(toFile: file, atomically: true, encoding: .utf8)
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [file]
        p.standardOutput = pipe
        try! p.run()
        p.waitUntilExit()
        expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "it's $HOME `id`\n", "arguments arrive as they were")
        expect((try! FileManager.default.contentsOfDirectory(atPath: dir)).isEmpty, "removes itself and runs nothing else")
    }

    static func jobs() {
        func problem(_ args: String...) -> Bool { (try? RunOptions.parse(args)) == nil }
        let o = try! RunOptions.parse(["--at", "30", "--signal", "sigusr1", "--auto-resume", "--resume", "x --resume", "--", "python", "train.py", "--at", "5"])
        expect(o.level == 30 && o.signal == "USR1" && o.autoResume && o.resumeCommand == "x --resume", "options")
        expect(o.command == ["python", "train.py", "--at", "5"], "the command keeps its own options")
        expect(try! RunOptions.parse(["make", "-j8"]).command == ["make", "-j8"], "-- is optional")
        expect(problem() && problem("--") && problem("--at") && problem("--at", "200", "x") && problem("--signal", "KILL", "x") && problem("--what", "x"), "mistakes")
        expect(defaultJobName(["python3.12", "-u", "src/train.py", "--lr", "1"]) == "train.py" && defaultJobName(["/usr/bin/make", "all"]) == "make", "named after the script")
        expect(defaultJobName(["sh", "-c", "sleep 5; echo hi"]) == "sh" && defaultJobName(["python"]) == "python", "not after code")
        expect(shouldPause(percent: 25, onBattery: true, level: 25) && !shouldPause(percent: 25, onBattery: false, level: 25), "pauses on battery only")
        expect(!mayResume(percent: 26, onBattery: false, level: 25) && mayResume(percent: 30, onBattery: false, level: 25), "waits for a margin")
        expect(defaultJobLevel(threshold: 20) == 25, "before the shutdown")
    }
}
