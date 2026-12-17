import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case dashboard, power, health, resources, settings, activity, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: "Dashboard"
        case .power: "Power"
        case .health: "Battery health"
        case .resources: "Resources"
        case .settings: "Settings"
        case .activity: "Activity"
        case .about: "How it works"
        }
    }

    var icon: String {
        switch self {
        case .dashboard: "gauge.medium"
        case .power: "bolt"
        case .health: "heart.text.square"
        case .resources: "memorychip"
        case .settings: "slider.horizontal.3"
        case .activity: "clock.arrow.circlepath"
        case .about: "questionmark.circle"
        }
    }
}

/// Snapshot mode renders pages without scroll views so ImageRenderer can draw them.
struct SnapshotModeKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var snapshotMode: Bool {
        get { self[SnapshotModeKey.self] }
        set { self[SnapshotModeKey.self] = newValue }
    }
}

struct RootView: View {
    @EnvironmentObject var battery: BatteryMonitor
    @EnvironmentObject var guardian: GuardController
    @State var page: Page = .dashboard

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(page: $page)
            ZStack {
                Theme.bgApp
                switch page {
                case .dashboard: DashboardView(page: $page)
                case .power: PowerView()
                case .health: HealthView()
                case .resources: ResourcesView()
                case .settings: SettingsView()
                case .activity: ActivityView()
                case .about: AboutView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.bgApp)
        .foregroundStyle(Theme.textPrimary)
        .preferredColorScheme(.dark)
        .ignoresSafeArea(.all, edges: .top)
        .frame(minWidth: 760, minHeight: 540)
    }
}

struct Sidebar: View {
    @EnvironmentObject var battery: BatteryMonitor
    @EnvironmentObject var guardian: GuardController
    @EnvironmentObject var updater: Updater
    @Binding var page: Page

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "bolt.shield.fill")
                    .foregroundStyle(Theme.accent)
                Text("Battery Guard")
                    .font(Theme.font(13, .semibold))
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 12)

            ForEach(Page.allCases) { item in
                NavItem(page: item, active: item == page) { page = item }
            }
            .padding(.horizontal, 8)

            Spacer()

            if updater.readyVersion != nil {
                Button {
                    updater.restartNow()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("Restart to update")
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                }
                .cdButton(.primary)
                .help(updater.summary)
                .padding(.horizontal, 8)
            }

            ProtectionPill()
                .padding(.horizontal, 8)
            Button {
                NSApp.terminate(nil)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "power")
                    Text("Quit app")
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
            .cdButton(.danger)
            .help("The helper keeps protecting your Mac after you quit.")
            .padding(.horizontal, 8)

            Text("App \(updater.currentVersion), helper \(guardian.installedVersion.map { "v\($0)" } ?? "not installed")")
                .font(Theme.font(11))
                .foregroundStyle(Theme.textMuted)
                .padding(.horizontal, 16)
                .padding(.top, 4)
        }
        .padding(.top, 30)
        .padding(.bottom, 16)
        .frame(width: Theme.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(Theme.bgSurface)
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.border).frame(width: 1) }
    }
}

struct NavItem: View {
    let page: Page
    let active: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: page.icon)
                .font(.system(size: 14))
                .frame(width: 20)
            Text(page.title)
                .font(Theme.font(13, .medium))
            Spacer()
        }
        .foregroundStyle(active || hovering ? Theme.textPrimary : Theme.textSecondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(active ? Theme.bgElevated : hovering ? Theme.bgHover : .clear)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onPress(perform: action)
    }
}

struct ProtectionPill: View {
    @EnvironmentObject var guardian: GuardController

    var body: some View {
        let (color, text) = protectionSummary(guardian)
        HStack(spacing: 8) {
            StatusDot(color: color)
            Text(text)
                .font(Theme.font(12, .medium))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bgElevated)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
    }
}

@MainActor
func protectionSummary(_ g: GuardController) -> (Color, String) {
    switch g.helperStatus {
    case .notInstalled: return (Theme.warning, "Helper not installed")
    case .needsUpdate: return (Theme.warning, "Helper needs update")
    case .stopped: return (Theme.textMuted, "Helper stopped")
    case .running:
        if !g.enabled { return (Theme.textMuted, "Protection off") }
        if g.isSnoozed, let until = g.snoozeUntil {
            return (Theme.warning, "Snoozed until \(until.formatted(date: .omitted, time: .shortened))")
        }
        return (Theme.success, "Protection on at \(g.threshold)%")
    }
}

/// Wraps a page in a scroll view, except in snapshot mode.
struct PageScroll<Content: View>: View {
    @Environment(\.snapshotMode) var snapshotMode
    @ViewBuilder var content: Content

    var body: some View {
        let inner = VStack(alignment: .leading, spacing: 16) { content }
            .padding(24)
            .padding(.top, 14)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        if snapshotMode {
            inner.frame(maxHeight: .infinity, alignment: .top)
        } else {
            ScrollView { inner }.scrollIndicators(.automatic)
        }
    }
}
