import AppKit
import WebKit

/// A fresh, anonymous WebKit page. Never reads the user's browser, tabs or screen.
@MainActor
enum GitHubSnapshot {
    static func render() async throws -> Data {
        try await capture(fixture: nil, mark: true).png
    }

    /// The model receives clean pixels from the full viewport or a fixed strip across the top.
    static func measure(headerOnly: Bool = false) async throws -> LogoSample {
        try await capture(fixture: nil, mark: false, headerOnly: headerOnly)
    }

    #if DEBUG
    static func renderFixture(_ html: String) async throws -> Data {
        try await capture(fixture: html, mark: true).png
    }

    static func measureForTest(width: Int, height: Int, fixture: String? = nil,
                               headerOnly: Bool = false) async throws -> LogoSample {
        try await capture(fixture: fixture, mark: false, headerOnly: headerOnly,
                          size: CGSize(width: width, height: height))
    }
    #endif

    private static func capture(fixture: String?, mark: Bool, headerOnly: Bool = false,
                                size: CGSize = CGSize(width: 1440, height: 930)) async throws -> LogoSample {
        try Task.checkCancellation()
        let start = ProcessInfo.processInfo.systemUptime
        let home = URL(string: "https://github.com/")!
        let viewport = NSRect(origin: .zero, size: size)
        // Keep the full WebKit layout. Choose the screenshot region before reading any DOM coordinates.
        var region = viewport
        if headerOnly { region.size.height = min(200, viewport.height) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.inactiveSchedulingPolicy = .none
        let page = WKWebView(frame: viewport, configuration: config)
        // Keep a real backing view for native layout without showing a second browser.
        let window = NSWindow(contentRect: viewport, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        defer {
            page.stopLoading()
            window.contentView = nil
            window.close()
        }

        if let fixture {
            page.loadHTMLString(fixture, baseURL: home)
        } else {
            page.load(URLRequest(url: home, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 22))
        }
        let deadline = ContinuousClock.now + .seconds(fixture == nil ? 24 : 3)
        var lastLayout: [Double]?
        var stableSince = ContinuousClock.now
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(150))
            if fixture == nil, page.url != home {
                if page.isLoading || page.url == nil { continue }
                throw CommandProblem("The public GitHub homepage did not load. No screenshot saved.")
            }
            // Wait for header geometry and fonts independently of the logo query.
            guard let layout = await values(readiness, on: page), layout.count == 3 else {
                lastLayout = nil
                continue
            }
            if lastLayout != layout {
                lastLayout = layout
                stableSince = .now
                continue
            }
            guard ContinuousClock.now - stableSince >= .milliseconds(fixture == nil ? 900 : 150) else { continue }

            // Time a single lookup, including the WebKit bridge. Exclude loading, PNG export and verification.
            let before = ProcessInfo.processInfo.systemUptime
            guard let box = await values(locate, on: page), box.count == 4 else { continue }
            let lookupMS = (ProcessInfo.processInfo.systemUptime - before) * 1000
            let rect = CGRect(x: box[0], y: box[1], width: box[2], height: box[3])
            guard viewport.contains(rect) else { continue }
            let shot = WKSnapshotConfiguration()
            if headerOnly {
                guard region.contains(rect) else {
                    throw CommandProblem("The logo extends outside the header. Try the full viewport.")
                }
                shot.rect = region
            } else if mark {
                // A background view may pause the introduction. Crop the annotated output to the navigation.
                if layout[2] == 0 {
                    let bottom = max(CGFloat(layout[1]), rect.maxY + 19)
                    guard bottom > 0, bottom < 240 else { continue }
                    shot.rect = CGRect(x: 0, y: 0, width: size.width, height: ceil(bottom))
                }
                _ = try await page.evaluateJavaScript(annotate(rect), in: nil, contentWorld: .defaultClient)
                try await Task.sleep(for: .milliseconds(150))
            }
            let image = try await page.takeSnapshot(configuration: shot)
            try Task.checkCancellation()
            guard fixture != nil || page.url == home else {
                throw CommandProblem("GitHub changed pages during capture. No screenshot saved.")
            }
            // Do not score a moving target or a page whose login state changed during capture.
            guard await values(locate, on: page) == box,
                  let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                  bitmap.pixelsWide >= Int(size.width), bitmap.pixelsHigh > 0 else {
                lastLayout = nil
                continue
            }
            let scale = CGFloat(bitmap.pixelsWide) / size.width
            let target = rect.applying(CGAffineTransform(scaleX: scale, y: scale))
            let pixels = CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
            guard pixels.contains(target),
                  mark ? visibleRing(bitmap, around: rect, scale: scale)
                       : (abs(pixels.height - region.height * scale) <= 1 && visibleMark(bitmap, in: target)),
                  let png = bitmap.representation(using: .png, properties: [:]) else {
                lastLayout = nil
                continue
            }
            try Task.checkCancellation()
            let elapsedMS = (ProcessInfo.processInfo.systemUptime - start) * 1000
            return LogoSample(png: png, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                              target: target, lookupMS: lookupMS, preparationMS: elapsedMS - lookupMS)
        }
        throw CommandProblem("Couldn’t verify the logo on the signed-out GitHub homepage. No screenshot saved.")
    }

