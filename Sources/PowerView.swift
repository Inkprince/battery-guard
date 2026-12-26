import AppKit
import SwiftUI

struct PowerView: View {
    @EnvironmentObject var power: PowerMonitor
    @EnvironmentObject var resources: ResourceMonitor

    var body: some View {
        PageScroll {
            PageHeader(title: "Power", subtitle: "Where the battery goes and how to make it last")
            if let message = power.message {
                Surface {
                    HStack(spacing: 12) {
                        Text(message).font(Theme.font(13)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Dismiss") { power.message = nil }.cdButton()
                    }
                }
            }
            if let weak = power.weak { WeakChargerBanner(weak: weak) }
            LastUntilCard()
            JobsCard()
            SleepCard()
            PlugCard()
        }
        .onAppear {
            resources.setLive(true)
            power.readSleepLog()
            power.loadShortcuts()
        }
        .onDisappear { resources.setLive(false) }
    }
}

struct WeakChargerBanner: View {
    @EnvironmentObject var resources: ResourceMonitor
    let weak: WeakCharger

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "bolt.trianglebadge.exclamationmark.fill").foregroundStyle(Theme.warning)
            VStack(alignment: .leading, spacing: 4) {
                Text(describe(weak)).font(Theme.font(13, .medium))
                if let top = resources.report?.groups.filter({ $0.key.kind != .system }).max(by: { ($0.watts ?? 0) < ($1.watts ?? 0) }),
                   let watts = top.watts, watts >= 1 {
                    Text(String(format: "\(top.key.name) uses the most CPU power, about %.0f W.", watts))
                        .font(Theme.font(12)).foregroundStyle(Theme.textSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Theme.warning.opacity(0.1))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusMd).stroke(Theme.warning.opacity(0.35), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
    }
}

// MARK: - Last until

private struct LastUntilCard: View {
    @EnvironmentObject var battery: BatteryMonitor
    @EnvironmentObject var guardian: GuardController
    @EnvironmentObject var resources: ResourceMonitor
    @EnvironmentObject var power: PowerMonitor

    private var limit: Int { guardian.protecting ? guardian.threshold : 0 }

