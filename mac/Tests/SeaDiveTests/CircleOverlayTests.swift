import XCTest
@testable import SeaDive

@MainActor
final class CircleOverlayTests: XCTestCase {
    private let original = CircleContext(owner: 123, interactions: [0, 0, 0, 0, 0])

    func testSwitchClickScrollAndTypingDismissBeforeTimeout() async throws {
        let overlay = CircleOverlay()
        var changes = [CircleContext(owner: 456, interactions: original.interactions)]
        for index in original.interactions.indices {
            var events = original.interactions
            events[index] += 1
            changes.append(CircleContext(owner: original.owner, interactions: events))
        }
        for change in changes {
            overlay.watch(original, lifetime: .seconds(6), current: { change }) {
                XCTFail("Should dismiss without querying the old window")
                return true
            }
            let task = try XCTUnwrap(overlay.monitor)
            let start = ContinuousClock.now
            await task.value
            XCTAssertLessThan(start.duration(to: .now), .seconds(2))
            XCTAssertNil(overlay.monitor)
        }
    }

    func testChangeToTargetDismissesWithoutInput() async throws {
        let overlay = CircleOverlay()
        overlay.watch(original, lifetime: .seconds(6), current: { self.original }) { false }
        let task = try XCTUnwrap(overlay.monitor)
        let start = ContinuousClock.now
        await task.value
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertNil(overlay.monitor)
    }

    func testReplacementSurvivesOldTimerAndThenExpires() async throws {
        let overlay = CircleOverlay()
        overlay.watch(original, lifetime: .milliseconds(50), current: { self.original }) { true }
        let previous = try XCTUnwrap(overlay.monitor)
        overlay.watch(original, lifetime: .milliseconds(500), current: { self.original }) { true }
        XCTAssertTrue(previous.isCancelled)
        try await Task.sleep(for: .milliseconds(210))
        let replacement = try XCTUnwrap(overlay.monitor)
        await replacement.value
        XCTAssertNil(overlay.monitor)
    }
}

extension CircleOverlayTests {
    func testActionPointerConvertsGlobalCoordinatesAndRespectsOptOut() async throws {
        XCTAssertEqual(ActionPointer.origin(at: CGPoint(x: -120, y: 1250), screenTop: 1000),
                       CGPoint(x: -164, y: -294))
        XCTAssertEqual(ActionPointer.textAnchor(in: CGRect(x: 10, y: 20, width: 22, height: 600)),
                       CGPoint(x: 21, y: 38))
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(false, forKey: "showActionPointer")
        let pointer = ActionPointer(defaults: prefs)
        pointer.show(at: CGPoint(x: 100, y: 120))
        XCTAssertNil(pointer.panel)
        pointer.hide()
    }
}