    // Use WebKit's isolated JS world so page code cannot replace the lookup.
    private static func values(_ script: String, on page: WKWebView) async -> [Double]? {
        let value = try? await page.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
        return value as? [Double]
    }

    private static let readiness = #"""
    (() => {
        if (document.readyState === 'loading' || !document.body?.classList.contains('logged-out')) return [];
        const nav = document.querySelector('header')?.getBoundingClientRect();
        if (!nav?.height || document.fonts.status !== 'loaded') return [];
        const title = document.querySelector('main h1');
        let painted = Boolean(title?.getBoundingClientRect().height);
        for (let layer = title; layer; layer = layer.parentElement) {
            const css = getComputedStyle(layer);
            if (css.visibility !== 'visible' || Number(css.opacity) < .95) painted = false;
        }
        return [nav.width,nav.bottom,painted ? 1 : 0];
    })()
    """#

    private static let locate = #"""
    (() => {
        if (!document.body?.classList.contains('logged-out')) return [];
        const icons = document.querySelectorAll(
          'header a[href="/"] svg.octicon-mark-github, a[aria-label="Homepage"] svg.octicon-mark-github'
        );
        const boxes = Array.from(icons).filter(icon => {
            const r = icon.getBoundingClientRect();
            return r.width >= 20 && r.width <= 64 && r.height >= 20 && r.height <= 64 &&
                r.top >= 10 && r.top < 160 && r.left >= 10 && r.right < innerWidth - 10 &&
                icon.closest('a').contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2));
        });
        if (boxes.length !== 1) return [];
        const r = boxes[0].getBoundingClientRect();
        return [r.x,r.y,r.width,r.height];
    })()
    """#

    private static func annotate(_ rect: CGRect) -> String {
        let radius = ceil(max(rect.width, rect.height) / 2) + 9
        return """
        (() => {
            const x = \(rect.midX), y = \(rect.midY), radius = \(radius);
            let ring = document.getElementById('sea-dive-logo-ring');
            if (!ring) {
                ring = document.createElement('div');
                ring.id = 'sea-dive-logo-ring';
                ring.setAttribute('aria-hidden','true');
                document.documentElement.appendChild(ring);
            }
            Object.assign(ring.style, {
                position:'fixed', pointerEvents:'none', zIndex:'2147483647', boxSizing:'border-box',
                left:(x-radius)+'px', top:(y-radius)+'px', width:(radius*2)+'px', height:(radius*2)+'px',
                border:'3px solid #64ffca', borderRadius:'50%',
                boxShadow:'0 0 0 1px #032d28aa, 0 0 7px #3affb8cf, 0 0 18px #3affb87a, inset 0 0 7px #3affb85c'
            });
            return true;
        })()
        """
    }

    // A successful snapshot callback can still return an unpainted web view.
    private static func visibleMark(_ bitmap: NSBitmapImageRep, in target: CGRect) -> Bool {
        var low: CGFloat = 1, high: CGFloat = 0
        for row in 0..<8 {
            for col in 0..<8 {
                let x = Int(target.minX + (CGFloat(col) + 0.5) * target.width / 8)
                let y = Int(target.minY + (CGFloat(row) + 0.5) * target.height / 8)
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                low = min(low, color.greenComponent)
                high = max(high, color.greenComponent)
            }
        }
        return high - low > 0.25
    }

    private static func visibleRing(_ bitmap: NSBitmapImageRep, around rect: CGRect, scale: CGFloat) -> Bool {
        let radius = ceil(max(rect.width, rect.height) / 2) + 7.5
        let hits = (0..<16).filter { i in
            let angle = CGFloat(i) * .pi / 8
            let col = Int((rect.midX + radius * cos(angle)) * scale)
            let row = Int((rect.midY + radius * sin(angle)) * scale)
            guard (0..<bitmap.pixelsWide).contains(col), (0..<bitmap.pixelsHigh).contains(row),
                  let color = bitmap.colorAt(x: col, y: row)?.usingColorSpace(.sRGB) else { return false }
            return color.greenComponent > 0.8 && color.redComponent < 0.6 && color.blueComponent > 0.6
        }
        return hits.count >= 12
    }
}
