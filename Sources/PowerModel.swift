import Foundation

// Decisions about power: whether the charger keeps up, how long the battery
// lasts and what would make it last longer, what sleep cost, when to switch a
// smart plug, and how battery health changes. Nothing here calls the system,
// so it can be tested directly (scripts/test-power.sh).

// MARK: - Power right now

struct PowerReading: Equatable {
    var date: Date
    var onAC: Bool
    /// Into the battery is positive, out of it is negative.
    var batteryWatts: Double
    /// What the whole Mac uses. Nil when the battery controller does not say.
    var systemWatts: Double?
    var adapterWatts: Int?
}

/// The last ten minutes of readings. One reading says little, because the load
/// jumps around from second to second.
struct PowerHistory {
    static let window = 600.0
    /// A gap this long means the Mac slept, so older readings say nothing.
    static let longestGap = 150.0

    private(set) var readings: [PowerReading] = []

    mutating func add(_ r: PowerReading) {
        if let last = readings.last, last.onAC != r.onAC || r.date.timeIntervalSince(last.date) > Self.longestGap { readings = [] }
        readings.append(r)
        readings.removeAll { r.date.timeIntervalSince($0.date) > Self.window }
    }

    var span: Double {
        guard let a = readings.first, let b = readings.last else { return 0 }
        return b.date.timeIntervalSince(a.date)
    }

    private func average(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    var averageBattery: Double? { average(readings.map(\.batteryWatts)) }

    /// What the Mac uses. On battery, everything it uses comes out of the battery.
    var averageLoad: Double? {
        if let measured = average(readings.compactMap(\.systemWatts)), measured > 0.5 { return measured }
        guard let last = readings.last, !last.onAC, let battery = averageBattery, battery < 0 else { return nil }
        return -battery
    }
}

// MARK: - Weak charger

struct WeakCharger: Equatable {
    let adapterWatts: Int?
    let loadWatts: Double?
    let drainWatts: Double
}

/// A good charger also lets the battery help for a moment when the load peaks,
/// so this needs five minutes of steady drain before it says anything.
func weakCharger(_ history: PowerHistory) -> WeakCharger? {
    guard let last = history.readings.last, last.onAC, history.span >= 300,
          let battery = history.averageBattery, battery < -1.5,
          history.readings.suffix(3).allSatisfy({ $0.batteryWatts < 0 })
    else { return nil }
    return WeakCharger(adapterWatts: last.adapterWatts, loadWatts: history.averageLoad, drainWatts: -battery)
}

func describe(_ weak: WeakCharger) -> String {
    let drain = String(format: "%.0f W", max(1, weak.drainWatts))
    guard let adapter = weak.adapterWatts, adapter > 0 else {
        return "The Mac is plugged in but still draws \(drain) from the battery."
    }
    guard let load = weak.loadWatts, load > Double(adapter) * 0.8 else {
        return "Your \(adapter) W charger is connected, but the Mac still draws \(drain) from the battery. Check the cable and the port."
    }
    return "Your \(adapter) W charger can't keep up. The Mac uses \(String(format: "%.0f W", load)), so \(drain) comes from the battery."
}

// MARK: - Last until

struct Runway: Equatable {
    /// Hours until the limit at the current use.
    let hours: Double
    /// The most the Mac may use to reach the goal.
    let budgetWatts: Double
    let loadWatts: Double
    let goalHours: Double

    var reachesGoal: Bool { hours >= goalHours }
    var missingMinutes: Int { max(0, Int(((goalHours - hours) * 60).rounded(.up))) }
}

/// `limit` is the level the Mac shuts down at, or 0 without protection.
func runway(percent: Int, limit: Int, capacityWh: Double, loadWatts: Double, goal: Date, now: Date) -> Runway? {
    let goalHours = goal.timeIntervalSince(now) / 3600
    guard loadWatts > 0.2, capacityWh > 1, goalHours > 0 else { return nil }
    let usable = capacityWh * Double(max(0, percent - limit)) / 100
    return Runway(hours: usable / loadWatts, budgetWatts: usable / goalHours, loadWatts: loadWatts, goalHours: goalHours)
}

/// Extra minutes before the limit when something that uses `watts` stops.
func minutesGained(stopping watts: Double, runway: Runway) -> Int {
    // Never promise that one app is nearly all of the load.
    let saved = min(max(0, watts), runway.loadWatts * 0.8)
    return Int((runway.hours * (runway.loadWatts / (runway.loadWatts - saved) - 1) * 60).rounded(.down))
}

/// The next time the clock shows `hour:minute`, today or tomorrow.
func nextOccurrence(ofMinute minute: Int, after now: Date, calendar: Calendar = .current) -> Date? {
    calendar.nextDate(after: now, matching: DateComponents(hour: minute / 60, minute: minute % 60), matchingPolicy: .nextTime)
}

/// The earliest time the Mac can leave the charger and still reach the goal.
struct UnplugPlan {
    enum Advice: Equatable {
        case ready
        case wait(until: Date, percent: Int)
        case draining
        case stayPluggedIn
        case plugTurnsOff(at: Int)
    }

