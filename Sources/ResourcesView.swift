import SwiftUI

struct ResourcesView: View {
    @EnvironmentObject var resources: ResourceMonitor

    var body: some View {
        PageScroll {
            PageHeader(title: "Resources", subtitle: "What uses your memory, SSD and battery, and what you can stop")

            if let alert = resources.alert { MemoryBanner(alert: alert) }
            if let message = resources.message {
                Surface {
                    HStack(spacing: 12) {
                        Image(systemName: "info.circle").foregroundStyle(Theme.textSecondary)
                        Text(message)
                            .font(Theme.font(13))
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Dismiss") { resources.message = nil }.cdButton()
                    }
                }
            }

            if let report = resources.report {
                MemorySummary(report: report)
                ServicesCard(services: report.services)
                BlockersCard(blockers: report.blockers)
                AppsCard(report: report)
                if !resources.actions.isEmpty { ActionsCard(actions: resources.actions) }
            } else {
                Surface {
                    Text("Reading running processes")
                        .font(Theme.font(13))
                        .foregroundStyle(Theme.textMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                }
            }
        }
        .onAppear { resources.setLive(true) }
        .onDisappear { resources.setLive(false) }
    }
}

struct MemoryBanner: View {
    @EnvironmentObject var resources: ResourceMonitor
    let alert: MemoryAlert

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            VStack(alignment: .leading, spacing: 8) {
                Text("Memory is full. macOS wrote \(formatBytes(alert.written)) of swap to the SSD in 10 minutes.")
                    .font(Theme.font(13, .medium))
                Text(alert.advice)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.textSecondary)
                HStack(spacing: 8) {
                    if let service = alert.service {
                        Button("Stop \(service.match.title)") {
                            resources.stop(service)
                            resources.dismissAlert()
                        }
                        .cdButton()
                    }
                    Button("Dismiss") { resources.dismissAlert() }.cdButton()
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

private struct MemorySummary: View {
    let report: ResourceReport

    var body: some View {
        let idle = report.services.filter { $0.use == .idle }
        HStack(spacing: 12) {
            StatTile(label: "Swap today", value: formatBytes(report.swapToday),
                     detail: report.swapCountingSince.map { "since \($0.formatted(date: .omitted, time: .shortened))" } ?? "written to SSD")
                .help("When memory is full, macOS moves it to the SSD. This wears the SSD and uses power.")
            StatTile(label: "Swap in use", value: formatBytes(report.swapUsed), detail: "of \(formatBytes(report.swapTotal))")
            StatTile(label: "Pressure", value: pressure, detail: "from macOS")
            StatTile(label: "Held idle", value: formatBytes(idle.reduce(0) { $0 + $1.footprint }),
                     detail: idle.count == 1 ? "1 service" : "\(idle.count) services")
        }
    }

    private var pressure: String {
        switch report.pressure {
        case 4: "Critical"
        case 2: "High"
        default: "Normal"
        }
    }
}

// MARK: - Developer services

private struct ServicesCard: View {
    @EnvironmentObject var resources: ResourceMonitor
    let services: [DevService]
    @State private var confirming: DevService?

    var body: some View {
        Surface(title: "Developer services",
                subtitle: "Model servers, containers and dev servers. Idle means no connections and almost no CPU use since Battery Guard started watching.") {
            if services.isEmpty {
                Text("None running")
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.textMuted)
            } else {
                VStack(spacing: 12) {
                    ForEach(services) { service in
                        row(service)
                        Divider().overlay(Theme.border)
                    }
                    SettingRow(label: "Auto-stop after", help: "Applies to the services you turn on above.") {
                        Segmented(selection: $resources.idleMinutes, options: [(15, "15 min"), (30, "30 min"), (60, "1 h"), (120, "2 h")])
                    }
                }
            }
        }
        .confirmationDialog("Stop \(confirming?.match.title ?? "")?", isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }
        ), presenting: confirming) { service in
            Button("Stop", role: .destructive) { resources.stop(service) }
        } message: { service in
            Text("It looks in use: \(status(service)).")
        }
    }

