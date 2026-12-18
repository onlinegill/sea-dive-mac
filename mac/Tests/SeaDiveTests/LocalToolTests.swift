import XCTest
@testable import SeaDive

final class LocalToolTests: XCTestCase {
    func testClockWithoutZoneUsesThisMac() throws {
        let output = try LocalTool.run("clock")
        XCTAssertTrue(output.contains(TimeZone.current.identifier))
        XCTAssertTrue(output.contains("UTC"))
    }

    func testClockWithNamedZone() throws {
        let output = try LocalTool.run("clock America/Chicago")
        XCTAssertTrue(output.contains("America/Chicago"))
    }

    func testClockRejectsAnUnknownZone() {
        XCTAssertThrowsError(try LocalTool.run("clock Mars/Olympus"))
    }

    func testUnknownToolIsRejected() {
        XCTAssertThrowsError(try LocalTool.run("weather Chicago"))
        XCTAssertThrowsError(try LocalTool.validate("weather"))
        XCTAssertNoThrow(try LocalTool.validate("clock"))
    }

    func testAnswerFormatOffersTheTool() throws {
        let format = MacStep.responseFormat(controls: [], hasImage: false, milestones: 1,
                                            allowDone: true, allowOverlay: false, answerOnly: true)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: format), as: UTF8.self)
        XCTAssertTrue(json.contains("\"tool\""))
        XCTAssertTrue(json.contains("\"done\""))
    }

    func testToolStepParses() throws {
        let step = try MacStep.parse(#"{"action":"tool","id":null,"value":"clock America/Chicago","milestone":1}"#,
                                     controls: [])
        XCTAssertEqual(step.action, "tool")
        XCTAssertEqual(step.value, "clock America/Chicago")
    }

    func testToolStepNeedsAValueAndNoControl() {
        XCTAssertThrowsError(try MacStep.parse(#"{"action":"tool","id":null,"value":""}"#, controls: []))
        XCTAssertThrowsError(try MacStep.parse(#"{"action":"tool","id":1,"value":"clock"}"#, controls: []))
    }

    func testToolResultsStayOutOfActionHistory() {
        var feedback = TaskFeedback()
        feedback.recordTool("clock", output: "noon", verified: true)
        XCTAssertFalse(feedback.hasActed)
        XCTAssertNil(feedback.lastAction)
        XCTAssertEqual(feedback.attempts.last, "TOOL clock → noon")
        XCTAssertEqual(feedback.completedSteps, 1)
    }
}
