#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import SeaDive

final class StartupTests: XCTestCase {
    @MainActor
    func testProgressUsesExpandedHUDOrVoiceBarAndForgetsOldResult() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = LiveSession()
        let voice = VoiceSession()
        let commands = CommandCenter(observeWorkspace: false)
        let inputs = InputController(voice: voice, commands: commands, defaults: defaults, listen: {})
        inputs.microphoneAtLaunch = false
        inputs.screenAtLaunch = false
        inputs.start(session)
        session.showHUD = true
        session.taskRunning = true
        voice.taskStatus = "Step 2 of 3"
        XCTAssertTrue(voice.compactPanel(inputs))
        session.hudCollapsed = true
        XCTAssertFalse(voice.compactPanel(inputs))
        session.hudCollapsed = false
        session.taskRunning = false
        session.presentResult("Model · Ready")
        XCTAssertEqual(session.hudTitle, "Result")
        XCTAssertEqual(session.hudDetail, "Ready")
        session.taskRunning = true
        XCTAssertTrue(session.hudResult.isEmpty)
        session.showHUD = false
        XCTAssertFalse(voice.compactPanel(inputs))
    }

    @MainActor
    func testMenuBarMarkRendersAtRestAndWithIndicators() throws {
        _ = NSApplication.shared
        for active in [false, true] {
            let icon = MenuIcon.image(capturing: active, observing: active, listening: active, unread: active)
            XCTAssertFalse(icon.isTemplate)
            XCTAssertEqual(icon.size.height, 16)
            XCTAssertEqual(icon.size.width, 16)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(icon.tiffRepresentation)))
            let scale = CGFloat(bitmap.pixelsHigh) / 16
            let colors = (2..<14).compactMap { y in
                bitmap.colorAt(x: Int(8 * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB)
            }
            XCTAssertTrue(colors.contains { $0.greenComponent > 0.8 && $0.alphaComponent > 0.9 })
            XCTAssertTrue(colors.contains { $0.greenComponent < 0.25 && $0.alphaComponent > 0.9 })
        }
    }

    @MainActor
    func testLiveTuningLaysOutOffscreenWithInputsOff() async {
        _ = NSApplication.shared
        let session = LiveSession()
        let host = NSHostingController(rootView: Dashboard(session: session, check: VideoCheck()))
        let size = host.sizeThatFits(in: NSSize(width: 1060, height: 785))
        XCTAssertTrue(size.width.isFinite && size.width > 0)
        XCTAssertTrue(size.height.isFinite && size.height > 0)
        XCTAssertNil(host.view.window)
        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(session.observing)
        XCTAssertFalse(session.includeDetail)
        XCTAssertFalse(session.showHUD)
        XCTAssertNil(session.frames.image)
    }

    @MainActor
    func testHUDSeparatesTaskStepsAndScreenDescriptions() async {
        let session = LiveSession()
        XCTAssertEqual(session.hudTitle, "Local preview")
        XCTAssertTrue(session.hudDetail.contains("descriptions are off"))
        session.activeStep = TaskProgress(steps: ["Find the times", "Enter the times"], index: 1)
        session.taskActivity = "Entering text…"
        XCTAssertEqual(session.hudTitle, "Step 2 of 2")
        XCTAssertEqual(session.hudDetail, "Enter the times\nEntering text…")
    }

    @MainActor
    func testIdleTuningCannotBeginSharing() async {
        let session = LiveSession()
        session.tuning = Tuning(captureFPS: 10, modelFPS: 12, window: 1, interval: 2)
        session.beginObservation()
        session.measure()
        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(session.observing)
        XCTAssertNil(session.measuredFPS)
        XCTAssertNil(session.appliedFPS)
        XCTAssertEqual(session.sampleCount, 0)
        XCTAssertNil(session.lastLatency)
        XCTAssertNil(session.observationError)
    }
}
#endif
