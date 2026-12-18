#if os(macOS)
import ApplicationServices
import XCTest
@testable import SeaDive

final class CommandCenterTests: XCTestCase {
    @MainActor
    func testReadOnlyModesExplainWithoutLaunching() async throws {
        let center = CommandCenter()
        XCTAssertEqual(center.mode, .guide)
        for mode in [CommandCenter.Mode.watch, .guide] {
            center.mode = mode
            center.submit("Open Invented Demo App")
            for _ in 0..<100 where center.result == "Checking…" {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(center.result.contains("⌘Space"))
            XCTAssertFalse(center.busy)
        }
    }

    @MainActor
    func testCancelAndModeChangeInvalidateQueuedWork() async throws {
        let center = CommandCenter()
        center.mode = .act
        center.submit("Switch to Invented Demo App")
        center.cancel()
        center.submit("Switch to Another Invented Demo App")
        center.mode = .watch
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(center.result.isEmpty)
        XCTAssertFalse(center.busy)
    }

    func testApprovalBoundToAnEnabledUnchangedTarget() {
        // Local identity only. No AX queries or actions, and no permission prompt.
        let pid = ProcessInfo.processInfo.processIdentifier
        let handle = AXUIElementCreateApplication(pid)
        func target(x: CGFloat = 10, enabled: Bool = true, title: String = "Day 1",
                    label: String = "Count up") -> DesktopTarget {
            DesktopTarget(pid: pid, window: handle, title: title, element: handle,
                          frame: CGRect(x: x, y: 20, width: 50, height: 20),
                          label: label, role: "AXButton", canPress: enabled)
        }
        let approved = target()
        XCTAssertTrue(target().stillMatches(approved))
        XCTAssertFalse(target(x: 15).stillMatches(approved))
        XCTAssertFalse(target(enabled: false).stillMatches(approved))
        XCTAssertFalse(target(title: "Day 2").stillMatches(approved))
        XCTAssertFalse(target(label: "Reset count").stillMatches(approved))
    }

    func testTextApprovalCannotPressOrWriteToAChangedField() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let handle = AXUIElementCreateApplication(pid)
        func field(emptyAndWritable: Bool = true, label: String = "Notes", x: CGFloat = 20) -> DesktopTarget {
            DesktopTarget(pid: pid, window: handle, title: "Demo", element: handle,
                          frame: CGRect(x: x, y: 20, width: 100, height: 24),
                          label: label, role: "AXTextField", canPress: false, canFill: emptyAndWritable)
        }
        let approved = field()
        XCTAssertTrue(field().stillMatches(approved, typing: true))
        XCTAssertFalse(field().stillMatches(approved))
        XCTAssertFalse(field(emptyAndWritable: false).stillMatches(approved, typing: true))
        XCTAssertFalse(field().stillMatches(field(emptyAndWritable: false), typing: true))
        XCTAssertFalse(field(label: "Comments").stillMatches(approved, typing: true))
        XCTAssertFalse(field(x: 30).stillMatches(approved, typing: true))
    }

    @MainActor
    func testTextHandbackWaitsForApprovedApp() async throws {
        let own = ProcessInfo.processInfo.processIdentifier
        let target = own + 1
        var sequence: [pid_t?] = [own, nil, target]
        var activations = 0
        try await CommandCenter.restoreTextTarget(target, frontmost: {
            sequence.isEmpty ? target : sequence.removeFirst()
        }) {
            activations += 1
            return true
        }
        XCTAssertEqual(activations, 1)
        XCTAssertTrue(sequence.isEmpty)
        try await CommandCenter.restoreTextTarget(target, frontmost: { target }) {
            XCTFail("Already focused")
            return false
        }
    }

    @MainActor
    func testTextHandbackStopsOnInterruption() async throws {
        let own = ProcessInfo.processInfo.processIdentifier
        let target = own + 1
        var front = own
        do {
            try await CommandCenter.restoreTextTarget(target, frontmost: { front }) {
                front = own + 2
                return true
            }
            XCTFail("Another app took focus")
        } catch is CommandProblem {}
        do {
            try await CommandCenter.restoreTextTarget(target, frontmost: { front }) {
                XCTFail("Should not activate from another app")
                return true
            }
            XCTFail("Another app is already focused")
        } catch is CommandProblem {}
    }
}
#endif