    private func row(_ service: DevService) -> some View {
        HStack(spacing: 12) {
            StatusDot(color: service.use == .idle ? Theme.warning : Theme.success)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(service.match.title)
                        .font(Theme.font(13, .medium))
                        .lineLimit(1)
                    Chip(text: formatBytes(service.footprint), color: Theme.textPrimary)
                }
                Text(detail(service))
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .help("Started \(formatSpan(Date().timeIntervalSince(service.started))) ago")
            Spacer(minLength: 8)
            Text("Auto-stop")
                .font(Theme.font(12))
                .foregroundStyle(Theme.textSecondary)
            CDToggle(isOn: Binding(
                get: { resources.autoStop.contains(service.match.key) },
                set: { on in
                    if on { resources.autoStop.insert(service.match.key) } else { resources.autoStop.remove(service.match.key) }
                }))
                .accessibilityLabel("Auto-stop \(service.match.title)")
            let stopping = resources.stopping.contains(service.root)
            Button(stopping ? "Stopping" : "Stop") {
                if service.use == .idle { resources.stop(service) } else { confirming = service }
            }
            .cdButton()
            .disabled(stopping)
            .opacity(stopping ? 0.5 : 1)
        }
    }

    private func detail(_ service: DevService) -> String {
        var parts = [service.match.kind.label]
        if !service.ports.isEmpty { parts[0] += " on port " + service.ports.map(String.init).joined(separator: ", ") }
        parts.append(status(service))
        return parts.joined(separator: ", ")
    }

    private func status(_ service: DevService) -> String {
        switch service.use {
        case .idle: "idle for \(formatSpan(service.idleSeconds))"
        case .busy(let reason), .unknown(let reason): reason
        }
    }
}

// MARK: - Sleep blockers

private struct BlockersCard: View {
    @EnvironmentObject var resources: ResourceMonitor
    let blockers: [SleepBlocker]
    @State private var confirming: SleepBlocker?

    var body: some View {
        Surface(title: "Keeping the Mac awake", subtitle: "While any of these run, the Mac does not go to sleep on its own.") {
            if blockers.isEmpty {
                Text("Nothing right now")
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.textMuted)
            } else {
                VStack(spacing: 12) {
                    ForEach(Array(blockers.enumerated()), id: \.element.id) { index, blocker in
                        if index > 0 { Divider().overlay(Theme.border) }
                        row(blocker)
                    }
                }
            }
        }
        .confirmationDialog("Let the Mac sleep?", isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } }
        ), presenting: confirming) { blocker in
            Button("Release") { resources.release(blocker) }
        } message: { blocker in
            Text("caffeinate was started \(blocker.reason). That work keeps running, but pauses if the Mac goes to sleep.")
        }
    }

    private func row(_ blocker: SleepBlocker) -> some View {
        HStack(spacing: 12) {
            Image(systemName: blocker.keepsDisplayOn ? "sun.max" : blocker.kind == .audio ? "waveform" : "cup.and.saucer")
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(blocker.name) \(blocker.reason)")
                    .font(Theme.font(13, .medium))
                    .lineLimit(1)
                Text(detail(blocker))
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.textMuted)
            }
            Spacer(minLength: 8)
            if blocker.kind == .caffeinate {
                let releasing = !resources.stopping.isDisjoint(with: blocker.pids)
                Button(releasing ? "Releasing" : "Release") {
                    if blocker.forCommand { confirming = blocker } else { resources.release(blocker) }
                }
                .cdButton()
                .disabled(releasing)
                .opacity(releasing ? 0.5 : 1)
            }
        }
    }

    private func detail(_ blocker: SleepBlocker) -> String {
        var text = "For \(formatSpan(Date().timeIntervalSince(blocker.since)))"
        if blocker.kind == .caffeinate, blocker.pids.count > 1 { text += ", \(blocker.pids.count) processes" }
        if blocker.keepsDisplayOn { text += ", also keeps the display on" }
        return text
    }
}

// MARK: - Apps

private struct AppsCard: View {
    enum Order: Hashable { case memory, cpu, disk }

    @EnvironmentObject var resources: ResourceMonitor
    let report: ResourceReport
    @State private var order = Order.memory
    @State private var showsAll = false
    @State private var open: GroupKey?

    var body: some View {
        Surface(title: "Apps", subtitle: "Select an app to quit it or slow it down on battery. Disk writes count from when each process started.") {
            VStack(spacing: 0) {
                HStack {
                    Segmented(selection: $order, options: [(.memory, "Memory"), (.cpu, "CPU"), (.disk, "Disk writes")])
                    Spacer()
                    header("Memory"); header("CPU"); header("Written")
                }
                .padding(.bottom, 8)
                ForEach(showsAll ? sorted : Array(sorted.prefix(8))) { group in
                    Rectangle().fill(Theme.border).frame(height: 1)
                    AppRow(group: group, inUse: report.inUse.contains(group.key.id), isOpen: open == group.key) {
                        open = open == group.key ? nil : group.key
                    }
                }
                if sorted.count > 8 {
                    Button(showsAll ? "Show fewer" : "Show all \(sorted.count)") { showsAll.toggle() }
                        .cdButton()
                        .padding(.top, 12)
                }
            }
        }
    }

