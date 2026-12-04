// Draws the 1024px app icon: a battery on a dark tile,
// with a red mark at the shutdown level. Usage: swift make-icon.swift out.png
import AppKit

let size: CGFloat = 1024
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

// Background tile (macOS icon grid: 824px tile centred in 1024).
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.45))
ctx.addPath(tilePath); ctx.setFillColor(rgb(0x111111)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(tilePath); ctx.clip()
let gradient = CGGradient(colorsSpace: nil, colors: [rgb(0x1A1A1A), rgb(0x0A0A0A)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
ctx.restoreGState()
ctx.addPath(CGPath(roundedRect: tile.insetBy(dx: 2, dy: 2), cornerWidth: 183, cornerHeight: 183, transform: nil))
ctx.setStrokeColor(rgb(0xFFFFFF, 0.14)); ctx.setLineWidth(4); ctx.strokePath()

// Battery body and cap.
let body = CGRect(x: 232, y: 362, width: 500, height: 300)
ctx.addPath(CGPath(roundedRect: body, cornerWidth: 64, cornerHeight: 64, transform: nil))
ctx.setStrokeColor(rgb(0xF5F5F5)); ctx.setLineWidth(30); ctx.strokePath()
ctx.addPath(CGPath(roundedRect: CGRect(x: 752, y: 450, width: 42, height: 124), cornerWidth: 18, cornerHeight: 18, transform: nil))
ctx.setFillColor(rgb(0xF5F5F5)); ctx.fillPath()

// Charge level in accent blue with a soft glow.
let inner = body.insetBy(dx: 40, dy: 40)
let fill = CGRect(x: inner.minX, y: inner.minY, width: inner.width * 0.62, height: inner.height)
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 40, color: rgb(0x3B82F6, 0.7))
ctx.addPath(CGPath(roundedRect: fill, cornerWidth: 26, cornerHeight: 26, transform: nil))
ctx.setFillColor(rgb(0x3B82F6)); ctx.fillPath()
ctx.restoreGState()

// Shutdown level marker at 20%.
let markerX = inner.minX + inner.width * 0.2
ctx.addPath(CGPath(roundedRect: CGRect(x: markerX - 9, y: body.minY - 46, width: 18, height: body.height + 92),
                   cornerWidth: 9, cornerHeight: 9, transform: nil))
ctx.setFillColor(rgb(0xEF4444)); ctx.fillPath()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
