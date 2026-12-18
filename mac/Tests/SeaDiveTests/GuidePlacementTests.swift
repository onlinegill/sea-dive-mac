import Foundation
import XCTest
@testable import SeaDive

final class GuidePlacementTests: XCTestCase {
    let main = CGRect(x: 0, y: 0, width: 1512, height: 982)

    func testConvertsAXToAppKitPointsAcrossDisplays() throws {
        let upper = CGRect(x: 0, y: 982, width: 1920, height: 1080)
        let left = CGRect(x: -1200, y: 0, width: 1200, height: 800)
        let screens = [main, upper, left]
        for (x, y) in [(350, 250), (-1100, 350), (10, -880), (1480, 4)] {
            let target = CGRect(x: x, y: y, width: 30, height: 26)
            let g = try XCTUnwrap(GuidePlacement(target: target, screens: screens))
            XCTAssertEqual(g.panel.minX + g.outline.midX, target.midX)
            XCTAssertEqual(main.maxY - g.panel.maxY + g.outline.midY, target.midY)
            XCTAssertTrue(screens.contains { $0.contains(g.panel) })
            XCTAssertTrue(CGRect(origin: .zero, size: g.panel.size).contains(g.callout))
            XCTAssertFalse(g.callout.intersects(g.outline))
        }
    }

    func testUsesMostVisibleDisplayAndIgnoresMissingTargets() throws {
        let right = CGRect(x: main.width, y: 0, width: 1280, height: 720)
        let split = CGRect(x: main.width - 12, y: 350, width: 80, height: 30)
        let g = try XCTUnwrap(GuidePlacement(target: split, screens: [main, right]))
        XCTAssertTrue(right.contains(g.panel))
        XCTAssertNil(GuidePlacement(target: .zero, screens: [main]))
        XCTAssertNil(GuidePlacement(target: .infinite, screens: [main]))
        XCTAssertNil(GuidePlacement(target: split.offsetBy(dx: 9000, dy: 0), screens: [main]))
    }
}
