import AppKit

/// Small copies of app icons in plain sRGB. The originals can be high dynamic
/// range, which makes the snapshot renderer dim the rest of the page, and they
/// are slow to load. The sampler prepares them before a page needs them.
enum AppIcons {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: NSImage] = [:]

    static func icon(for path: String) -> NSImage {
        prepare(path)
        return lock.withLock { cache[path] } ?? NSWorkspace.shared.icon(forFile: path)
    }

    static func prepare(_ path: String) {
        if lock.withLock({ cache[path] != nil }) { return }
        let pixels = 36
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSWorkspace.shared.icon(forFile: path).draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return }
        let icon = NSImage(cgImage: image, size: NSSize(width: pixels / 2, height: pixels / 2))
        lock.withLock { cache[path] = icon }
    }
}
