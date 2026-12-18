import AppKit
import XCTest
@testable import SeaDive

final class WindowBehindTests: XCTestCase {
    private let frame = CGRect(x: 100, y: 40, width: 640, height: 480)
    private let own: pid_t = 101
    private let front: pid_t = 102
    private let other: pid_t = 103

    private func window(_ id: CGWindowID, _ pid: pid_t, _ title: String? = nil,
                        x: CGFloat = 100, layer: Int = 0) -> WindowCandidate {
        WindowCandidate(id: id, pid: pid, frame: frame.offsetBy(dx: x - frame.minX, dy: 0),
                        title: title, layer: layer)
    }

    private func select(_ stack: [WindowCandidate], active: pid_t? = 102,
                        focus: WindowBehind.Identity? = nil) -> WindowBehind.Pair? {
        WindowBehind.select(stack, front: front, own: own, active: active,
                            focus: focus ?? .init(frame: frame, title: "Source"), appName: "Browser")
    }

    func testCrossAppIgnoresOwnHUDPanelsAndUnrelatedMonitors() throws {
        let pair = try XCTUnwrap(select([
            window(90, own), window(91, other, layer: 5), window(1, front, "Source"),
            window(2, other, x: -900), window(3, other, x: frame.maxX),
            window(4, other, x: 680), window(5, front)
        ], active: own))
        XCTAssertEqual(pair.source.id, 1)
        XCTAssertEqual(pair.target.id, 4)
        XCTAssertEqual(pair.target.pid, other)
    }

    func testSameAppDoesNotNeedTitlesWhenTheOnlyOtherHandleMatches() throws {
        let stack = [window(1, front), window(2, front), window(3, other)]
        let pair = try XCTUnwrap(select(stack))
        XCTAssertEqual(pair.target.id, 2)
        XCTAssertEqual(pair.target.pid, front)
        let handles: [WindowBehind.Identity] = [.init(frame: frame, title: nil)]
        XCTAssertEqual(WindowBehind.index(of: pair, in: stack, handles: handles, appName: "Editor"), 0)
    }

    func testRefusesStaleFocusMissingOverlapAndUnexpectedApp() {
        let stack = [window(1, front, "Source"), window(2, other)]
        XCTAssertNil(select(stack, active: other))
        XCTAssertNil(select(stack, active: nil))
        XCTAssertNil(select(stack.reversed()))
        XCTAssertNil(select(stack, focus: .init(frame: frame, title: "Changed")))
        XCTAssertNil(select(stack, focus: .init(frame: frame.offsetBy(dx: 50, dy: 0), title: "Source")))
        XCTAssertNil(select([window(1, front), window(2, other, x: frame.maxX)]))
        XCTAssertNil(select([window(1, front), window(1, front)]))
    }

    func testPinnedPairRejectsReplacementMovementAndRoleReversal() throws {
        let source = window(1, front, "Source")
        let target = window(2, front, "Target")
        let pair = try XCTUnwrap(select([source, target]))
        XCTAssertTrue(pair.same(as: try XCTUnwrap(select([source, target]))))
        XCTAssertFalse(pair.same(as: try XCTUnwrap(select([source, window(3, front, "Target")]))))
        XCTAssertFalse(pair.same(as: try XCTUnwrap(select([source, window(2, other, "Target")]))))
        XCTAssertFalse(pair.same(as: try XCTUnwrap(select([source, window(2, front, "Target", x: 140)]))))
        XCTAssertFalse(pair.same(as: .init(source: target, target: source)))
    }

    func testRejectsBothDirectionsOfAmbiguityAndNeverFallsThrough() throws {
        let stack = [window(1, front), window(2, other), window(3, other)]
        let pair = try XCTUnwrap(select(stack))
        let one = WindowBehind.Identity(frame: frame, title: nil)
        XCTAssertNil(WindowBehind.index(of: pair, in: stack, handles: [one], appName: "Editor"))
        XCTAssertNil(WindowBehind.index(of: pair, in: Array(stack.prefix(2)), handles: [one, one], appName: "Editor"))
        let missing = [window(1, front), window(2, other, x: 175), window(3, other)]
        let intended = try XCTUnwrap(select(missing))
        XCTAssertNil(WindowBehind.index(of: intended, in: missing, handles: [one], appName: "Editor"))
    }

