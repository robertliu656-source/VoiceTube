import Cocoa

let iconsetPath = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

let sizes: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for item in sizes {
    let s = CGFloat(item.px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: item.px,
        pixelsHigh: item.px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(x: 0, y: 0, width: s, height: s)
    let inset = s * 0.08
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let radius = bgRect.width * 0.22
    let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.16, green: 0.36, blue: 0.85, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.09, green: 0.19, blue: 0.52, alpha: 1.0)
    )!
    gradient.draw(in: bgPath, angle: -60)

    // Draw clean white soundwave bars
    NSColor.white.setFill()
    let barHeights: [CGFloat] = [0.22, 0.44, 0.62, 0.40, 0.24]
    let barWidth = bgRect.width * 0.085
    let gap = bgRect.width * 0.065
    let totalW = CGFloat(barHeights.count) * barWidth + CGFloat(barHeights.count - 1) * gap
    let startX = bgRect.midX - totalW / 2.0

    for (i, hRatio) in barHeights.enumerated() {
        let bh = bgRect.height * hRatio
        let bx = startX + CGFloat(i) * (barWidth + gap)
        let by = bgRect.midY - bh / 2.0
        let barRect = NSRect(x: bx, y: by, width: barWidth, height: bh)
        let barPath = NSBezierPath(roundedRect: barRect, xRadius: barWidth / 2.0, yRadius: barWidth / 2.0)
        barPath.fill()
    }

    NSGraphicsContext.restoreGraphicsState()

    let data = rep.representation(using: .png, properties: [:])!
    let outURL = URL(fileURLWithPath: iconsetPath).appendingPathComponent(item.name)
    try data.write(to: outURL)
}