    let goal: Date
    let ifUnpluggedNow: Runway
    let chargeWatts: Double
    let advice: Advice
}

extension PowerHistory {
    func unplugPlan(percent: Int, limit: Int, capacityWh: Double, charging: Bool,
                    plugOff: Int?, goal: Date, now: Date) -> UnplugPlan? {
        // Never use the preceding battery session, a single spike, or pre-sleep data.
        guard let last = readings.last, last.onAC,
              let firstLoad = readings.first(where: { $0.systemWatts != nil }),
              last.date.timeIntervalSince(firstLoad.date) >= 60,
              (0...Self.longestGap).contains(now.timeIntervalSince(last.date)),
              last.systemWatts != nil, let load = averageLoad, load.isFinite,
              let net = averageBattery, net.isFinite, capacityWh.isFinite,
              (0...100).contains(percent), (0...50).contains(limit),
              let current = runway(percent: percent, limit: limit, capacityWh: capacityWh,
                                   loadWatts: load, goal: goal, now: now) else { return nil }

        // The adapter also powers the Mac. Only net power into the battery counts.
        let rate = charging && last.batteryWatts > 0 ? max(0, net) : 0
        func plan(_ advice: UnplugPlan.Advice) -> UnplugPlan {
            UnplugPlan(goal: goal, ifUnpluggedNow: current, chargeWatts: rate, advice: advice)
        }
        if current.reachesGoal { return plan(.ready) }
        if last.batteryWatts < 0 || net < 0 { return plan(.draining) }

        // Each hour on AC adds 'rate' Wh and removes 'load' Wh from the trip.
        // Keep a negative balance below the reserve. Even a full battery can
        // only cover the last 'fullHours' of a long trip.
        let whPerPoint = capacityWh / 100
        let available = Double(percent - limit) * whPerPoint
        let fullHours = Double(100 - limit) * whPerPoint / load
        let deficit = load * current.goalHours - available
        let waitHours = max(deficit / (load + rate), current.goalHours - fullHours)
        func projectedPercent(after hours: Double) -> Double {
            min(100, Double(percent) + rate * hours / whPerPoint)
        }
        if let plugOff, percent >= plugOff || projectedPercent(after: waitHours) > Double(plugOff) {
            return plan(.plugTurnsOff(at: plugOff))
        }

        // Round up to the next clock minute so we never suggest leaving early.
        let departure = now.addingTimeInterval(waitHours * 3600)
        let minute = (departure.timeIntervalSinceReferenceDate / 60).rounded(.up)
        let until = Date(timeIntervalSinceReferenceDate: minute * 60)
        guard until < goal else { return plan(.stayPluggedIn) }
        let projected = projectedPercent(after: until.timeIntervalSince(now) / 3600)
        return plan(.wait(until: until, percent: min(plugOff ?? 100, Int(projected.rounded()))))
    }
}

// MARK: - Sleep

struct SleepReport: Codable, Equatable {
    var start: Date
    var end: Date
    var startPercent: Int
    var endPercent: Int
    /// Times macOS woke up briefly with the screen off.
    var darkWakes: Int
    /// What asked for those wakeups, most frequent first.
    var reasons: [String]

