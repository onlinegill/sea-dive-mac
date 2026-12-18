import AppKit
import ScreenCaptureKit

/// Resolve only the focused AX window. ScreenCaptureKit and Accessibility use
/// different titles for the same browser window, and windows can be stacked at
/// exactly the same location. No title or WindowServer metadata leaves this Mac.
struct WindowCandidate {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
    let title: String?
    let layer: Int

    func near(_ other: CGRect) -> Bool {
        !frame.isEmpty && abs(frame.minX - other.minX) <= 1 && abs(frame.maxX - other.maxX) <= 1 &&
            abs(frame.minY - other.minY) <= 1 && abs(frame.maxY - other.maxY) <= 1
    }

    static func match(_ candidates: [Self], pid: pid_t, frame: CGRect, title: String?,
                      appName: String, frontID: CGWindowID?) -> Self? {
        guard !frame.isEmpty, !frame.isInfinite else { return nil }
        let nearby = candidates.filter { $0.pid == pid && $0.layer == 0 && $0.near(frame) }
        guard !nearby.isEmpty else { return nil }
        let focused = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let titled = nearby.filter { candidate in
            guard let name = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, !focused.isEmpty else { return false }
            if name == focused { return true }
            // Accept an application/profile suffix only at a title boundary.
            // A short prefix such as "Report" mustn't match "Report 2025".
            let long = name.count > focused.count ? name : focused
            let short = name.count > focused.count ? focused : name
            guard !appName.isEmpty, long.hasPrefix(short) else { return false }
            let suffix = long.dropFirst(short.count)
            return [" - ", " — ", " – ", " | "].contains(where: { suffix.hasPrefix($0) }) &&
                suffix.localizedCaseInsensitiveContains(appName)
        }
        if nearby.count == 1 {
            let only = nearby[0]
            // Preserve compatibility with apps that have no window title.
            guard only.frame == frame || titled.count == 1 else { return nil }
            return only
        }
        // The foreground order must agree with the focused title, including
        // when several windows have the same title. Never rely on SC list order.
        if let frontID { return titled.first { $0.id == frontID } }
        return titled.count == 1 ? titled[0] : nil
    }
}

/// A grant lasts only for this task, process and window. Never crop the desktop
/// preview, which could include unrelated windows above the intended one.
struct WindowVision {
    let pid: pid_t
    let window: AXUIElement
    let windowID: CGWindowID
    let bounds: CGRect
    private let accessibilityFrame: CGRect

    private static func selected(_ map: ControlMap, window: AXUIElement, frame: CGRect) async throws -> SCWindow? {
        let items = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true).windows
            .filter { $0.owningApplication?.processID == map.pid && $0.windowLayer == 0 && $0.isOnScreen }
        try Task.checkCancellation()
        let candidates = items.map { WindowCandidate(id: $0.windowID, pid: map.pid, frame: $0.frame,
                                                     title: $0.title, layer: $0.windowLayer) }
        let title = DesktopAccessibility.read(window, kAXTitleAttribute) as? String
        var frontID: CGWindowID?
        let ids = Set(candidates.filter { $0.near(frame) }.map(\.id))
        if ids.count > 1 {
            let ordered = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]]
            frontID = ordered?.lazy.compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
                .first(where: { ids.contains($0) })
        }
        guard let candidate = WindowCandidate.match(candidates, pid: map.pid, frame: frame, title: title,
                                                    appName: map.name, frontID: frontID) else { return nil }
        return items.first { $0.windowID == candidate.id }
    }

    static func resolve(_ map: ControlMap) async throws -> Self {
        guard map.dialog == nil, let window = map.window, let bounds = DesktopAccessibility.bounds(window),
              !bounds.isEmpty, !map.hasProtectedFields else {
            throw CommandProblem("A visible, unprotected window and Screen Recording access are required.")
        }
        for delay in [0, 150, 350] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            do {
                if let item = try await selected(map, window: window, frame: bounds) {
                    let grant = Self(pid: map.pid, window: window, windowID: item.windowID, bounds: item.frame,
                                     accessibilityFrame: bounds)
                    if grant.matches(map) { return grant }
                }
            } catch {
                if DisplayCapture.isPermissionError(error) || !CGPreflightScreenCaptureAccess() {
                    throw CommandProblem(DisplayCapture.permissionGuidance)
                }
                throw error
            }
        }
        throw CommandProblem("I couldn’t tell which \(map.name) window to capture. Bring the one you want to the front and say “try now”.")
    }

    func matches(_ map: ControlMap) -> Bool {
        guard map.pid == pid, map.dialog == nil, !map.hasProtectedFields, let current = map.window,
              CFEqual(current, window), DesktopAccessibility.bounds(current) == accessibilityFrame,
              let focused = try? DesktopAccessibility.focusedWindow(AXUIElementCreateApplication(pid)) else { return false }
        return CFEqual(focused, current)
    }

    func snapshot(_ map: ControlMap) async throws -> Data {
        guard matches(map), let item = try await Self.selected(map, window: window, frame: accessibilityFrame),
              item.windowID == windowID, item.frame == bounds, matches(map) else {
            throw CommandProblem("Window changed. Snapshot cancelled.", safeToReplan: true)
        }
        let config = SCStreamConfiguration()
        let scale = min(1, 1440 / max(bounds.width, bounds.height))
        config.width = max(1, Int(bounds.width * scale))
        config.height = max(1, Int(bounds.height * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let filter = SCContentFilter(desktopIndependentWindow: item)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        guard matches(map), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              png.count < 8_000_000 else { throw CommandProblem("Couldn’t verify the window snapshot.") }
        return png
    }

    /// Re-check the exact region the user reviewed before a coordinate click.
    /// Only the small local sample is compared. No second image is uploaded.
    static func region(in data: Data, at point: CGPoint) -> [UInt8]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rect = CGRect(x: bounds.width * point.x - 24, y: bounds.height * point.y - 24,
                          width: 48, height: 48).integral.intersection(bounds)
        guard let patch = image.cropping(to: rect),
              let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = ctx.data else { return nil }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        return Array(UnsafeBufferPointer(start: pixels.assumingMemoryBound(to: UInt8.self), count: 1024))
    }

    func marker(_ step: MacStep) throws -> CGRect {
        guard let point = step.normalizedPoint else { throw CommandProblem("Invalid point.") }
        let x = bounds.minX + point.x * bounds.width
        let y = bounds.minY + point.y * bounds.height
        return CGRect(x: x - 10, y: y - 10, width: 20, height: 20)
    }
}
