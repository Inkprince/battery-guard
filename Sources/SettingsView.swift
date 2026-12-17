import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var guardian: GuardController
    @EnvironmentObject var updater: Updater
    @AppStorage("showMenuBarItem") var showMenuBarItem = true

    var body: some View {
        PageScroll {
            PageHeader(title: "Settings", subtitle: "Choose when your Mac shuts down and how much warning you get")

            if !guardian.canSaveSettings {
                Surface {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warning)
                        Text("Install or update the helper before changing these settings.")
                            .font(Theme.font(13))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Install helper") { guardian.installHelper() }.cdButton(.primary)
                    }
                }
            }

            Surface(title: "Automatic shutdown", subtitle: "Applies only while the Mac runs on battery") {
                VStack(alignment: .leading, spacing: 18) {
                    SettingRow(label: "Shut down automatically",
                               help: "Turn this off to keep the helper installed without it shutting anything down.") {
                        CDToggle(isOn: $guardian.enabled)
                    }
                    Divider().overlay(Theme.border)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Shut down at")
                                .font(Theme.font(13))
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Chip(text: "\(guardian.threshold)%", color: Theme.textPrimary)
                        }
                        CDSlider(value: Binding(get: { Double(guardian.threshold) },
                                                set: { guardian.threshold = Int($0) }),
                                 range: 5...50, step: 1)
                        HStack {
                            Text("5%"); Spacer(); Text("50%")
                        }
                        .font(Theme.font(11))
                        .foregroundStyle(Theme.textMuted)
                    }
                    Divider().overlay(Theme.border)
                    SettingRow(label: "Warning time",
                               help: "How long you get to plug in or snooze before the Mac shuts down.") {
                        Segmented(selection: $guardian.grace, options: [
                            (15, "15 s"), (30, "30 s"), (60, "1 min"), (120, "2 min"), (300, "5 min"),
                        ])
                    }
                    Divider().overlay(Theme.border)
                    SettingRow(label: "Snooze",
                               help: guardian.isSnoozed
                                   ? "Snoozed until \(guardian.snoozeUntil!.formatted(date: .omitted, time: .shortened))."
                                   : "Pause automatic shutdown for a while, then it turns itself back on.") {
                        if guardian.isSnoozed {
                            Button("Resume now") { guardian.resume() }.cdButton(.primary)
                        } else {
                            HStack(spacing: 6) {
                                Button("30 min") { guardian.snooze(minutes: 30) }.cdButton()
                                Button("1 h") { guardian.snooze(minutes: 60) }.cdButton()
                                Button("3 h") { guardian.snooze(minutes: 180) }.cdButton()
                            }
                        }
                    }
                }
                .disabled(!guardian.canSaveSettings)
                .opacity(guardian.canSaveSettings ? 1 : 0.5)
            }

            Surface(title: "App") {
                VStack(alignment: .leading, spacing: 18) {
                    SettingRow(label: "Open at login", help: "Start Battery Guard in the menu bar when you sign in.") {
                        CDToggle(isOn: Binding(get: { guardian.opensAtLogin },
                                               set: { guardian.setOpensAtLogin($0) }))
                    }
                    Divider().overlay(Theme.border)
                    SettingRow(label: "Show in menu bar", help: "Battery level and quick controls in the menu bar.") {
                        CDToggle(isOn: $showMenuBarItem)
                    }
                    Divider().overlay(Theme.border)
                    SettingRow(label: "Update automatically",
                               help: "Download new versions in the background. They install the next time Battery Guard restarts.") {
                        CDToggle(isOn: $updater.automatic)
                    }
                    Divider().overlay(Theme.border)
                    SettingRow(label: "Updates", help: updater.summary) {
                        switch updater.state {
                        case .ready:
                            Button("Restart now") { updater.restartNow() }.cdButton(.primary)
                        case .manual:
                            Button("Download") { NSWorkspace.shared.open(Updater.releasesPage) }.cdButton(.primary)
                        default:
                            Button("Check now") { updater.check() }
                                .cdButton()
                                .disabled(updater.isBusy)
                        }
                    }
                }
            }

            Surface(title: "System helper",
                    subtitle: "A small root job that checks the battery every 30 seconds and runs the shutdown. It keeps working when this app is closed.") {
                HStack(spacing: 8) {
                    let (color, text) = protectionSummary(guardian)
                    StatusDot(color: color)
                    Text(text).font(Theme.font(13)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button(guardian.helperStatus == .notInstalled ? "Install" : "Reinstall") {
                        guardian.installHelper()
                    }
                    .cdButton()
                    if guardian.helperStatus == .running {
                        Button("Stop") { guardian.stopHelper() }.cdButton()
                    }
                    if guardian.helperStatus != .notInstalled {
                        Button("Remove") { guardian.removeHelper() }.cdButton(.danger)
                    }
                }
                .disabled(guardian.busy)
                if let error = guardian.lastError {
                    Text(error)
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.danger)
                        .padding(.top, 10)
                }
            }
        }
    }
}

struct SettingRow<Control: View>: View {
    let label: String
    let help: String
    @ViewBuilder var control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.textPrimary)
                Text(help)
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 16)
            control
        }
    }
}
