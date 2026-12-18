#if os(macOS)
import AppKit

/// The same imaginary lake for every preview, independent of the user's desktop.
@MainActor
enum WallpaperFixture {
    static func image() -> NSImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let canvas = CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8,
                               bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.translateBy(x: 0, y: 900)
        canvas.scaleBy(x: 1, y: -1)
        let horizon: CGFloat = 580
        var seed: UInt32 = 12345
        func random() -> CGFloat {
            seed = seed &* 1664525 &+ 1013904223
            return CGFloat(seed) / CGFloat(UInt32.max)
        }
        func ink(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
            let values = [16, 8, 0].map { CGFloat((rgb >> $0) & 255) / 255 }
            return CGColor(colorSpace: space, components: values + [alpha])!
        }
        func glow(_ color: Int, _ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
            let center = CGPoint(x: x, y: y)
            let stops = [ink(color, 0.85), ink(color, 0)] as CFArray
            let light = CGGradient(colorsSpace: space, colors: stops, locations: nil)!
            canvas.drawRadialGradient(light, startCenter: center, startRadius: 0,
                                      endCenter: center, endRadius: radius, options: [])
        }
        func ridge(_ color: Int, _ heights: [CGFloat]) {
            canvas.beginPath()
            canvas.move(to: CGPoint(x: 0, y: horizon))
            for x in stride(from: CGFloat(0), through: 1600, by: 2) {
                let t = x / 1600 * CGFloat(heights.count - 1)
                let i = min(Int(t), heights.count - 2)
                let y = heights[i] + (heights[i + 1] - heights[i]) * (t - CGFloat(i))
                let texture = 6 * sin(x / 21) + 3 * sin(x / 8) + 2 * sin(x / 3)
                canvas.addLine(to: CGPoint(x: x, y: min(horizon, y + texture + random() * 4)))
            }
            canvas.addLine(to: CGPoint(x: 1600, y: horizon))
            canvas.setFillColor(ink(color))
            canvas.fillPath()
        }
        let sky = [ink(0x080e26), ink(0x243259), ink(0x307384), ink(0x9afce2)] as CFArray
        let gradient = CGGradient(colorsSpace: space, colors: sky, locations: nil)!
        canvas.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: horizon), options: [])
        glow(0x8964b0, 190, 460, 620)
        glow(0x98ffe2, 1020, 540, 435)
        for _ in 0..<340 {
            let x = random() * 1600, y = random() * 360, size = random() * 2 + 0.8
            canvas.setFillColor(ink(0xe3faff, random() * 0.65))
            canvas.fillEllipse(in: CGRect(x: x, y: y, width: size, height: size))
        }
        glow(0xc3fff4, 1020, 318, 100)
        canvas.setFillColor(ink(0xe2fff8))
        canvas.fillEllipse(in: CGRect(x: 996, y: 294, width: 48, height: 48))
        ridge(0x457588, [328, 260, 374, 300, 427, 366, 445, 458, 518, 452, 392, 448, 330, 390])
        ridge(0x254765, [345, 427, 372, 486, 435, 517, 558, 625, 547, 474, 418, 365, 278])
        ridge(0x101d36, [288, 365, 496, 468, 533, 567, 645, 598, 549, 516, 448, 380])

        // Mirror the painted sky and shoreline, then soften the lake with a translucent wash.
        let landscape = canvas.makeImage()!
        let water = CGRect(x: 0, y: horizon, width: 1600, height: 900 - horizon)
        canvas.clip(to: water)
        canvas.draw(landscape, in: CGRect(x: 0, y: 2 * horizon - 900, width: 1600, height: 900))
        canvas.setFillColor(ink(0x071e34, 0.50))
        canvas.fill(water)
        for _ in 0..<530 {
            let x = random() * 1600, y = horizon + random() * (900 - horizon)
            canvas.setFillColor(ink(0xa4fff4, random() * (abs(x - 1020) < 42 ? 0.42 : 0.10)))
            canvas.fill(CGRect(x: x, y: y, width: 5 + random() * 52, height: random() + 0.65))
        }
        return NSImage(cgImage: canvas.makeImage()!, size: NSSize(width: 1600, height: 900))
    }
}
#endif
