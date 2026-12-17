import AppKit
import Combine
import SwiftUI

// Shows a floating panel over every window and Space while the helper
// counts down to a shutdown.
@MainActor
final class CountdownPanelController {
    private let guardian: GuardController
    private var panel: NSPanel?
    private var subscription: AnyCancellable?

    init(guardian: GuardController) {
        self.guardian = guardian
        subscription = guardian.$countdown
            .removeDuplicates()
            .sink { [weak self] countdown in
                MainActor.assumeIsolated { self?.update(countdown) }
            }
    }

    private func update(_ countdown: GuardController.Countdown?) {
        guard let countdown else {
            panel?.orderOut(nil)
            panel = nil
            return
        }
        if panel == nil {
            NSSound(named: "Sosumi")?.play()
        }
        let view = CountdownView(countdown: countdown).environmentObject(guardian)
        let panel = self.panel ?? makePanel()
        panel.contentView = NSHostingView(rootView: view)
        panel.setContentSize(NSSize(width: 420, height: 196))
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - 210, y: frame.maxY - 196 - 40))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 196),
                            styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        return panel
    }
}

struct CountdownView: View {
    @EnvironmentObject var guardian: GuardController
    let countdown: GuardController.Countdown

    private var landingText: String {
        let open = Landing.apps().compactMap(\.localizedName).sorted()
        if open.isEmpty { return "Your apps are closed. The Mac shuts down now." }
        let names = open.prefix(3).joined(separator: ", ") + (open.count > 3 ? " and \(open.count - 3) more" : "")
        return "Save your work in \(names). " + (guardian.sleepsWhenUnsaved
            ? "If an app stays open, the Mac sleeps instead of shutting down." : "The Mac shuts down when the timer ends.")
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let left = max(0, countdown.deadline.timeIntervalSince(context.date))
            let landing = countdown.phase == .landing
            let total = max(1, Double(landing ? guardian.landingTimeout : guardian.grace))
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "battery.25percent")
                        .font(.system(size: 18))
                        .foregroundStyle(Theme.danger)
                    Text("Battery at \(countdown.percent)%")
                        .font(Theme.font(15, .semibold))
                    Spacer()
                    Text(String(format: "%d:%02d", Int(left) / 60, Int(left) % 60))
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Theme.danger)
                }
                Text(landing ? landingText : left > 0 || !guardian.runsHook
                    ? "Your Mac shuts down when the timer ends. Plug in the charger to cancel, or snooze."
                    : "Running your before-shutdown script. You can still plug in the charger or snooze to cancel.")
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.border)
                        Capsule().fill(Theme.danger)
                            .frame(width: geo.size.width * min(1, left / total))
                    }
                }
                .frame(height: 4)
                HStack(spacing: 8) {
                    Button("Snooze 10 min") { guardian.snooze(minutes: 10) }.cdButton(.danger)
                    Button("Snooze 1 hour") { guardian.snooze(minutes: 60) }.cdButton()
                    Spacer()
                }
            }
            .padding(18)
            .frame(width: 420, height: 196)
            .background(Theme.bgSurface)
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).stroke(Color.white.opacity(0.18), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLg))
            .foregroundStyle(Theme.textPrimary)
            .preferredColorScheme(.dark)
        }
    }
}
