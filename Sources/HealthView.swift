import AppKit
import Charts
import SwiftUI

struct HealthView: View {
    @EnvironmentObject var battery: BatteryMonitor
    @EnvironmentObject var guardian: GuardController
    @EnvironmentObject var power: PowerMonitor

    var body: some View {
        let passport = BatteryPassport(battery: battery, guardian: guardian, history: power.health)
        PageScroll {
            PageHeader(title: "Battery health", subtitle: "How the battery holds up over months")
            HStack(spacing: 12) {
                StatTile(label: "Capacity", value: passport.capacity, detail: passport.capacityDetail)
                StatTile(label: "Cycle count", value: passport.cycles, detail: passport.cyclesDetail)
                StatTile(label: "Change per year", value: passport.trend, detail: passport.trendDetail)
                StatTile(label: "Deep drains avoided", value: "\(passport.avoided)", detail: "shut down or slept in time")
            }
            Surface(title: "Capacity over time", subtitle: "One reading per day. It moves by a percent or two on its own, so look at the trend.") {
                if power.health.days.count < 2 {
                    Text("The chart starts after two days.").font(Theme.font(13)).foregroundStyle(Theme.textMuted)
                } else {
                    HealthChart(days: power.health.days, line: Theme.accent, text: Theme.textSecondary, grid: Theme.border)
                        .frame(height: 200)
                }
            }
            Surface(title: "Battery report", subtitle: "One page for your records or for a buyer. It has no serial number and no name.") {
                HStack {
                    Text("Based on \(power.health.days.count == 1 ? "1 day" : "\(power.health.days.count) days") of readings")
                        .font(Theme.font(13)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Save as PDF") { save(passport) }.cdButton(.primary)
                }
            }
        }
    }

    private func save(_ passport: BatteryPassport) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Battery report \(Date().formatted(.iso8601.year().month().day())).pdf"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if !passport.writePDF(to: url) { power.message = "Could not save the report." }
    }
}

struct HealthChart: View {
    let days: [HealthDay]
    let line: Color
    let text: Color
    let grid: Color

    var body: some View {
        let values = days.map(\.health)
        let low = ((values.min() ?? 80) - 2).rounded(.down), top = values.max() ?? 100
        let high = top <= 100 ? min(100, (top + 2).rounded(.up)) : (top + 1).rounded(.up)
        Chart(days) { day in
            LineMark(x: .value("Day", day.date), y: .value("Capacity", day.health))
                .foregroundStyle(line)
                .lineStyle(StrokeStyle(lineWidth: 2))
        }
        .chartYScale(domain: low...high)
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine().foregroundStyle(grid)
                AxisValueLabel { if let v = value.as(Double.self) { Text("\(Int(v))%").foregroundStyle(text) } }
            }
        }
        .chartXAxis { AxisMarks { _ in AxisValueLabel().foregroundStyle(text) } }
        .accessibilityLabel("Battery capacity from \(Int(values.first ?? 0)) to \(Int(values.last ?? 0)) percent")
    }
}

/// The numbers on the health page and in the exported report.
@MainActor
struct BatteryPassport {
    let capacity, capacityDetail, cycles, cyclesDetail, trend, trendDetail: String
    let avoided: Int
    let days: [HealthDay]

    init(battery: BatteryMonitor, guardian: GuardController, history: HealthHistory) {
        capacity = battery.healthPercent.map { String(format: "%.1f%%", $0) } ?? "n/a"
        capacityDetail = battery.fullChargeCapacity.flatMap { full in battery.designCapacity.map { "\(full) of \($0) mAh" } } ?? ""
        cycles = battery.cycleCount.map(String.init) ?? "n/a"
        cyclesDetail = battery.designCycleCount.map { "of \($0) rated" } ?? ""
        trend = history.healthPerYear.map { String(format: "%+.1f%%", $0) } ?? "Too early"
        trendDetail = history.healthPerYear == nil ? "needs 60 days" : "from \(history.days.count) days"
        avoided = guardian.drainsAvoided
        days = history.days
    }

    func writePDF(to url: URL) -> Bool {
        let renderer = ImageRenderer(content: PassportPage(passport: self))
        var done = false
        renderer.render { size, draw in
            var box = CGRect(origin: .zero, size: size)
            guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
            pdf.beginPDFPage(nil)
            draw(pdf)
            pdf.endPDFPage()
            pdf.closePDF()
            done = true
        }
        return done
    }

    static var model: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var text = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &text, &size, nil, 0)
        return String(cString: text)
    }
}

/// A4, black on white.
private struct PassportPage: View {
    let passport: BatteryPassport

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Battery report").font(.system(size: 26, weight: .semibold))
                Text("\(BatteryPassport.model), \(Date().formatted(date: .long, time: .omitted))").font(.system(size: 12)).foregroundStyle(Color(hex: 0x555555))
            }
            VStack(spacing: 0) {
                row("Capacity", passport.capacity, passport.capacityDetail)
                row("Cycle count", passport.cycles, passport.cyclesDetail)
                row("Change per year", passport.trend, passport.trendDetail)
                row("Deep drains avoided", "\(passport.avoided)", "automatic shutdowns and sleeps on record")
            }
            if passport.days.count >= 2 {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Capacity over time").font(.system(size: 14, weight: .semibold))
                    HealthChart(days: passport.days, line: Color(hex: 0x2563EB), text: Color(hex: 0x555555), grid: Color(hex: 0xDDDDDD)).frame(height: 220)
                }
            }
            Spacer()
            Text("Read from the battery controller by Battery Guard on this Mac. The report is not signed and can be edited. Check the capacity and cycle count in System Settings before you buy.")
                .font(.system(size: 10)).foregroundStyle(Color(hex: 0x555555)).fixedSize(horizontal: false, vertical: true)
        }
        .padding(48)
        .frame(width: 595, height: 842, alignment: .topLeading)
        .background(.white)
        .foregroundStyle(.black)
        .environment(\.colorScheme, .light)
    }

    private func row(_ label: String, _ value: String, _ detail: String) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(.system(size: 13))
                Spacer()
                Text(detail).font(.system(size: 11)).foregroundStyle(Color(hex: 0x555555))
                Text(value).font(.system(size: 15, weight: .semibold)).monospacedDigit().frame(width: 90, alignment: .trailing)
            }
            .padding(.vertical, 10)
            Rectangle().fill(Color(hex: 0xDDDDDD)).frame(height: 1)
        }
    }
}
