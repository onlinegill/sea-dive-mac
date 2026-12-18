import ApplicationServices
import XCTest
@testable import SeaDive

final class TaskChecklistTests: XCTestCase {
    func testNativeHighlightDoesNotRequireFindingTheOverlayInsideTheTargetApp() {
        var checklist = TaskChecklist(count: 3, checks: ["read", "write", "highlight"])
        let review = TaskReview(status: .incomplete, verified: [1, 2], missing: [3])
        XCTAssertEqual(review.confirmingDisplayedLabel(3, checklist: checklist), review)
        checklist.confirm(3, with: .overlay)
        XCTAssertEqual(review.confirmingDisplayedLabel(3, checklist: checklist).status, .verified)
        for other in [TaskReview(status: .incomplete, verified: [1], missing: [2, 3]),
                      TaskReview(status: .incomplete, verified: [1], missing: [3]),
                      TaskReview(status: .uncertain, verified: [1, 2], missing: [3])] {
            XCTAssertEqual(other.confirmingDisplayedLabel(3, checklist: checklist), other)
        }
        XCTAssertTrue(TaskReview.requestedLabel("Harbor forecast", in: "Circle the Harbor Forecast label"))
        XCTAssertFalse(TaskReview.requestedLabel("cast", in: "Circle the forecast"))
        XCTAssertFalse(TaskReview.requestedLabel(".*", in: "Circle the result"))
        XCTAssertFalse(TaskReview.requestedLabel(" ", in: "Circle the result"))
        checklist.reopen(3)
        XCTAssertEqual(review.confirmingDisplayedLabel(3, checklist: checklist), review)
    }

    func testMovingAheadAndClickingAreNotVerification() {
        var progress = TaskProgress(steps: ["Open app", "Read forecast", "Write note", "Save"],
                                    checks: ["launch", "read", "write", "result"])
        progress.begin(1)
        XCTAssertTrue(progress.checklist.confirm(1, with: .foreground))
        progress.begin(4)
        progress.checklist.needsCheck(4)
        XCTAssertEqual(progress.checklist.completed, 1)
        XCTAssertEqual(progress.checklist.unfinished, [2, 3, 4])
        XCTAssertEqual(progress.checklist.items[3].state, .checking)
        XCTAssertFalse(progress.checklist.confirm(3, with: .foreground))
        XCTAssertFalse(progress.checklist.confirm(4, with: .textReadBack))
        XCTAssertTrue(progress.checklist.confirm(2, with: .source))
        XCTAssertTrue(progress.checklist.confirm(3, with: .textReadBack))
        progress.needsRepair()
        XCTAssertEqual(progress.checklist.next, 4)
        progress.begin(4)
        XCTAssertEqual(progress.checklist.items[3].attempts, 2)
        XCTAssertEqual(progress.checklist.items[2].proof, .textReadBack)
        XCTAssertEqual(progress.lines.filter { $0.hasPrefix("✓") }.count, 3)
    }

