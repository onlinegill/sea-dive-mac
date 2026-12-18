#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import SeaDive

final class KeyboardTests: XCTestCase {
    @MainActor
    func testHUDTypeActionRequestsOneCommandWithoutStopping() async {
        _ = NSApplication.shared
        let session = LiveSession()
        var typeRequests = 0
        var stops = 0
        session.onType = { typeRequests += 1 }
        session.onStop = { stops += 1 }
        let hud = OverlayView(session: session) { _ in XCTFail("Type resized the HUD") }
        let host = NSHostingController(rootView: hud)
        let size = host.sizeThatFits(in: NSSize(width: 500, height: OverlayView.expandedHeight))
        XCTAssertTrue(size.width.isFinite && size.width > 0)
        XCTAssertTrue(size.height.isFinite && size.height > 0)
        XCTAssertNil(host.view.window)
        XCTAssertEqual(typeRequests, 0)

        // Exercise the button's action directly without posting a system input event.
        host.rootView.requestTyping()
        XCTAssertEqual(typeRequests, 1)
        XCTAssertEqual(stops, 0)
        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(session.observing)
        XCTAssertNil(session.frames.image)
    }
}
#endif
