import ApplicationServices
import XCTest
@testable import SeaDive

final class ReportTextTests: XCTestCase {
    private let editor = ControlInfo(id: 0, role: "AXTextArea", label: "Document",
                                     rect: [10, 20, 500, 400], actions: ["fill"], state: "empty and writable")
    private let subject = ControlInfo(id: 0, role: "AXTextField", label: "Subject",
                                      rect: [10, 20, 500, 30], actions: ["fill"], state: "empty and writable")

    private func parse(_ action: String, _ value: String, in control: ControlInfo? = nil) throws -> MacStep {
        let step = MacStep(action: action, id: control?.id, value: value)
        let json = String(decoding: try JSONEncoder().encode(step), as: UTF8.self)
        return try MacStep.parse(json, controls: control.map { [$0] } ?? [])
    }

    func testFullReportIsPreservedInOneDocumentWriteOrAnswer() throws {
        let text = (1...80).map { "Station \($0) recorded 19°C. The wind speed was 27 km/h." }.joined(separator: "\n")
        XCTAssertGreaterThan(text.count, 600)
        XCTAssertEqual(try parse("fill", text, in: editor).value, text)
        XCTAssertEqual(try parse("done", text).value, text)
        XCTAssertThrowsError(try parse("fill", text, in: subject))
        XCTAssertThrowsError(try parse("fill", text))
        XCTAssertThrowsError(try parse("ask", text))
    }

    func testLongContentIsBoundedByCharactersAndEncodedSize() throws {
        let exact = String(repeating: "🌿", count: 8_192)
        XCTAssertEqual(try parse("fill", exact, in: editor).value, exact)
        XCTAssertEqual(try parse("done", exact).value, exact)
        let tooManyMarks = String(repeating: "a\u{0301}\u{0300}", count: 7_000)
        XCTAssertLessThan(tooManyMarks.count, 8_192)
        XCTAssertGreaterThan(tooManyMarks.utf8.count, 32_768)
        for invalid in [String(repeating: "A", count: 8_193), tooManyMarks] {
            XCTAssertThrowsError(try parse("fill", invalid, in: editor))
            XCTAssertThrowsError(try parse("done", invalid))
        }
        let short = String(repeating: "A", count: 600)
        XCTAssertEqual(try parse("fill", short, in: subject).value, short)
        XCTAssertThrowsError(try parse("fill", short + "A", in: subject))
        XCTAssertThrowsError(try parse("ask", short + "A"))
    }

    func testOnlyLineFeedsAreAllowedInMultilineReports() {
        for control in ["\0", "\u{001b}", "\u{202e}", "\r", "\t", "\u{2028}", "\u{2029}"] {
            let value = "First" + control + "Second"
            XCTAssertThrowsError(try parse("fill", value, in: editor))
            XCTAssertThrowsError(try parse("done", value))
        }
        XCTAssertThrowsError(try parse("fill", "One\nTwo", in: subject))
        XCTAssertThrowsError(try parse("ask", "One\nTwo"))
    }

    func testDescriptionOmitsPrivateTextButPreservesSearchContext() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let local = AXUIElementCreateApplication(pid)
        func map(_ item: ControlInfo) -> ControlMap {
            ControlMap(pid: pid, name: "Notebook", window: nil,
                       nodes: [.init(info: item, element: local, frame: .zero)], limited: false)
        }
        let privateText = "Private draft for review"
        for item in [editor, subject] {
            let step = try parse("fill", privateText, in: item)
            let description = step.describe(map(item))
            XCTAssertFalse(description.contains(privateText))
            XCTAssertTrue(description.contains(item.label))
            XCTAssertTrue(description.contains("\(privateText.count) characters"))
            XCTAssertFalse(step.activity(in: "Notebook").contains(privateText))
        }
        let search = ControlInfo(id: 0, role: "AXTextField", label: "", rect: [0, 0, 150, 24],
                                 actions: ["fill"], state: "empty search field, focused")
        let query = try parse("fill", "blue bicycle", in: search)
        XCTAssertTrue(query.describe(map(search)).contains("blue bicycle"))
    }
}
