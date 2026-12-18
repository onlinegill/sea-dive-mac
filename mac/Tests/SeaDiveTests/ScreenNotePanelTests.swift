#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import SeaDive

final class ScreenNotePanelTests: XCTestCase {
    @MainActor
    func testClickThroughNoteCanBeReplacedAndClearedOffscreen() async throws {
        _ = NSApplication.shared
        let area = CGRect(x: 0, y: 0, width: 1200, height: 800)
        var windows: [NSPanel] = []
        let note = ScreenNotePanel(area: { area }, present: { windows.append($0) })
        defer { note.hide() }
        for color in DesktopIntent.NoteColor.allCases {
            let previous = windows.last
            try note.show("Meet at the café ☕️", color: color)
            XCTAssertNil(previous?.contentView)
            let panel = try XCTUnwrap(windows.last)
            XCTAssertFalse(panel.isVisible)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertTrue(area.contains(panel.frame))
            let host = try XCTUnwrap(panel.contentView as? NSHostingView<ScreenNoteView>)
            XCTAssertEqual(host.rootView.text, "Meet at the café ☕️")
            XCTAssertEqual(host.rootView.color, color)
        }
        note.hide()
        note.hide()
        XCTAssertNil(windows.last?.contentView)
        XCTAssertThrowsError(try ScreenNotePanel(area: { nil }, present: { _ in XCTFail() }).show("Hello"))
    }

    @MainActor
    func testUnicodeWrapsWithinTheAvailableWidth() async {
        _ = NSApplication.shared
        let short = NSHostingView(rootView: ScreenNoteView(text: "Hi", maxWidth: 360))
        for text in [String(repeating: "🌊", count: 140), String(repeating: "東京へ行こう ", count: 16)] {
            let host = NSHostingView(rootView: ScreenNoteView(text: text, maxWidth: 360))
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(host.window)
            XCTAssertLessThanOrEqual(host.bounds.width, 360)
            XCTAssertGreaterThan(host.bounds.height, short.fittingSize.height)
        }
    }

    @MainActor
    func testPlacementFollowsTheVisibleAreaAndAvoidsBothHUDs() async {
        let area = CGRect(x: -1440, y: 20, width: 1440, height: 850)
        let size = CGSize(width: 420, height: 100)
        let top = ScreenNotePanel.placement(size, in: area, avoiding: [])
        XCTAssertEqual(top.midX, area.midX)
        XCTAssertEqual(top.maxY, area.maxY)
        let controls = [top.offsetBy(dx: 0, dy: -110), top]
        let below = ScreenNotePanel.placement(size, in: area, avoiding: controls)
        XCTAssertTrue(area.contains(below))
        XCTAssertTrue(controls.allSatisfy { !$0.intersects(below) })
        let small = CGRect(x: 0, y: 40, width: 300, height: 80)
        XCTAssertEqual(ScreenNotePanel.placement(size, in: small, avoiding: controls), small)
    }
}
#endif
