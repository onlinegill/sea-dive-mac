#if os(macOS)
import AppKit
import XCTest
@testable import SeaDive

final class WindowVisionTests: XCTestCase {
    private let frame = CGRect(x: 0, y: 29, width: 1496, height: 886)
    private func item(_ id: CGWindowID, _ title: String?, pid: pid_t = 9,
                      layer: Int = 0, offset: CGFloat = 0) -> WindowCandidate {
        WindowCandidate(id: id, pid: pid, frame: frame.offsetBy(dx: offset, dy: 0),
                        title: title, layer: layer)
    }

    private func select(_ choices: [WindowCandidate], _ title: String?, front: CGWindowID? = nil) -> CGWindowID? {
        WindowCandidate.match(choices, pid: 9, frame: frame, title: title,
                              appName: "Google Chrome", frontID: front)?.id
    }

    func testStackedBrowserWindowsWithProfileSuffix() {
        let items = [item(19, "Calendar"), item(21, "Forecast")]
        let title = "Forecast - Default - Google Chrome"
        XCTAssertEqual(select(items, title, front: 21), 21)
        XCTAssertEqual(select(items.reversed(), title, front: 21), 21)
        XCTAssertNil(select(items, title, front: 19), "Order and focus disagree")
        XCTAssertNil(select(items, "Forecast 2026 - Google Chrome", front: 21))
        XCTAssertNil(select(items, "Forecast - Unrelated", front: 21))
    }

    func testDuplicatesNeedBothTitleAndFrontOrder() {
        let items = [item(31, "Untitled"), item(32, "Untitled")]
        XCTAssertNil(select(items, "Untitled"))
        XCTAssertEqual(select(items, "Untitled", front: 31), 31)
        XCTAssertNil(select(items, "", front: 31))
        XCTAssertNil(select([item(31, nil), item(32, nil)], nil, front: 31))
    }

    func testNeverSubstituteOtherOwnerLayerOrDifferentWindow() {
        XCTAssertNil(select([item(1, "Forecast", pid: 7), item(2, "Forecast", layer: 3),
                             item(3, "Forecast", offset: 8)], "Forecast"))
        XCTAssertEqual(select([item(4, "Forecast", offset: 0.5)], "Forecast"), 4)
        XCTAssertNil(select([item(4, "Different", offset: 0.5)], "Forecast"))
        XCTAssertEqual(select([item(6, nil)], nil), 6)
    }

    func testDisabledViewCannotProduceCoordinateCommands() throws {
        let format = MacStep.responseFormat(controls: [], hasImage: false, milestones: 1,
            allowDone: false, allowOverlay: true, allowView: false)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: format), as: UTF8.self)
        for name in ["view", "circlePoint", "dragPoint", "clickPoint", "done"] {
            XCTAssertFalse(json.contains("\"" + name + "\""))
        }
        XCTAssertTrue(json.contains("ask"))
    }
}
#endif
