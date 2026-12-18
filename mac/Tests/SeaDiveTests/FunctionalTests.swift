#if os(macOS) && DEBUG
import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import SeaDive

/// Real AppKit controls in an invisible window. The adapter stands in for cross-process
/// Accessibility. No global input, running apps or privacy prompts are involved.
@MainActor
private final class TestDesktop: NSObject {
    let window: NSWindow
    let button = NSButton(title: "Count up", target: nil, action: nil)
    let notes = NSTextField(frame: NSRect(x: 50, y: 45, width: 220, height: 24))
    var beforeRecheck: (() -> Void)?
    var lookups = 0
    var count = 0
    var submissions = 0
    var focusRestored = false
    var highlights: [(CGRect, String)] = []

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 280),
                          styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "SeaDive Helper Playground"
        button.frame = NSRect(x: 50, y: 145, width: 120, height: 34)
        button.target = self
        button.action = #selector(increment)
        notes.placeholderString = "Notes"
        notes.target = self
        notes.action = #selector(submitNotes)
        window.contentView?.addSubview(button)
        window.contentView?.addSubview(notes)
    }

    @objc private func increment() { count += 1 }
    @objc private func submitNotes() { submissions += 1 }

    func center() -> CommandCenter {
        let controls = DesktopControls(target: { _ in .current }, trusted: { _ in true }, find: { pid, query, typing in
            self.lookups += 1
            if self.lookups == 2 { self.beforeRecheck?() }
            let handle = AXUIElementCreateApplication(pid) // identity token only
            let label = query ?? self.window.title
            let view: NSView
            let role: String
            if query == nil {
                view = try XCTUnwrap(self.window.contentView)
                role = "AXWindow"
            } else if DesktopIntent.matches(self.button.title, label) && !typing {
                view = self.button
                role = "AXButton"
            } else if DesktopIntent.matches(self.notes.placeholderString ?? "", label) {
                view = self.notes
                role = "AXTextField"
            } else {
                throw CommandProblem("Unknown control")
            }
            return DesktopTarget(pid: pid, window: handle, title: self.window.title, element: handle,
                                 frame: view.frame, label: label, role: role,
                                 canPress: view === self.button && self.button.isEnabled,
                                 canFill: view === self.notes && self.notes.stringValue.isEmpty)
        }, restore: { _ in self.focusRestored = true }, press: { match in
            XCTAssertEqual(match.label, self.button.title)
            self.button.performClick(nil)
        }, fill: { match, text in
            XCTAssertEqual(match.label, self.notes.placeholderString)
            XCTAssertTrue(self.focusRestored)
            self.notes.stringValue = text
        })
        let center = CommandCenter(observeWorkspace: false, controls: controls)
        center.highlight = { self.highlights.append(($0, $1)) }
        return center
    }
}

@MainActor
final class FunctionalTests: XCTestCase {
    private func desktop() -> TestDesktop {
        _ = NSApplication.shared
        return TestDesktop()
    }

    func testActiveWindow() async {
        let app = desktop()
        let center = app.center()
        center.mode = .watch
        center.submit("What window is active?")
        await center.waitForCommand()
        XCTAssertTrue(center.result.contains(app.window.title), center.result)
        XCTAssertTrue(app.highlights.isEmpty)
        XCTAssertFalse(app.window.isVisible)
    }

    func testPointAtButton() async throws {
        let app = desktop()
        let center = app.center()
        center.submit("Show me Count up")
        await center.waitForCommand()
        let (target, label) = try XCTUnwrap(app.highlights.first)
        XCTAssertEqual(label, app.button.title)
        let layout = try XCTUnwrap(GuidePlacement(target: target, screens: [CGRect(x: 0, y: 0, width: 1280, height: 800)]))
        let box = CGRect(x: layout.panel.minX + layout.outline.minX,
                         y: 800 - layout.panel.maxY + layout.outline.minY,
                         width: layout.outline.width, height: layout.outline.height)
        XCTAssertTrue(box.contains(CGPoint(x: app.button.frame.midX, y: app.button.frame.midY)))
        XCTAssertFalse(box.intersects(app.notes.frame))
        XCTAssertEqual(app.count, 0)
    }

    func testAutomaticPress() async {
        let app = desktop()
        let center = app.center()
        center.mode = .act
        center.submit("Press Count up")
        await center.waitForCommand()
        XCTAssertEqual(app.count, 1, center.result)
        XCTAssertEqual(app.lookups, 2)
        XCTAssertFalse(center.busy)
    }

    func testTypeText() async {
        let app = desktop()
        let center = app.center()
        center.mode = .act
        center.submit(#"Type "Ready for review" into "Notes""#)
        await center.waitForCommand()
        XCTAssertEqual(app.notes.stringValue, "Ready for review", center.result)
        XCTAssertEqual(app.submissions, 0)
        center.submit(#"Type "Another" into "Notes""#)
        await center.waitForCommand()
        XCTAssertEqual(app.notes.stringValue, "Ready for review")
    }

    func testChangeDirection() async {
        let app = desktop()
        let center = app.center()
        center.mode = .act
        center.submit("Press Count up")
        center.submit("Show me Notes")
        await center.waitForCommand()
        XCTAssertEqual(app.highlights.last?.1, "Notes")
        XCTAssertEqual(app.count, 0)
        app.lookups = 0
        app.beforeRecheck = { [weak app] in app?.button.setFrameOrigin(.init(x: 260, y: 125)) }
        center.submit("Press Count up")
        await center.waitForCommand()
        XCTAssertTrue(center.result.contains("changed"), center.result)
        XCTAssertEqual(app.count, 0)
    }

    func testScreenNote() async throws {
        _ = NSApplication.shared
        var panels: [NSPanel] = []
        let renderer = ScreenNotePanel(area: { CGRect(x: 0, y: 0, width: 1280, height: 800) },
                                       present: { panels.append($0) })
        let center = CommandCenter(observeWorkspace: false, notePanel: renderer)
        defer { center.stopSession() }
        center.mode = .watch
        center.submit("Overlay: Test")
        await center.waitForCommand()
        XCTAssertTrue(panels.isEmpty)
        center.mode = .guide
        center.submit(#"Write "Check the build" on screen"#)
        await center.waitForCommand()
        XCTAssertTrue(try XCTUnwrap(panels.last).ignoresMouseEvents)
        XCTAssertEqual(center.noteText, "Check the build")
        center.submit("Make the overlay text amber")
        await center.waitForCommand()
        let painted = try XCTUnwrap(panels.last?.contentView as? NSHostingView<ScreenNoteView>)
        XCTAssertEqual(painted.rootView.text, "Check the build")
        XCTAssertEqual(painted.rootView.color, .amber)
        center.submit("Overlay: Ready for review")
        await center.waitForCommand()
        XCTAssertEqual(center.noteText, "Ready for review")
        XCTAssertEqual(panels.filter { $0.contentView != nil }.count, 1)
        center.submit("Clear overlay")
        await center.waitForCommand()
        XCTAssertNil(center.noteText)
        XCTAssertTrue(panels.allSatisfy { $0.contentView == nil })
        center.submit("Overlay: One more")
        await center.waitForCommand()
        XCTAssertEqual(center.noteText, "One more")
        center.stopSession()
        XCTAssertTrue(panels.allSatisfy { $0.contentView == nil })
        XCTAssertNil(center.noteText)
    }
}
#endif
