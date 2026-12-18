import XCTest
@testable import SeaDive

final class RequestedDelayTests: XCTestCase {
    func testTimeComesFromAUserRequestedDelayAndMatchingMilestone() {
        let user = "Open the note. Wait for six seconds, then mark it."
        XCTAssertEqual(RequestedDelay.duration(title: "Wait 6 seconds", request: user), 6000)
        XCTAssertEqual(RequestedDelay.duration(title: "Wait 6 seconds", request: "Pause for 0.1 minutes."), 6000)
        XCTAssertEqual(RequestedDelay.duration(title: "Wait 1.5 seconds", request: "Wait 1500 ms then continue"), 1500)
        XCTAssertEqual(RequestedDelay.duration(title: "Pause for 20 seconds", request: "Wait twenty seconds"), 20000)
        XCTAssertNil(RequestedDelay.duration(title: "Wait 8 seconds", request: user))
        XCTAssertNil(RequestedDelay.duration(title: "Open the document", request: user))
        XCTAssertNil(RequestedDelay.duration(title: "Wait 6 seconds", request: "Do not wait six seconds."))
        XCTAssertNil(RequestedDelay.duration(title: "Wait 6 seconds", request: "Wait 6 seconds for it to load."))
        XCTAssertNil(RequestedDelay.duration(title: "Wait for the user", request: "Wait for me."))
        XCTAssertNil(RequestedDelay.duration(title: "Wait 9999999999 minutes", request: "Wait 9999999999 minutes"))
    }

    func testPauseFollowsTheCorrectedDraftEvenIfThePlannerSkipsAhead() throws {
        let goal = "Wait 1 second, write the report, wait six seconds, then circle it."
        var progress = TaskProgress(steps: ["Wait 1 second", "Write report", "Wait 6 seconds", "Circle"],
                                    checks: ["result", "write", "result", "highlight"])
        let done = MacStep(action: "done", id: nil, value: "", milestone: 4)
        XCTAssertTrue(progress.checklist.confirm(1, with: .elapsed))
        let delay = try XCTUnwrap(RequestedDelay.due(before: done, progress: progress, request: goal))
        XCTAssertEqual(delay.missingPrerequisite(in: progress.checklist), 2)
        XCTAssertTrue(progress.checklist.confirm(2, with: .textReadBack))
        XCTAssertNil(delay.missingPrerequisite(in: progress.checklist))
        XCTAssertTrue(progress.checklist.confirm(3, with: .elapsed))
        let update = TaskUpdate(intent: .revise, changes: [.init(step: 2, title: "Write one sentence")])
        XCTAssertEqual(progress.revise(update), [2, 3])
        XCTAssertEqual(progress.checklist.items.first?.proof, .elapsed)
        XCTAssertEqual(progress.checklist.unfinished, [2, 3, 4])
        XCTAssertEqual(RequestedDelay.due(before: done, progress: progress, request: goal)?.step, 3)
        XCTAssertEqual(delay.missingPrerequisite(in: progress.checklist), 2)
    }

    func testSkippedWaitIsInsertedOnceBeforeTheNextAction() throws {
        var progress = TaskProgress(steps: ["Open editor", "Wait 6 seconds", "Circle result"],
                                    checks: ["launch","result","highlight"])
        let goal = "Open the editor, wait six seconds, circle the result."
        let first = MacStep(action: "openApp", id: nil, value: "Editor", milestone: 1)
        let last = MacStep(action: "circle", id: 1, value: "", milestone: 3)
        XCTAssertNil(RequestedDelay.due(before: first, progress: progress, request: goal))
        let start = ContinuousClock.now
        let wait = try XCTUnwrap(RequestedDelay.due(before: last, progress: progress, request: goal, now: start))
        XCTAssertEqual(wait.step, 2)
        XCTAssertEqual(wait.secondsLeft(at: start), 6)
        XCTAssertEqual(wait.secondsLeft(at: start + .milliseconds(5900)), 1)
        XCTAssertEqual(wait.secondsLeft(at: start + .seconds(7)), 0)
        let review = TaskReview(status: .incomplete, verified: [1,3], missing: [2])
        XCTAssertEqual(review.withElapsedTimes(progress.checklist), review)
        XCTAssertFalse(progress.checklist.confirm(3, with: .elapsed))
        XCTAssertTrue(progress.checklist.confirm(2, with: .elapsed))
        XCTAssertEqual(review.withElapsedTimes(progress.checklist).status, .verified)
        XCTAssertNil(RequestedDelay.due(before: last, progress: progress, request: goal))
        let stillMissing = TaskReview(status: .incomplete, verified: [1], missing: [2,3])
        XCTAssertEqual(stillMissing.withElapsedTimes(progress.checklist).missing, [3])
        XCTAssertEqual(stillMissing.withElapsedTimes(progress.checklist).status, .incomplete)
        XCTAssertEqual(TaskReview(status: .incomplete, verified: [1], missing: [2])
            .withElapsedTimes(progress.checklist).status, .uncertain)
    }
}
