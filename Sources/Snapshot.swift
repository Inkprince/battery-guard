import AppKit
import SwiftUI

// `BatteryGuard --snapshot <dir>` writes a PNG of every page and exits.
// Used to check the layout without opening the window.
@MainActor
enum Snapshot {
    static func render(battery: BatteryMonitor, guardian: GuardController, updater: Updater, to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let resources = ResourceMonitor.sample(battery: battery)
        for page in Page.allCases {
            let view = RootView(page: page)
                .environmentObject(battery)
                .environmentObject(guardian)
                .environmentObject(resources)
                .environmentObject(updater)
                .environment(\.snapshotMode, true)
                .frame(width: 900, height: page == .settings || page == .resources ? 1240 : 760)
            write(view, to: "\(dir)/\(page.rawValue).png")
        }
        let menu = MenuBarPanel().environmentObject(battery).environmentObject(guardian).environmentObject(resources).environmentObject(updater)
        write(menu, to: "\(dir)/menubar.png")
        let sample = GuardController.Countdown(deadline: Date().addingTimeInterval(42), percent: 20)
        write(CountdownView(countdown: sample).environmentObject(guardian), to: "\(dir)/countdown.png")
    }

    private static func write<V: View>(_ view: V, to path: String) {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark))
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }
}
