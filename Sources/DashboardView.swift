import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var battery: BatteryMonitor
    @EnvironmentObject var guardian: GuardController
    @EnvironmentObject var power: PowerMonitor
    @Binding var page: Page

    var body: some View {
        PageScroll {
            PageHeader(title: "Dashboard", subtitle: "Live battery level and automatic shutdown status")

            if let countdown = guardian.countdown {
                CountdownBanner(countdown: countdown)
            } else if let session = power.session {
                SessionCard(session: session)
            }
            if let weak = power.weak { WeakChargerBanner(weak: weak) }

            HStack(alignment: .top, spacing: 16) {
                Surface {
                    HStack(spacing: 24) {
                        BatteryRing(percent: battery.percent, threshold: guardian.threshold,
                                    color: levelColor, armed: guardian.protecting)
                            .frame(width: 168, height: 168)
                        VStack(alignment: .leading, spacing: 12) {
                            InfoRow(label: "Power", value: battery.state.label)
                            InfoRow(label: timeLabel, value: timeValue)
                            InfoRow(label: "Shuts down at", value: guardian.protecting ? "\(guardian.threshold)%" : "Off")
                            InfoRow(label: "Until shutdown", value: untilShutdown)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity)
            }

            ProtectionCard(page: $page)

            Surface(title: "Battery health", subtitle: "Read from the battery controller every 30 seconds") {
                HStack(spacing: 12) {
                    StatTile(label: "Capacity", value: battery.healthPercent.map { String(format: "%.1f%%", $0) } ?? "n/a",
                             detail: capacityDetail)
                    StatTile(label: "Cycle count", value: battery.cycleCount.map(String.init) ?? "n/a",
                             detail: battery.designCycleCount.map { "of \($0) rated" } ?? "")
                    StatTile(label: "Voltage", value: battery.voltage.map { String(format: "%.2f V", $0) } ?? "n/a",
                             detail: "right now")
                    StatTile(label: "Last auto shutdown",
                             value: guardian.lastShutdown?.date?.formatted(.dateTime.day().month(.abbreviated)) ?? "None",
                             detail: guardian.lastShutdown?.date?.formatted(date: .omitted, time: .shortened) ?? "on record")
                }
            }
        }
    }

    private var levelColor: Color {
        switch battery.state {
        case .charging, .charged: return Theme.success
        case .pluggedIn, .noBattery: return Theme.accent
        case .battery:
            if guardian.enabled && battery.percent <= guardian.threshold { return Theme.danger }
            if guardian.enabled && battery.percent <= guardian.threshold + 10 { return Theme.warning }
            return Theme.accent
        }
    }

    private var timeLabel: String { battery.state == .charging ? "Full in" : "Time left" }

    private var timeValue: String {
        switch battery.state {
        case .charging: return battery.minutesToFull.map(formatMinutes) ?? "Estimating"
        case .battery: return battery.minutesToEmpty.map(formatMinutes) ?? "Estimating"
        case .charged, .pluggedIn: return "On power adapter"
        case .noBattery: return "n/a"
        }
    }

    private var untilShutdown: String {
        guard guardian.protecting else { return "Protection off" }
        guard battery.state.onBattery else { return "Not while plugged in" }
        if battery.percent <= guardian.threshold { return "Now" }
        guard let left = battery.minutesToEmpty, battery.percent > 0 else { return "Estimating" }
        let minutes = Double(left) * Double(battery.percent - guardian.threshold) / Double(battery.percent)
        return "About " + formatMinutes(max(1, Int(minutes)))
    }

    private var capacityDetail: String {
        guard let full = battery.fullChargeCapacity, let design = battery.designCapacity else { return "" }
        return "\(full) of \(design) mAh"
    }
}

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(Theme.font(10, .semibold))
                .kerning(0.6)
                .foregroundStyle(Theme.textMuted)
            Text(value)
                .font(Theme.font(14, .medium))
                .foregroundStyle(Theme.textPrimary)
        }
    }
}