    var body: some View {
        Surface(title: "Last until", subtitle: "Pick a time to see when you can unplug or how to make the battery last.") {
            VStack(alignment: .leading, spacing: 14) {
                if let minute = power.goalMinute {
                    HStack(spacing: 8) {
                        Button("−30 min") { power.moveGoal(by: -30) }.cdButton().accessibilityLabel("30 minutes earlier")
                        Text(clock(minute))
                            .font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit()
                            .frame(minWidth: 104)
                        Button("+30 min") { power.moveGoal(by: 30) }.cdButton().accessibilityLabel("30 minutes later")
                        Spacer()
                        Button("Clear") { power.goalMinute = nil }.cdButton()
                    }
                    result
                } else {
                    HStack {
                        Text(power.loadWatts.map { String(format: "The Mac uses about %.0f W.", $0) } ?? "Measuring power use.")
                            .font(Theme.font(13)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Set a time") { power.startGoal() }.cdButton(.primary)
                    }
                }
            }
        }
    }

    @ViewBuilder private var result: some View {
        if !battery.state.onBattery {
            UnplugForecast()
        } else if let runway = power.runway(limit: limit) {
            HStack(spacing: 8) {
                StatusDot(color: runway.reachesGoal ? Theme.success : Theme.warning)
                Text(verdict(runway)).font(Theme.font(13, .medium)).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                StatTile(label: "Using now", value: String(format: "%.1f W", runway.loadWatts), detail: "10 minute average")
                StatTile(label: "Budget", value: String(format: "%.1f W", runway.budgetWatts), detail: "to reach your time")
                StatTile(label: "Time left", value: formatMinutes(max(0, Int(runway.hours * 60))), detail: limit > 0 ? "until \(limit)%" : "until empty")
            }
            let savers = power.savers(runway, report: resources.report)
            if !savers.isEmpty {
                Text("What would help").font(Theme.font(12, .medium)).foregroundStyle(Theme.textSecondary)
                ForEach(savers) { saver in SaverRow(saver: saver) }
                Text("Estimated from CPU power only. Models and games also use the GPU, so stopping them can help more.")
                    .font(Theme.font(11)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
            } else if !runway.reachesGoal {
                Text("No single app stands out. Lower the screen brightness or turn on Low Power Mode.")
                    .font(Theme.font(12)).foregroundStyle(Theme.textSecondary)
            }
        } else {
            Text("Measuring power use.").font(Theme.font(13)).foregroundStyle(Theme.textSecondary)
        }
    }

    private func verdict(_ r: Runway) -> String {
        r.reachesGoal ? "You'll make it, with \(formatMinutes(max(1, Int((r.hours - r.goalHours) * 60)))) to spare."
            : "The battery \(limit > 0 ? "reaches \(limit)%" : "runs out") \(formatMinutes(r.missingMinutes)) too early."
    }

    private func clock(_ minute: Int) -> String {
        let date = Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }
}

/// The menu and Power page share the same recommendation. The clock matters
/// even when the Mac is fully charged and the readings don't change.
struct UnplugForecast: View {
    @EnvironmentObject var battery: BatteryMonitor
    @EnvironmentObject var guardian: GuardController
    @EnvironmentObject var power: PowerMonitor
    var compact = false

    // A temporary snooze may expire while away from the charger.
    private var reserve: Int { guardian.helperStatus == .running && guardian.enabled ? guardian.threshold : 0 }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            if let plan = power.unplugPlan(limit: reserve) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: plan.advice == .ready ? "checkmark.circle.fill" : "clock")
                            .foregroundStyle(plan.advice == .ready ? Theme.success : Theme.accent)
                        Text(summary(plan)).font(Theme.font(compact ? 12 : 13, .medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !compact {
                        let current = plan.ifUnpluggedNow
                        HStack(spacing: 12) {
                            StatTile(label: "If you unplug now", value: formatMinutes(Int(current.hours * 60)),
                                     detail: reserve > 0 ? "until \(reserve)%" : "until empty")
                            StatTile(label: "Using now", value: String(format: "%.1f W", current.loadWatts),
                                     detail: "recent average")
                            StatTile(label: "To leave now", value: String(format: "%.1f W", current.budgetWatts),
                                     detail: "maximum average")
                        }
                        Text(detail(plan)).font(Theme.font(12)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if !compact {
                Text(battery.state == .noBattery ? "No battery found." :
                     "Waiting for a minute of power readings. Some Macs don’t report power use while plugged in.")
                    .font(Theme.font(13)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func summary(_ plan: UnplugPlan) -> String {
        func clock(_ date: Date) -> String {
            let time = date.formatted(date: .omitted, time: .shortened)
            return Calendar.current.isDateInTomorrow(date) ? "\(time) tomorrow" : time
        }
        let goal = clock(plan.goal)
        switch plan.advice {
        case .ready: return "Ready to unplug. The battery should last until \(goal)."
        case .wait(let until, let percent): return "Unplug around \(clock(until)) at about \(percent)% to last until \(goal)."
        case .draining: return "The battery is losing charge. Check the charger or reduce power use to reach \(goal)."
        case .stayPluggedIn: return "Plan to stay plugged in until \(goal) at this rate."
        case .plugTurnsOff(let level): return "Your smart plug switches off at \(level)%, too early to reach \(goal) at this rate."
        }
    }

    private func detail(_ plan: UnplugPlan) -> String {
        if plan.advice == .draining { return "Waiting for the battery to stop draining before estimating a departure time." }
        if plan.chargeWatts == 0 { return "Assumes the battery stays at its current level while plugged in." }
        return String(format: "Charging at %.1f W. The estimate can change as charging slows or your workload changes.", plan.chargeWatts)
    }
}

private struct SaverRow: View {
    @EnvironmentObject var resources: ResourceMonitor
    let saver: PowerSaver
    @State private var confirming = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(saver.name).font(Theme.font(13, .medium)).lineLimit(1)
                Text(String(format: "About %.1f W", saver.watts)).font(Theme.font(11)).foregroundStyle(Theme.textMuted)
            }
            Spacer()
            Chip(text: "+\(formatMinutes(saver.minutes))", color: Theme.success)
            switch saver.target {
            case .service(let service):
                let stopping = resources.stopping.contains(service.root)
                Button(stopping ? "Stopping" : "Stop") {
                    if service.use == .idle { resources.stop(service) } else { confirming = true }
                }
                .cdButton().disabled(stopping)
                .confirmationDialog("Stop \(saver.name)?", isPresented: $confirming) {
                    Button("Stop", role: .destructive) { resources.stop(service) }
                } message: { Text("It is in use right now.") }
            case .app(let group):
                if resources.slowApps.contains(group.key.id) {
                    Text("Slowed in background").font(Theme.font(12)).foregroundStyle(Theme.textSecondary)
                } else {
                    Button("Slow down") { resources.slowApps.insert(group.key.id) }.cdButton()
                        .help("Limits it while it is in the background and the Mac is on battery.")
                }
                if resources.runningApp(group) != nil { Button("Quit") { resources.quit(group) }.cdButton() }
            }
        }
    }
}

// MARK: - Jobs

private struct JobsCard: View {
    @EnvironmentObject var power: PowerMonitor
    private let example = "bguard run --at 25 -- python train.py"

    var body: some View {
        Surface(title: "Jobs", subtitle: "Start long work with bguard. It is told to save and stop before the battery runs low, and can carry on later.") {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(power.jobs) { job in
                    row(job)
                    Divider().overlay(Theme.border)
                }
                HStack(spacing: 8) {
                    Chip(text: example, color: Theme.textPrimary)
                    Spacer()
                    Button("Copy setup command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("sudo mkdir -p /usr/local/bin && sudo ln -sf \(shellQuoted(Store.toolPath)) /usr/local/bin/bguard", forType: .string)
                    }
                    .cdButton()
                    .help("Paste it in Terminal once, so you can type bguard.")
                }
            }
        }
    }

    private func row(_ job: Job) -> some View {
        let kept = JobStore.isKept(job)
        return HStack(spacing: 12) {
            StatusDot(color: kept && job.status == .running ? Theme.success : Theme.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.name).font(Theme.font(13, .medium)).lineLimit(1)
                Text(detail(job, kept: kept)).font(Theme.font(11)).foregroundStyle(Theme.textMuted).lineLimit(1)
            }
            Spacer()
            if !kept {
                Button("Remove") { power.forget(job) }.cdButton()
                Button("Resume") { power.resume(job) }.cdButton(.primary)
            }
        }
    }

    private func detail(_ job: Job, kept: Bool) -> String {
        if kept {
            switch job.status {
            case .running: return "Running, saves at \(job.level)%"
            case .saving: return "Saving its work"
            case .paused: return "Saved, carries on when the Mac charges"
            }
        }
        guard job.status == .paused, let at = job.pausedAt else { return "Stopped without saving" }
        return "Saved" + (job.pausedPercent.map { " at \($0)%" } ?? "") + ", \(at.formatted(date: .abbreviated, time: .shortened))"
    }
}

// MARK: - Sleep

private struct SleepCard: View {
    @EnvironmentObject var power: PowerMonitor

    var body: some View {
        Surface(title: "While it slept", subtitle: "Battery lost during sleep on battery, read from the macOS power log. A healthy Mac loses about 1% per hour or less.") {
            if power.sleeps.isEmpty {
                Text("No sleep of an hour or more on battery yet").font(Theme.font(13)).foregroundStyle(Theme.textMuted)
            } else {
                VStack(spacing: 12) {
                    ForEach(power.sleeps, id: \.start) { sleep in
                        HStack(spacing: 12) {
                            StatusDot(color: sleep.percentPerHour > 1.2 ? Theme.warning : Theme.success)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(sleep.start.formatted(.dateTime.weekday(.abbreviated).hour().minute())) to \(sleep.end.formatted(date: .omitted, time: .shortened))")
                                    .font(Theme.font(13, .medium))
                                Text(detail(sleep)).font(Theme.font(11)).foregroundStyle(Theme.textMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Chip(text: "−\(sleep.lost)%", color: Theme.textPrimary)
                        }
                    }
                }
            }
        }
    }

    private func detail(_ s: SleepReport) -> String {
        let rate = String(format: "%.1f%% per hour", s.percentPerHour)
        guard s.darkWakes > 0 else { return rate }
        return "\(rate), woke \(s.darkWakes) times" + (s.reasons.isEmpty ? "" : ", mostly for \(s.reasons[0])")
    }
}

// MARK: - Smart plug

private struct PlugCard: View {
    @EnvironmentObject var power: PowerMonitor

    private var ready: Bool { power.plugOnShortcut != nil && power.plugOffShortcut != nil }

    var body: some View {
        Surface(title: "Smart plug", subtitle: "Runs your Apple Shortcuts to switch the charger's plug, so the battery stays between two levels. Works while the Mac is awake and Battery Guard is open.") {
            VStack(alignment: .leading, spacing: 18) {
                SettingRow(label: "Switch the plug automatically", help: ready ? "Leave the charger connected to the Mac." : "Choose both shortcuts first.") {
                    CDToggle(isOn: $power.plugEnabled).disabled(!ready).opacity(ready ? 1 : 0.5)
                }
                Divider().overlay(Theme.border)
                SettingRow(label: "Plug on", help: "Runs on battery at or below this level.") {
                    HStack(spacing: 8) {
                        ShortcutMenu(name: $power.plugOnShortcut)
                        Segmented(selection: $power.plugLow, options: [(30, "30%"), (40, "40%"), (50, "50%")])
                    }
                }
                Divider().overlay(Theme.border)
                SettingRow(label: "Plug off", help: "Runs on the charger at or above this level.") {
                    HStack(spacing: 8) {
                        ShortcutMenu(name: $power.plugOffShortcut)
                        Segmented(selection: $power.plugHigh, options: [(70, "70%"), (80, "80%"), (90, "90%")])
                    }
                }
            }
        }
    }
}

private struct ShortcutMenu: View {
    @EnvironmentObject var power: PowerMonitor
    @Environment(\.snapshotMode) var snapshotMode
    @Binding var name: String?

    var body: some View {
        if snapshotMode {
            Chip(text: name ?? "Choose", color: Theme.textPrimary)
        } else {
            Menu(name ?? "Choose") {
                if power.shortcuts.isEmpty { Text("No shortcuts found") }
                ForEach(power.shortcuts, id: \.self) { item in Button(item) { name = item } }
            }
            .frame(width: 150)
        }
    }
}

// MARK: - Pick up where you left off

struct SessionCard: View {
    @EnvironmentObject var power: PowerMonitor
    let session: SavedSession

    var body: some View {
        Surface {
            HStack(spacing: 14) {
                Image(systemName: "arrow.uturn.backward.circle").font(.system(size: 18)).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pick up where you left off").font(Theme.font(14, .semibold))
                    Text("\(session.summary). Saved \(session.date.formatted(date: .abbreviated, time: .shortened)).")
                        .font(Theme.font(12)).foregroundStyle(Theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Dismiss") { power.forgetSession() }.cdButton()
                Button(power.restoring ? "Opening" : "Restore") { power.restoreSession() }.cdButton(.primary)
            }
            .disabled(power.restoring)
            .opacity(power.restoring ? 0.6 : 1)
        }
    }
}
