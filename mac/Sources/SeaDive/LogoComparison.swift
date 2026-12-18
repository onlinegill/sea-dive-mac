import Foundation

/// Coordinates are in pixels in the clean top-left-origin PNG, including Retina scaling.
struct LogoSample: Sendable {
    let png: Data
    let width: Int
    let height: Int
    let target: CGRect
    let lookupMS: Double
    let preparationMS: Double

    func compare(normalized: CGPoint, model: String, requestMS: Double) throws -> LogoComparison {
        guard width > 0, height > 0, !target.isEmpty,
              CGRect(x: 0, y: 0, width: width, height: height).contains(target),
              (0...1).contains(normalized.x), (0...1).contains(normalized.y) else {
            throw ObservationError("Couldn’t compare logo locations in this image.")
        }
        let point = CGPoint(x: normalized.x * CGFloat(width), y: normalized.y * CGFloat(height))
        return LogoComparison(sample: self, point: point, model: model, requestMS: requestMS)
    }
}

struct LogoComparison: Sendable {
    let sample: LogoSample
    let point: CGPoint
    let model: String
    let requestMS: Double
    var hit: Bool { sample.target.contains(point) }
    var errorPixels: CGFloat {
        hypot(point.x - sample.target.midX, point.y - sample.target.midY)
    }

    // Score pointing separately from a strict hit. Measure to the nearest edge
    // or corner so diagonal misses get the same tolerance as horizontal ones.
    var distanceOutsidePixels: CGFloat {
        let box = sample.target
        let dx = max(box.minX - point.x, point.x - box.maxX, 0)
        let dy = max(box.minY - point.y, point.y - box.maxY, 0)
        return hypot(dx, dy)
    }
    var cueMarginPixels: CGFloat { min(sample.target.width, sample.target.height) / 4 }
    var usefulCue: Bool {
        // Permit round-off when multiplying a normalized coordinate by image size.
        let precision = CGFloat(max(sample.width, sample.height)).ulp
        return distanceOutsidePixels <= cueMarginPixels + precision
    }
}
