import SwiftUI

enum Theme {
    static let bgApp = Color(hex: 0x0A0A0A)
    static let bgSurface = Color(hex: 0x111111)
    static let bgElevated = Color(hex: 0x191919)
    static let bgHover = Color(hex: 0x1F1F1F)

    static let textPrimary = Color(hex: 0xF5F5F5)
    static let textSecondary = Color(hex: 0x999999)
    static let textMuted = Color(hex: 0x555555)

    static let border = Color(hex: 0x222222)
    static let borderStrong = Color(hex: 0x333333)

    static let accent = Color(hex: 0x3B82F6)
    static let accentHover = Color(hex: 0x2563EB)
    static let success = Color(hex: 0x22C55E)
    static let warning = Color(hex: 0xD4A017)
    static let danger = Color(hex: 0xEF4444)

    static let radiusSm: CGFloat = 4
    static let radiusMd: CGFloat = 8
    static let radiusLg: CGFloat = 12

    static let sidebarWidth: CGFloat = 220

    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    static func mono(_ size: CGFloat) -> Font {
        .system(size: size, design: .monospaced)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

// MARK: - Surfaces

struct Surface<Content: View>: View {
    var title: String?
    var subtitle: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(Theme.font(14, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.bottom, subtitle == nil ? 14 : 4)
            }
            if let subtitle {
                Text(subtitle)
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 16)
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bgSurface)
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusMd).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
    }
}

struct PageHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(Theme.font(20, .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(subtitle)
                .font(Theme.font(13))
                .foregroundStyle(Theme.textMuted)
        }
    }
}

struct Chip: View {
    let text: String
    var color: Color = Theme.textSecondary

    var body: some View {
        Text(text)
            .font(Theme.mono(11))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Theme.bgElevated)
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSm))
    }
}

struct StatusDot: View {
    let color: Color
    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
    }
}

// MARK: - Controls

/// Runs the action when the mouse button goes down, like macOS sidebars and
/// segmented controls. A tap gesture waits for the button to come up.
/// Only for actions that are easy to undo. Stop and Quit stay real buttons.
private struct PressAction: ViewModifier {
    let action: () -> Void
    @GestureState private var pressed = false
    @State private var fired = false

    func body(content: Content) -> some View {
        content
            .gesture(DragGesture(minimumDistance: 0)
                .updating($pressed) { _, state, _ in state = true }
                .onChanged { _ in
                    if !fired { fired = true; action() }
                }
                .onEnded { _ in fired = false })
            // Also covers a press that macOS cancels, which never reaches onEnded.
            .onChange(of: pressed) { _, isDown in if !isDown { fired = false } }
            .accessibilityAction { action() }
    }
}

extension View {
    func onPress(perform action: @escaping () -> Void) -> some View { modifier(PressAction(action: action)) }
}

struct CDToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule().fill(isOn ? Theme.accent : Theme.borderStrong)
            Circle().fill(.white).padding(2)
        }
        .frame(width: 36, height: 20)
        .contentShape(Capsule())
        .onPress { isOn.toggle() }
        .animation(.easeOut(duration: 0.08), value: isOn)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

struct CDSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var tint: Color = Theme.accent

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.border).frame(height: 4)
                Capsule().fill(tint).frame(width: max(0, width * fraction), height: 4)
                Circle()
                    .fill(.white)
                    .frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .offset(x: width * fraction - 7)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let raw = range.lowerBound + (drag.location.x / width) * (range.upperBound - range.lowerBound)
                let stepped = (raw / step).rounded() * step
                let clamped = min(max(stepped, range.lowerBound), range.upperBound)
                if clamped != value { value = clamped }
            })
        }
        .frame(height: 20)
    }
}

struct Segmented<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, String)]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { option in
                let selected = option.0 == selection
                Text(option.1)
                    .font(Theme.font(12, .medium))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(selected ? Theme.bgHover : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSm))
                    .contentShape(Rectangle())
                    .onPress { if selection != option.0 { selection = option.0 } }
            }
        }
        .padding(2)
        .background(Theme.bgElevated)
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusMd - 2).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd - 2))
    }
}

enum CDButtonKind { case primary, secondary, danger }

struct CDButtonStyle: ButtonStyle {
    var kind: CDButtonKind = .secondary

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(13, .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(background(pressed: configuration.isPressed))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusMd).stroke(borderColor, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusMd))
            .contentShape(Rectangle())
    }

    private var foreground: Color {
        switch kind {
        case .primary: .white
        case .secondary: Theme.textPrimary
        case .danger: Theme.danger
        }
    }

    private var borderColor: Color {
        switch kind {
        case .primary: Theme.accent
        case .secondary: Theme.borderStrong
        case .danger: Theme.danger.opacity(0.2)
        }
    }

    private func background(pressed: Bool) -> Color {
        switch kind {
        case .primary: pressed ? Theme.accentHover : Theme.accent
        case .secondary: pressed ? Theme.bgHover : .clear
        case .danger: Theme.danger.opacity(pressed ? 0.14 : 0.08)
        }
    }
}

extension View {
    func cdButton(_ kind: CDButtonKind = .secondary) -> some View {
        buttonStyle(CDButtonStyle(kind: kind))
    }
}
