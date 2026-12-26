import AppKit
import Combine
import SwiftUI

@main
enum Main {
    /// The same program is the app and, with --cli, the `bguard` command.
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--cli" {
            exit(CommandLineTool.run(Array(CommandLine.arguments.dropFirst(2))))
        }
        BatteryGuardApp.main()
    }
}

struct BatteryGuardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @AppStorage("showMenuBarItem") var showMenuBarItem = true

    var body: some Scene {
        Window("Battery Guard", id: "main") {
            RootView()
                .environmentObject(delegate.battery)
                .environmentObject(delegate.guardian)
                .environmentObject(delegate.resources)
                .environmentObject(delegate.power)
                .environmentObject(delegate.updater)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 900, height: 620)

        MenuBarExtra(isInserted: $showMenuBarItem) {
            MenuBarPanel()
                .environmentObject(delegate.battery)
                .environmentObject(delegate.guardian)
                .environmentObject(delegate.resources)
                .environmentObject(delegate.power)
                .environmentObject(delegate.updater)
        } label: {
            MenuBarLabel(battery: delegate.battery, guardian: delegate.guardian)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let battery = BatteryMonitor()
    let guardian = GuardController()
    // Snapshot mode shows sample data and never watches or changes processes.
    lazy var resources = snapshotDirectory() == nil ? ResourceMonitor(battery: battery) : .sample(battery: battery)
    lazy var power = snapshotDirectory() == nil ? PowerMonitor(battery: battery) : .sample(battery: battery)
    let updater = Updater()
    private var countdownPanel: CountdownPanelController?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // An update downloaded earlier that couldn't be installed when the app
        // last quit (for example because the Mac shut down). Install it now and
        // open the new version.
        if snapshotDirectory() == nil, updater.installPendingUpdate(relaunch: true) {
            exit(0)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let dir = snapshotDirectory() {
            Snapshot.render(battery: battery, guardian: guardian, updater: updater, to: dir)
            exit(0)
        }
        countdownPanel = CountdownPanelController(guardian: guardian)
        _ = resources
        _ = power
        Store.installTool()
        updater.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        guardian.finishSaving()
        resources.restoreEverything()
        // Last, so settings are saved and slowed apps are restored before the swap.
        updater.installPendingUpdate(relaunch: false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func snapshotDirectory() -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

struct MenuBarLabel: View {
    @ObservedObject var battery: BatteryMonitor
    @ObservedObject var guardian: GuardController

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
            Text("\(battery.percent)%").monospacedDigit()
        }
    }

    private var symbol: String {
        if guardian.countdown != nil { return "exclamationmark.triangle.fill" }
        if battery.state == .charging { return "battery.100percent.bolt" }
        switch battery.percent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

struct MenuBarPanel: View {
    @EnvironmentObject var battery: BatteryMonitor
    @EnvironmentObject var guardian: GuardController
    @EnvironmentObject var resources: ResourceMonitor
    @EnvironmentObject var power: PowerMonitor
    @EnvironmentObject var updater: Updater
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(battery.percent)%")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(battery.state.label)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
            }

            if let countdown = guardian.countdown {
                CountdownBanner(countdown: countdown)
            }

            ProtectionPill()

            if guardian.helperStatus == .running && guardian.canSaveSettings {
                HStack {
                    Text("Shut down automatically")
                        .font(Theme.font(13))
                    Spacer()
                    CDToggle(isOn: $guardian.enabled)
                }
                if guardian.enabled {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("At")
                                .font(Theme.font(12))
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Chip(text: "\(guardian.threshold)%", color: Theme.textPrimary)
                        }
                        CDSlider(value: Binding(get: { Double(guardian.threshold) },
                                                set: { guardian.threshold = Int($0) }),
                                 range: 5...50)
                    }
                }
            }

            if let weak = power.weak { WeakChargerBanner(weak: weak) }
            if power.goalMinute != nil, !battery.state.onBattery, battery.state != .noBattery {
                UnplugForecast(compact: true)
            } else if let runway = power.runway(limit: guardian.protecting ? guardian.threshold : 0), !runway.reachesGoal {
                Text("The battery won't last until your time. It is \(formatMinutes(runway.missingMinutes)) short.")
                    .font(Theme.font(12)).foregroundStyle(Theme.warning)
            }

            if let alert = resources.alert {
                MemoryBanner(alert: alert)
            } else if let service = resources.report?.services.first(where: { $0.use == .idle && $0.footprint > 300 << 20 }) {
                Rectangle().fill(Theme.border).frame(height: 1)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(service.match.title)
                            .font(Theme.font(13))
                            .lineLimit(1)
                        Text("Idle, holds \(formatBytes(service.footprint))")
                            .font(Theme.font(11))
                            .foregroundStyle(Theme.textMuted)
                    }
                    Spacer()
                    let stopping = resources.stopping.contains(service.root)
                    Button(stopping ? "Stopping" : "Stop") { resources.stop(service) }
                        .cdButton()
                        .disabled(stopping)
                        .opacity(stopping ? 0.5 : 1)
                }
            }

            if let version = updater.readyVersion {
                HStack {
                    Text("Version \(version) is ready")
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Restart to update") { updater.restartNow() }.cdButton(.primary)
                }
            }

            Rectangle().fill(Theme.border).frame(height: 1)

            HStack {
                Button("Open Battery Guard") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .cdButton(.primary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.cdButton()
            }
        }
        .padding(16)
        .frame(width: 300)
        .background(Theme.bgSurface)
        .foregroundStyle(Theme.textPrimary)
        .preferredColorScheme(.dark)
    }
}