    private var sorted: [AppGroup] {
        switch order {
        case .memory: report.groups
        case .cpu: report.groups.sorted { ($0.cpu ?? 0) > ($1.cpu ?? 0) }
        case .disk: report.groups.sorted { $0.written > $1.written }
        }
    }

    private func header(_ text: String) -> some View {
        Text(text)
            .font(Theme.font(11))
            .foregroundStyle(Theme.textMuted)
            .frame(width: 72, alignment: .trailing)
    }
}

private struct AppRow: View {
    @EnvironmentObject var resources: ResourceMonitor
    let group: AppGroup
    let inUse: Bool
    let isOpen: Bool
    let toggle: () -> Void
    @State private var hovering = false

    private var isApp: Bool { group.key.kind == .app && !group.key.id.hasSuffix("/Battery Guard.app") }
    private var isSlow: Bool { resources.slowedApps.contains(group.key.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                icon.frame(width: 18, height: 18)
                Text(group.key.name)
                    .font(Theme.font(13, .medium))
                    .lineLimit(1)
                if group.pids.count > 1 {
                    Text("\(group.pids.count) processes")
                        .font(Theme.font(11))
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(1)
                }
                if isSlow { Chip(text: "slowed", color: Theme.success) }
                Spacer(minLength: 8)
                number(formatBytes(group.footprint), Theme.textPrimary)
                number(group.cpu.map { String(format: "%.0f%%", $0) } ?? "", Theme.textSecondary)
                number(formatBytes(group.written), Theme.textSecondary)
            }
            .padding(.vertical, 9)
            .background(hovering && isApp ? Theme.bgHover : .clear)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onPress { if isApp { toggle() } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isApp ? .isButton : [])

            if isOpen && isApp { actions.padding(.leading, 26).padding(.bottom, 12) }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingRow(label: "Slow down on battery",
                       help: inUse
                           ? "Runs at full speed for now because it is playing audio, in a call or keeping the Mac awake."
                           : "Limits its CPU and disk use while it is in the background and the Mac is unplugged. It saves power, not memory.") {
                CDToggle(isOn: Binding(
                    get: { resources.slowApps.contains(group.key.id) },
                    set: { on in
                        if on { resources.slowApps.insert(group.key.id) } else { resources.slowApps.remove(group.key.id) }
                    }))
                    .accessibilityLabel("Slow down \(group.key.name) on battery")
            }
            if resources.runningApp(group) != nil {
                HStack {
                    let quitting = !resources.stopping.isDisjoint(with: group.pids)
                    Button(quitting ? "Quitting" : "Quit \(group.key.name)") { resources.quit(group) }
                        .cdButton(.danger)
                        .disabled(quitting)
                        .opacity(quitting ? 0.5 : 1)
                    if isBrowser {
                        Text("To keep it open, turn on Memory Saver in its performance settings.")
                            .font(Theme.font(11))
                            .foregroundStyle(Theme.textMuted)
                    }
                }
            }
        }
    }

    private var isBrowser: Bool { ["Google Chrome", "Microsoft Edge", "Brave Browser"].contains(group.key.name) }

    @ViewBuilder private var icon: some View {
        if group.key.kind == .app {
            Image(nsImage: AppIcons.icon(for: group.key.id)).resizable()
        } else {
            Image(systemName: group.key.kind == .system ? "apple.logo" : "terminal")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textMuted)
        }
    }

    private func number(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(Theme.mono(12))
            .foregroundStyle(color)
            .lineLimit(1)
            .frame(width: 72, alignment: .trailing)
    }
}

private struct ActionsCard: View {
    let actions: [ResourceAction]

    var body: some View {
        Surface(title: "Recent actions") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(actions.prefix(8)) { action in
                    HStack {
                        Text(action.text)
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text(action.date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                            .font(Theme.mono(11))
                            .foregroundStyle(Theme.textMuted)
                    }
                }
            }
        }
    }
}