    func testReviewReopensOnlyTheReportedGaps() {
        var checklist = TaskChecklist(count: 4, checks: ["launch", "read", "write", "highlight"])
        checklist.confirm(1, with: .foreground)
        checklist.confirm(2, with: .source)
        checklist.confirm(3, with: .textReadBack)
        let review = TaskReview.parse(#"{"verifiedSteps":[1,2],"missingSteps":[3,4],"status":"verified"}"#, count: 4)
        XCTAssertEqual(review.status, .incomplete)
        checklist.apply(review)
        XCTAssertEqual(checklist.next, 3)
        XCTAssertEqual(checklist.unfinished, [3, 4])
        XCTAssertNil(checklist.items[2].proof)
        XCTAssertEqual(checklist.items[1].proof, .source)
        let restored = TaskProgress(steps: ["a","b","c","d"], resuming: checklist)
        XCTAssertEqual(restored.index, 2)
        checklist.apply(TaskReview.parse(#"{"status":"verified","verifiedSteps":[1,2,3,4]}"#, count: 4))
        XCTAssertEqual(checklist.completed, 4)
        XCTAssertNil(checklist.next)
        XCTAssertEqual(checklist.items[0].proof, .foreground)
        XCTAssertEqual(checklist.items[3].proof, .outcome)
    }

    func testPartialInvalidOrContradictoryReportsCannotComplete() {
        for report in [
            #"{"status":"verified","verifiedSteps":[1]}"#,
            #"{"status":"verified","verifiedSteps":[1,2],"missingSteps":[1]}"#,
            #"{"status":"verified","verifiedSteps":[1,2,3]}"#,
            #"{"status":"verified","missingSteps":[-1]}"#,
            #"{"status":"uncertain","verifiedSteps":[1,2]}"#,
            #"{"status":"verified","verifiedSteps":["click now"]}"#,
            #"{"status":"verified""#
        ] {
            let review = TaskReview.parse(report, count: 2)
            XCTAssertEqual(review.status, .uncertain)
            var checklist = TaskChecklist(count: 2)
            checklist.apply(review)
            XCTAssertLessThan(checklist.completed, 2)
        }
        var unmatched = TaskChecklist(count: 2, checks: ["write"])
        XCTAssertFalse(unmatched.confirm(1, with: .textReadBack))
    }

    func testRetryIsScopedToOneIncompleteTask() {
        let progress = TaskProgress(steps: ["Open example", "Review results"])
        var turn = TaskTurn(request: "Check results", reply: "Interrupted", app: "Example", actions: [],
                            id: 9, outcome: .blocked, steps: progress.steps, checklist: progress.checklist)
        var retry = TaskPlan(intent: .act, steps: ["Continue"], needsWindow: true, continuePrevious: true,
                             relatedTurn: 9, resumeUnfinished: true)
        XCTAssertTrue(retry.canResumeChecklist(from: turn))
        retry.relatedTurn = 8
        XCTAssertFalse(retry.canResumeChecklist(from: turn))
        retry.relatedTurn = 9
        retry.resumeUnfinished = false
        XCTAssertFalse(retry.canResumeChecklist(from: turn))
        retry.resumeUnfinished = true
        turn.outcome = .clarification
        XCTAssertTrue(retry.canResumeChecklist(from: turn))
        retry.resumeUnfinished = nil
        XCTAssertFalse(retry.canResumeChecklist(from: turn))
        retry.resumeUnfinished = true
        turn.outcome = .verified
        XCTAssertFalse(retry.canResumeChecklist(from: turn))
    }

    @MainActor func testBriefFocusLossWaitsForTheExactWindow() async throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let window = AXUIElementCreateApplication(pid)
        let other = AXUIElementCreateSystemWide()
        func map(_ element: AXUIElement?) -> ControlMap {
            ControlMap(pid: pid, name: "Example", window: element, nodes: [], limited: false)
        }
        var front = false
        var checks = 0
        let current = try await map(window).revalidateWindow(isFront: {
            defer { front = true }
            return front
        }, inspect: {
            checks += 1
            return map(checks == 1 ? nil : checks == 2 ? other : window)
        })
        XCTAssertEqual(checks, 3)
        XCTAssertTrue(CFEqual(current.window!, window))
        do {
            _ = try await map(window).revalidateWindow(timeout: .zero, isFront: { true }, inspect: { map(other) })
            XCTFail("Should not pass a pending write to another document")
        } catch let problem as CommandProblem {
            XCTAssertFalse(problem.safeToReplan)
            XCTAssertTrue(problem.localizedDescription.contains("Nothing was sent"))
        }
        do {
            _ = try await map(window).revalidateWindow(timeout: .zero, isFront: { false },
                                                       inspect: { XCTFail("Read another app"); return map(window) })
            XCTFail("A background app cannot receive input")
        } catch is CommandProblem {}
    }
}
