import SwiftUI

struct ActivityView: View {
    @EnvironmentObject var guardian: GuardController
    @State private var exportDocument: ActivityLogCSV?
    @State private var isExporting = false
    @State private var exportError: String?

    var body: some View {
        PageScroll {
            PageHeader(title: "Activity", subtitle: "Warnings, cancelled shutdowns and shutdowns from the helper log")

            HStack {
                Text("Latest \(guardian.events.count) events (up to 200)")
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Export CSV") {
                    exportDocument = ActivityLogCSV(events: guardian.events)
                    isExporting = true
                }
                .cdButton()
                .disabled(guardian.events.isEmpty)
                .help("Save the displayed events, newest first, with UTC timestamps.")
            }

            if guardian.events.isEmpty {
                Surface {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 22))
                            .foregroundStyle(Theme.textMuted)
                        Text("Nothing yet")
                            .font(Theme.font(13, .medium))
                        Text("Events show up here once the battery reaches your shutdown level.")
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.textMuted)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(guardian.events.enumerated()), id: \.element.id) { index, event in
                        EventRow(event: event)
                        if index < guardian.events.count - 1 {
                            Rectangle().fill(Theme.border).frame(height: 1)
                        }
                    }
                }
                .background(Theme.bgSurface)
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusMd).stroke(Theme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
            }

            HStack {
                Chip(text: GuardController.logPath)
                Spacer()
                Button("Open log in Console") {
                    NSWorkspace.shared.open([URL(fileURLWithPath: GuardController.logPath)],
                                            withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"),
                                            configuration: NSWorkspace.OpenConfiguration())
                }
                .cdButton()
            }
        }
        .fileExporter(isPresented: $isExporting, document: exportDocument,
                      contentType: .commaSeparatedText, defaultFilename: "Battery-Guard-Activity.csv") { result in
            if case .failure(let error) = result {
                exportError = error.localizedDescription
            }
        }
        .alert("Could not export activity", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }
}

struct EventRow: View {
    let event: GuardController.LogEvent

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 18)
            Text(event.message)
                .font(Theme.font(13))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
            Spacer()
            Text(event.date?.formatted(.dateTime.day().month(.abbreviated).hour().minute()) ?? "earlier")
                .font(Theme.mono(11))
                .foregroundStyle(Theme.textMuted)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var icon: String {
        switch event.kind {
        case .shutdown: "power"
        case .slept: "moon"
        case .cancelled: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .other: "info.circle"
        }
    }

    private var color: Color {
        switch event.kind {
        case .shutdown: Theme.danger
        case .slept: Theme.warning
        case .cancelled: Theme.success
        case .warning: Theme.warning
        case .other: Theme.textSecondary
        }
    }
}

struct AboutView: View {
    var body: some View {
        PageScroll {
            PageHeader(title: "How it works", subtitle: "What runs on your Mac and where it lives")

            Surface(title: "Why a helper") {
                Text("macOS only forces a shutdown when the battery is nearly empty, and an ordinary app cannot shut the Mac down by itself. Battery Guard installs a small root job that does the shutdown, and this app controls it.")
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Surface(title: "What happens at your shutdown level") {
                VStack(alignment: .leading, spacing: 12) {
                    Step(n: 1, text: "The helper checks the battery every 30 seconds and right after the Mac wakes.")
                    Step(n: 2, text: "On battery at or below your level, it starts the warning countdown. This app shows a panel over every window.")
                    Step(n: 3, text: "Plugging in the charger, snoozing or turning protection off stops the countdown.")
                    Step(n: 4, text: "When the countdown ends, your apps are asked to quit, so they can save or ask about unsaved work. Then the Mac shuts down.")
                    Step(n: 5, text: "If an app stays open, the Mac sleeps instead. Sleep keeps unsaved work.")
                }
            }

            Surface(title: "What Resources does") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("It watches your own processes without administrator rights. It only acts on what you turn on.")
                        .font(Theme.font(13))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Step(n: 1, text: "Auto-stop asks an idle service to quit. It never forces it, and never touches one with open connections.")
                    Step(n: 2, text: "Slow down uses the macOS background setting. Apps return to full speed in front, on the charger and when you quit Battery Guard.")
                    Step(n: 3, text: "Release ends caffeinate. The script it was started for keeps running.")
                }
            }

            Surface(title: "Files") {
                VStack(alignment: .leading, spacing: 8) {
                    FileRow(label: "Helper", path: GuardController.scriptPath)
                    FileRow(label: "Launch job", path: GuardController.plistPath)
                    FileRow(label: "Settings", path: GuardController.confPath)
                    FileRow(label: "Log", path: GuardController.logPath)
                    FileRow(label: "Command", path: "~/Library/Application Support/BatteryGuard/bin/bguard")
                    FileRow(label: "Script", path: "~/Library/Application Support/BatteryGuard/before-shutdown.sh")
                }
            }
        }
    }
}

private struct Step: View {
    let n: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)")
                .font(Theme.font(11, .semibold))
                .frame(width: 20, height: 20)
                .background(Theme.bgElevated)
                .clipShape(Circle())
            Text(text)
                .font(Theme.font(13))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct FileRow: View {
    let label: String
    let path: String

    var body: some View {
        HStack {
            Text(label)
                .font(Theme.font(13))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 90, alignment: .leading)
            Chip(text: path)
            Spacer()
        }
    }
}