struct StatTile: View {
    let label: String
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(Theme.font(11))
                .foregroundStyle(Theme.textMuted)
            Text(value)
                .font(Theme.font(18, .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(detail)
                .font(Theme.font(11))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bgElevated)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
    }
}

struct BatteryRing: View {
    let percent: Int
    let threshold: Int
    let color: Color
    let armed: Bool

    var body: some View {
        ZStack {
            Circle()
                .stroke(Theme.border, lineWidth: 12)
            Circle()
                .trim(from: 0, to: CGFloat(percent) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.4), value: percent)
            if armed {
                // Marker where the shutdown happens.
                Capsule()
                    .fill(Theme.danger)
                    .frame(width: 3, height: 20)
                    .offset(y: -78) // ring radius: (168 - 2 * 6) / 2
                    .rotationEffect(.degrees(Double(threshold) / 100 * 360))
            }
            VStack(spacing: 0) {
                Text("\(percent)%")
                    .font(.system(size: 38, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(armed ? "shuts down at \(threshold)%" : "battery")
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.textMuted)
            }
        }
        .padding(6)
    }
}

struct ProtectionCard: View {
    @EnvironmentObject var guardian: GuardController
    @Binding var page: Page

    var body: some View {
        let (color, title) = protectionSummary(guardian)
        Surface {
            HStack(spacing: 14) {
                StatusDot(color: color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(Theme.font(14, .semibold))
                    Text(detail)
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                actions
            }
            if let error = guardian.lastError {
                Text(error)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.danger)
                    .padding(.top, 10)
            }
        }
    }

    private var detail: String {
        switch guardian.helperStatus {
        case .notInstalled:
            return "Install the helper so Battery Guard can shut your Mac down. macOS asks for your password once."
        case .needsUpdate:
            return "This version of the app has a newer helper. Update it to use the settings below."
        case .stopped:
            return "The helper is installed but switched off, so the Mac will not shut down automatically."
        case .running:
            if !guardian.enabled { return "The helper is running but will not shut the Mac down." }
            if guardian.isSnoozed { return "No automatic shutdown until the snooze ends." }
            return "Your Mac warns you, waits \(graceText(guardian.grace)), \(guardian.closesApps ? "asks your apps to quit, " : "")then shuts down if it is still on battery."
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            switch guardian.helperStatus {
            case .notInstalled:
                Button("Install helper") { guardian.installHelper() }.cdButton(.primary)
            case .needsUpdate:
                Button("Update helper") { guardian.installHelper() }.cdButton(.primary)
            case .stopped:
                Button("Turn on") { guardian.installHelper() }.cdButton(.primary)
            case .running:
                if guardian.isSnoozed {
                    Button("Resume") { guardian.resume() }.cdButton(.primary)
                } else if guardian.enabled {
                    Button("Snooze 1 hour") { guardian.snooze(minutes: 60) }.cdButton()
                    Button("Turn off") { guardian.enabled = false }.cdButton()
                } else {
                    Button("Turn on") { guardian.enabled = true }.cdButton(.primary)
                }
            }
        }
        .disabled(guardian.busy)
        .opacity(guardian.busy ? 0.5 : 1)
    }
}

struct CountdownBanner: View {
    @EnvironmentObject var guardian: GuardController
    let countdown: GuardController.Countdown

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, Int(countdown.deadline.timeIntervalSince(context.date)))
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.danger)
                Text(countdown.phase == .landing
                    ? "Battery at \(countdown.percent)%. Closing apps. Plug in the charger to cancel."
                    : "Battery at \(countdown.percent)%. Shutting down in \(left) s. Plug in the charger to cancel.")
                    .font(Theme.font(13, .medium))
                Spacer()
                Button("Snooze 10 min") { guardian.snooze(minutes: 10) }.cdButton(.danger)
            }
            .padding(12)
            .background(Theme.danger.opacity(0.1))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusMd).stroke(Theme.danger.opacity(0.35), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
        }
    }
}

func graceText(_ seconds: Int) -> String {
    seconds < 60 ? "\(seconds) seconds" : seconds % 60 == 0 ? (seconds == 60 ? "1 minute" : "\(seconds / 60) minutes") : "\(seconds) seconds"
}
