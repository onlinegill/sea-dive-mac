import AppKit
import ScreenCaptureKit

/// A coordinate highlight has no AX element to monitor. Keep only a 16 × 16
/// sample from the already authorized window for the lifetime of the marker.
/// This filter cannot include the overlay, a different app, or the desktop.
struct VisualMarkerSample {
    private let filter: SCContentFilter
    private let crop: CGRect
    private let pixels: [UInt8]

    static func crop(around center: CGPoint, in bounds: CGRect) -> CGRect? {
        guard !bounds.isEmpty, bounds.contains(center) else { return nil }
        let region = CGRect(x: center.x - 24, y: center.y - 24, width: 48, height: 48)
        return region.intersection(bounds).offsetBy(dx: -bounds.minX, dy: -bounds.minY)
    }

    static func prepare(vision: WindowVision, map: ControlMap, center: CGPoint) async -> Self? {
        guard let crop = crop(around: center, in: vision.bounds), vision.matches(map),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              !Task.isCancelled else { return nil }
        guard let item = content.windows.first(where: {
            $0.windowID == vision.windowID && $0.owningApplication?.processID == vision.pid &&
            $0.isOnScreen && $0.windowLayer == 0 && $0.frame == vision.bounds
        }), vision.matches(map) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: item)
        guard let pixels = await capture(filter: filter, crop: crop), vision.matches(map) else { return nil }
        return Self(filter: filter, crop: crop, pixels: pixels)
    }

    func unchanged() async -> Bool {
        guard let current = await Self.capture(filter: filter, crop: crop) else { return false }
        return Self.matches(pixels, current)
    }

    static func matches(_ original: [UInt8], _ current: [UInt8]) -> Bool {
        guard original.count == 16 * 16 * 4, current.count == original.count else { return false }
        var changed = 0
        for index in stride(from: 0, to: original.count, by: 4) {
            // Ignore minor color conversions and isolated blinking pixels.
            if (index..<(index + 3)).contains(where: { abs(Int(original[$0]) - Int(current[$0])) > 20 }) {
                changed += 1
                if changed >= 6 { return false }
            }
        }
        return true
    }

    private static func capture(filter: SCContentFilter, crop: CGRect) async -> [UInt8]? {
        guard !Task.isCancelled else { return nil }
        let config = SCStreamConfiguration()
        config.sourceRect = crop
        config.width = 16
        config.height = 16
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              !Task.isCancelled,
              let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        return Array(UnsafeBufferPointer(start: pixels.assumingMemoryBound(to: UInt8.self), count: 16 * 16 * 4))
    }
}