    func testUsesTitlesToDisambiguateNotAccessibilityOrdering() throws {
        let stack = [window(1, front), window(2, other, "Report — Editor"), window(3, other, "Report 2")]
        let pair = try XCTUnwrap(select(stack))
        let handles: [WindowBehind.Identity] = [.init(frame: frame, title: "Report 2"), .init(frame: frame, title: "Report")]
        XCTAssertEqual(WindowBehind.index(of: pair, in: stack, handles: handles, appName: "Editor"), 1)
        XCTAssertNil(WindowBehind.index(of: pair, in: stack, handles: handles, appName: "Other"))
    }

    func testActivationCanRaiseOnlyFromKnownPriorWindowAndNeverTwice() throws {
        let source = window(1, front)
        let prior = window(2, other, "Prior", x: 1100)
        let target = window(3, other, "Target")
        let stack = [source, prior, target]
        let pair = try XCTUnwrap(select(stack))
        func next(_ now: [WindowCandidate]) -> WindowBehind.Next {
            WindowBehind.next(pair, before: stack, now: now,
                              prior: .init(frame: prior.frame, title: prior.title), appName: "Editor")
        }
        XCTAssertEqual(next([target, prior, source]), .verify)
        XCTAssertEqual(next([prior, target, source]), .raise)
        XCTAssertEqual(next([window(4, other, "Prior", x: 1100), target, source]), .stop)
        XCTAssertEqual(next([source, target, prior]), .stop)
        XCTAssertEqual(next([prior, source]), .stop)
        XCTAssertEqual(next([prior, window(3, other, "Changed"), source]), .stop)
    }

    func testNewWindowInsertedJustBeforeSameAppRaiseCancelsTheSwitch() throws {
        let source = window(1, front)
        let target = window(2, front)
        let stack = [source, target]
        let pair = try XCTUnwrap(select(stack))
        let prior = WindowBehind.Identity(frame: frame, title: nil)
        XCTAssertEqual(WindowBehind.next(pair, before: stack, now: stack, prior: prior, appName: "Editor"), .raise)
        XCTAssertEqual(WindowBehind.next(pair, before: stack, now: [source, window(4, other), target],
                                          prior: prior, appName: "Editor"), .stop)
    }

    func testProtectedAppImmediatelyBehindCannotBeSkippedToAnotherWindow() throws {
        let stack = [window(1, front), window(2, other), window(3, front)]
        XCTAssertEqual(try XCTUnwrap(select(stack)).target.pid, other)
        XCTAssertTrue(WindowBehind.restricted(name: "Bitwarden", bundle: ""))
        XCTAssertTrue(WindowBehind.restricted(name: "Passwörter", bundle: "com.apple.Passwords"))
        XCTAssertTrue(WindowBehind.restricted(name: "1Password 8", bundle: ""))
        XCTAssertTrue(WindowBehind.restricted(name: "Keychain Access", bundle: ""))
        XCTAssertTrue(WindowBehind.restricted(name: "SecurityAgent", bundle: ""))
        XCTAssertFalse(WindowBehind.restricted(name: "TextEdit", bundle: "com.apple.TextEdit"))
    }

    @MainActor
    func testSteeringAfterActivationIsNotAReplayablePreDispatchInterrupt() async throws {
        try WindowBehind.beforeRaise(activated: false)
        try ActionBoundary.$shouldPause.withValue({ true }) {
            XCTAssertThrowsError(try WindowBehind.beforeRaise(activated: false)) {
                XCTAssertTrue($0 is ActionBoundary.Interrupted)
            }
            XCTAssertThrowsError(try WindowBehind.beforeRaise(activated: true)) {
                XCTAssertEqual(($0 as? CommandProblem)?.safeToReplan, false)
            }
        }
    }
}