    var hours: Double { end.timeIntervalSince(start) / 3600 }
    var lost: Int { startPercent - endPercent }
    var percentPerHour: Double { hours > 0 ? Double(lost) / hours : 0 }
}

/// Reads the sleep lines of `pmset -g log`. A night is many short sleeps with
/// brief wakeups between them, so it lasts until a full "Wake".
func sleepReports(log: String, minimumHours: Double = 1) -> [SleepReport] {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"

    func charge(_ line: Substring) -> Int? {
        guard let r = line.range(of: "(Charge:") else { return nil }
        return Int(line[r.upperBound...].prefix(while: \.isNumber))
    }

    var reports: [SleepReport] = []
    var current: SleepReport?
    var counts: [String: Int] = [:]
    var onBattery = true
    for line in log.split(separator: "\n") where line.count > 30 {
        let rest = line.dropFirst(26)
        let isSleep = rest.hasPrefix("Sleep "), isDark = rest.hasPrefix("DarkWake "), isWake = rest.hasPrefix("Wake ")
        guard isSleep || isDark || isWake, let percent = charge(line), let date = formatter.date(from: String(line.prefix(25))) else { continue }
        if line.range(of: "Using AC", options: .caseInsensitive) != nil { onBattery = false }
        if isSleep, current == nil {
            current = SleepReport(start: date, end: date, startPercent: percent, endPercent: percent, darkWakes: 0, reasons: [])
            onBattery = line.range(of: "Using Batt", options: .caseInsensitive) != nil
            counts = [:]
        } else if isDark, current != nil {
            current?.darkWakes += 1
            counts[wakeReason(String(rest)), default: 0] += 1
        } else if isWake, var done = current {
            done.end = date
            done.endPercent = percent
            done.reasons = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(3).map(\.key)
            if onBattery, done.hours >= minimumHours, done.lost >= 0 { reports.append(done) }
            current = nil
        }
    }
    return reports
}

func wakeReason(_ line: String) -> String {
    let text = line.lowercased()
    if text.contains("rtc/maintenance") { return "macOS maintenance" }
    if text.contains("rtc/") { return "scheduled background work" }
    if text.contains("wifi") || text.contains("wlan") || text.contains("arpt") { return "Wi-Fi" }
    if text.contains("bluetooth") || text.contains(" bt") { return "Bluetooth" }
    if text.contains("usb") || text.contains("xhc") { return "a USB device" }
    if text.contains("lid") { return "the lid" }
    return "other hardware"
}

// MARK: - Smart plug

enum PlugAction: String, Codable, Equatable { case on, off }

/// Decides when to run the user's shortcuts. It acts once when a level is
/// reached. If the charger does not follow, it tries again after 15 minutes.
struct PlugRule: Codable, Equatable {
    static let retry = 900.0

    var last: PlugAction?
    var lastRun: Date?

    mutating func decide(percent: Int, onAC: Bool, low: Int, high: Int, now: Date) -> PlugAction? {
        let wanted: PlugAction
        if percent <= low, !onAC { wanted = .on } else if percent >= high, onAC { wanted = .off } else { return nil }
        if last == wanted, let lastRun, now.timeIntervalSince(lastRun) < Self.retry { return nil }
        last = wanted
        lastRun = now
        return wanted
    }
}

// MARK: - Battery health over time

struct HealthDay: Codable, Equatable, Identifiable {
    /// Start of the day.
    var date: Date
    var health: Double
    var cycles: Int
    var capacity: Int
    var lowest: Int

    var id: Date { date }
}

struct HealthHistory: Codable, Equatable {
    static let keep = 1830 // five years

    private(set) var days: [HealthDay] = []

    /// Returns true when something changed and needs saving.
    @discardableResult
    mutating func record(now: Date, health: Double, cycles: Int, capacity: Int, percent: Int, calendar: Calendar = .current) -> Bool {
        let today = calendar.startOfDay(for: now)
        if let last = days.last, last.date == today {
            var day = last
            day.health = health
            day.cycles = cycles
            day.capacity = capacity
            day.lowest = min(day.lowest, percent)
            guard day != last else { return false }
            days[days.count - 1] = day
            return true
        }
        // A clock set back must not put days out of order.
        if let last = days.last, last.date > today { return false }
        days.append(HealthDay(date: today, health: health, cycles: cycles, capacity: capacity, lowest: percent))
        if days.count > Self.keep { days.removeFirst(days.count - Self.keep) }
        return true
    }

    /// Change in health per year. The controller's estimate moves by a percent
    /// or two from day to day, so this says nothing before 60 days.
    var healthPerYear: Double? {
        guard let first = days.first, let last = days.last, days.count >= 10 else { return nil }
        guard last.date.timeIntervalSince(first.date) >= 60 * 86400 else { return nil }
        let xs = days.map { $0.date.timeIntervalSince(first.date) / (365.25 * 86400) }
        let mx = xs.reduce(0, +) / Double(xs.count), my = days.map(\.health).reduce(0, +) / Double(days.count)
        let top = zip(xs, days).reduce(0) { $0 + ($1.0 - mx) * ($1.1.health - my) }
        let bottom = xs.reduce(0) { $0 + ($1 - mx) * ($1 - mx) }
        return bottom > 0 ? top / bottom : nil
    }
}

// MARK: - Commands saved for later

/// Quotes text for sh, so a folder called "a; rm -rf ~" stays a folder.
func shellQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Only these are kept from a program's environment. The rest can hold passwords.
let keptEnvironment = ["PATH", "VIRTUAL_ENV", "CONDA_PREFIX", "CONDA_DEFAULT_ENV"]

func restartScript(title: String, directory: String, environment: [String: String], arguments: [String]) -> String {
    let exports = keptEnvironment.compactMap { key in environment[key].map { "export \(key)=\(shellQuoted($0))\n" } }.joined()
    return """
    #!/bin/sh
    # Written by Battery Guard to start \(title.filter { $0.isLetter || $0.isNumber || " .-_".contains($0) }) again.
    rm -f "$0"
    \(exports)cd \(shellQuoted(directory)) || exit 1
    exec \(arguments.map(shellQuoted).joined(separator: " "))

    """
}
