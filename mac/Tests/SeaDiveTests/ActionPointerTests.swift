import AppKit
import XCTest
@testable import SeaDive

/// Synthetic displays, inert elements and a recording renderer. No desktop
/// access, screenshots or mouse input are needed for these tests.
@MainActor
final class ActionPointerTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)

    func testTravelUsesThePreviousControlEvenAcrossAWideWindow() async throws {
        let start = CGPoint(x: 48, y: 88)
        let target = CGPoint(x: 1320, y: 812)
        let path = try XCTUnwrap(PointerTravel(target: target, previous: start, screens: [main], reduceMotion: false))
        XCTAssertEqual(path.start, start)
        XCTAssertEqual(path.position(at: 0), start)
        XCTAssertEqual(path.position(at: 0.5), CGPoint(x: 684, y: 450))
        XCTAssertEqual(path.position(at: 1), target)
        XCTAssertLessThanOrEqual(path.duration, 0.27)
        XCTAssertGreaterThan(path.duration, 0.15)
        let frames = (0...30).map { path.position(at: CGFloat($0) / 30) }
        for (a, b) in zip(frames, frames.dropFirst()) {
            XCTAssertGreaterThan(b.x, a.x)
            XCTAssertGreaterThan(b.y, a.y)
            XCTAssertTrue(main.contains(b))
        }
        XCTAssertLessThan(frames[1].x - frames[0].x, frames[15].x - frames[14].x)
    }

    func testAboveBelowLeftAndMenuBarEdgesUseTheCorrectDisplay() async throws {
        let screens = [main, CGRect(x: -1250, y: 0, width: 1200, height: 800),
                       CGRect(x: 0, y: 900, width: 1200, height: 700),
                       CGRect(x: 0, y: -800, width: 1200, height: 800)]
        for point in [CGPoint.zero, CGPoint(x: -1250, y: 100), CGPoint(x: 1199, y: -700),
                      CGPoint(x: 0, y: 900), CGPoint(x: 1199, y: 1699)] {
            let path = try XCTUnwrap(PointerTravel(target: point, previous: CGPoint(x: 1800, y: 80),
                                                    screens: screens, reduceMotion: false))
            XCTAssertTrue(path.display.contains(path.start))
            XCTAssertTrue(path.display.contains(path.position(at: 0.5)))
            XCTAssertTrue(path.display.contains(path.target))
            let origin = ActionPointer.origin(at: path.target, screenTop: path.screenTop)
            XCTAssertEqual(origin.x + 44, point.x)
            XCTAssertEqual(origin.y + 44, 900 - point.y)
        }
        let crossing = try XCTUnwrap(PointerTravel(target: CGPoint(x: 6, y: 210), previous: CGPoint(x: -60, y: 200),
                                                   screens: screens, reduceMotion: false))
        XCTAssertTrue(main.contains(crossing.start))
        XCTAssertNil(PointerTravel(target: CGPoint(x: -10, y: 200), previous: nil, screens: screens, reduceMotion: false))
        XCTAssertNil(PointerTravel(target: CGPoint(x: CGFloat.nan, y: 0), previous: nil, screens: screens, reduceMotion: false))
    }

    func testReducedMotionAndRepeatedPressRenderOnlyTheDestination() async throws {
        let target = CGPoint(x: 440, y: 650)
        for reduced in [false, true] {
            let path = try XCTUnwrap(PointerTravel(target: target, previous: reduced ? .zero : target,
                                                    screens: [main], reduceMotion: reduced))
            var frames: [CGPoint] = []
            try await path.move { frames.append($0) }
            XCTAssertEqual(frames, [target])
        }
    }

    func testMotionArrivesExactlyBeforeInput() async throws {
        let path = try XCTUnwrap(PointerTravel(target: CGPoint(x: 205, y: 180), previous: CGPoint(x: 120, y: 120),
                                                screens: [main], reduceMotion: false))
        var frames: [CGPoint] = []
        try await path.move { frames.append($0) }
        XCTAssertEqual(frames.first, path.start)
        XCTAssertEqual(frames.last, path.target)
        XCTAssertEqual(frames.filter { $0 == path.target }.count, 1)
    }

    func testDisplayRearrangementDismissesAnExistingMarker() async throws {
        let original = CircleContext(owner: 40, interactions: [0], screens: [main])
        let rearranged = CircleContext(owner: 40, interactions: [0], screens: [main, main.offsetBy(dx: -1440, dy: 0)])
        let overlay = CircleOverlay()
        overlay.watch(original, lifetime: .seconds(2), current: { rearranged }) {
            XCTFail("The original display layout is gone.")
            return true
        }
        let task = try XCTUnwrap(overlay.monitor)
        await task.value
        XCTAssertNil(overlay.monitor)
    }

    func testCorrectionDuringGlidePreventsDispatch() async throws {
        let path = try XCTUnwrap(PointerTravel(target: CGPoint(x: 1200, y: 800), previous: .zero,
                                                screens: [main], reduceMotion: false))
        var frames: [CGPoint] = []
        do {
            try await ActionBoundary.$shouldPause.withValue({ !frames.isEmpty }) {
                try await path.move { frames.append($0) }
                XCTFail("A correction should hold this input before it reaches the control.")
            }
        } catch is ActionBoundary.Interrupted {}
        XCTAssertEqual(frames.count, 1)
        XCTAssertNotEqual(frames.last, path.target)
    }

    func testCancellationAndNewInputDuringFinalInspectionDoNotReachTheAction() async throws {
        let path = try XCTUnwrap(PointerTravel(target: CGPoint(x: 660, y: 440), previous: .zero,
                                                screens: [main], reduceMotion: false))
        let movement = Task {
            try await path.move { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        do {
            try await movement.value
            XCTFail("A cancelled motion must not dispatch.")
        } catch is CancellationError {}
        let map = ControlMap(pid: 1, name: "Fixture", window: nil, nodes: [], limited: false)
        for failedRead in [false, true] {
            var pending = false
            do {
                try await ActionBoundary.$shouldPause.withValue({ pending }) {
                    _ = try await map.revalidateWindow(isFront: { true }) {
                        pending = true
                        if failedRead { throw CommandProblem("Window lost focus.") }
                        return map
                    }
                    XCTFail("An intervening instruction should prevent input even if the original map was still valid.")
                }
            } catch is ActionBoundary.Interrupted {}
        }
    }

    func testPointerTargetsUseActualButtonEditorAndClosedMenuHeadingBounds() async {
        let element = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        func node(_ id: Int, _ role: String, _ label: String, _ frame: CGRect, _ action: String) -> ControlMap.Node {
            let info = ControlInfo(id: id, role: role, label: label, rect: [], actions: [action], state: nil)
            return .init(info: info, element: element, frame: frame)
        }
        let nodes = [
            node(0, "AXButton", "Next", CGRect(x: 300, y: 40, width: 60, height: 22), "AXPress"),
            node(1, "AXTextArea", "Editor", CGRect(x: -920, y: 100, width: 800, height: 650), "fill"),
            node(2, "AXMenuBarItem", "File", CGRect(x: 32, y: 0, width: 40, height: 24), "inspectMenu"),
            node(3, "AXMenuItem", "File → New", .zero, "AXPress")
        ]
        var map = ControlMap(pid: 1, name: "Fixture", window: nil, nodes: nodes, limited: false)
        let command = MacStep(action: "AXPress", id: 3, value: "")
        XCTAssertNil(map.pointerTarget(for: command))
        map.expandedMenu = "File"
        XCTAssertEqual(map.pointerTarget(for: command), CGPoint(x: 52, y: 12))
        XCTAssertEqual(map.pointerTarget(for: MacStep(action: "AXPress", id: 0, value: "")), CGPoint(x: 330, y: 51))
        XCTAssertEqual(map.pointerTarget(for: MacStep(action: "fill", id: 1, value: "Test")), CGPoint(x: -902, y: 118))
        XCTAssertNil(map.pointerTarget(for: MacStep(action: "AXPress", id: 42, value: "")))
        XCTAssertNil(map.pointerTarget(for: MacStep(action: "shortcut", id: nil, value: "cmd+n")))
    }

    func testOptOutStillRunsActionExactlyOnceWithoutAPanel() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "showActionPointer")
        let pointer = ActionPointer(defaults: defaults)
        var count = 0
        try await pointer.indicate(at: .zero, owner: 0, stillValid: { XCTFail("Unexpected monitor"); return false }) {
            count += 1
        }
        XCTAssertEqual(count, 1)
        XCTAssertNil(pointer.panel)
    }

    func testVisualMarkerCropStaysWithinWindowAndRecognizesChangedContent() async {
        let area = CGRect(x: -920, y: 130, width: 670, height: 400)
        XCTAssertEqual(VisualMarkerSample.crop(around: CGPoint(x: -920, y: 130), in: area),
                       CGRect(x: 0, y: 0, width: 24, height: 24))
        XCTAssertEqual(VisualMarkerSample.crop(around: CGPoint(x: -500, y: 230), in: area),
                       CGRect(x: 396, y: 76, width: 48, height: 48))
        XCTAssertNil(VisualMarkerSample.crop(around: .zero, in: area))
        let original = [UInt8](repeating: 64, count: 16 * 16 * 4)
        var current = [UInt8](repeating: 66, count: original.count)
        current[0] = 210
        XCTAssertTrue(VisualMarkerSample.matches(original, current))
        for i in 0..<12 { current[i * 4 + 1] = 220 }
        XCTAssertFalse(VisualMarkerSample.matches(original, current))
        XCTAssertFalse(VisualMarkerSample.matches(original, []))
    }
}
