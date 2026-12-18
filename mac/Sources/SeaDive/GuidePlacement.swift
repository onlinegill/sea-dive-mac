import Foundation

/// Accessibility rectangles are in global points measured from the upper left
/// of the primary display. AppKit panels use the primary display's lower left.
struct GuidePlacement {
    let panel: CGRect
    let outline: CGRect
    let callout: CGRect

    init?(target: CGRect, screens: [CGRect]) {
        guard let main = screens.first, !target.isEmpty, !target.isInfinite,
              target.origin.x.isFinite, target.origin.y.isFinite,
              target.width.isFinite, target.height.isFinite else { return nil }
        let appKitRect = CGRect(x: target.minX, y: main.maxY - target.maxY,
                                width: target.width, height: target.height)
        let pieces = screens.map { $0.intersection(appKitRect) }.filter { !$0.isEmpty }
        guard let visible = pieces.max(by: { $0.width * $0.height < $1.width * $1.height }),
              let screen = screens.first(where: { $0.contains(visible) }),
              screen.width > 100, screen.height > 100 else { return nil }

        let outlineBox = visible.insetBy(dx: -5, dy: -5)
        let width = min(240, screen.width - 32)
        let left = min(max(visible.midX - width / 2, screen.minX + 16), screen.maxX - width - 16)
        let above = outlineBox.maxY + 13
        let below = outlineBox.minY - 51
        let y = above + 38 <= screen.maxY - 12 ? above : max(below, screen.minY + 12)
        let bubble = CGRect(x: left, y: y, width: width, height: 38)
        let bounds = outlineBox.union(bubble).insetBy(dx: -38, dy: -38)
            .intersection(screen).integral
        panel = bounds
        // Hosting views use a local, top-left origin.
        func local(_ box: CGRect) -> CGRect {
            CGRect(x: box.minX - bounds.minX, y: bounds.maxY - box.maxY,
                   width: box.width, height: box.height)
        }
        outline = local(outlineBox)
        callout = local(bubble)
    }
}
