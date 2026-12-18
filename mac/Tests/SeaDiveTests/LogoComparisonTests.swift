import Foundation
import XCTest
@testable import SeaDive

final class LogoComparisonTests: XCTestCase {
    private let sample = LogoSample(png: Data(), width: 2400, height: 1600,
                                    target: CGRect(x: 88, y: 48, width: 64, height: 64),
                                    lookupMS: 0.7, preparationMS: 550)

    func testPointUsesWholeImageAndTopLeftOrigin() throws {
        let result = try sample.compare(normalized: CGPoint(x: 0.05, y: 0.05), model: "Test", requestMS: 1300)
        XCTAssertTrue(result.hit)
        XCTAssertTrue(result.usefulCue)
        XCTAssertEqual(result.distanceOutsidePixels, 0)
        XCTAssertEqual(result.point, CGPoint(x: 120, y: 80))
        XCTAssertEqual(result.errorPixels, 0)
        XCTAssertEqual(result.sample.preparationMS, 550)
        XCTAssertEqual(result.sample.lookupMS, 0.7)
        XCTAssertEqual(result.requestMS, 1300)
    }

    func testNearMissIsNotSnappedToTheTarget() throws {
        let result = try sample.compare(normalized: CGPoint(x: 0.065, y: 0.05), model: "Test", requestMS: 12)
        XCTAssertFalse(result.hit)
        XCTAssertTrue(result.usefulCue)
        XCTAssertEqual(result.point.x, 156, accuracy: 0.01)
        XCTAssertEqual(result.distanceOutsidePixels, 4, accuracy: 0.01)
        XCTAssertEqual(result.errorPixels, 36, accuracy: 0.01)
        for x in [-0.1, 1.1, Double.nan, Double.infinity] {
            XCTAssertThrowsError(try sample.compare(normalized: CGPoint(x: x, y: 0), model: "Test", requestMS: 12))
        }
    }

    func testCueMarginUsesNearestEdgeOrCorner() throws {
        let edge = try sample.compare(normalized: CGPoint(x: 0.07, y: 0.05), model: "Test", requestMS: 1)
        XCTAssertFalse(edge.hit)
        XCTAssertEqual(edge.distanceOutsidePixels, 16, accuracy: 0.01)
        XCTAssertTrue(edge.usefulCue)

        // Twelve pixels past both edges puts the point more than 16 px from the corner.
        let corner = try sample.compare(normalized: CGPoint(x: 164.0 / 2400, y: 124.0 / 1600),
                                        model: "Test", requestMS: 1)
        XCTAssertFalse(corner.usefulCue)
        let far = try sample.compare(normalized: CGPoint(x: 0.5, y: 0.5), model: "Test", requestMS: 1)
        XCTAssertFalse(far.hit)
        XCTAssertFalse(far.usefulCue)
    }

    func testCueScalesWithShorterSideOnRetina() throws {
        for scale in [1, 2] {
            let page = LogoSample(png: Data(), width: 1200 * scale, height: 800 * scale,
                                  target: CGRect(x: 44 * scale, y: 24 * scale, width: 32 * scale, height: 24 * scale),
                                  lookupMS: 1, preparationMS: 100)
            let near = try page.compare(normalized: CGPoint(x: 0.0675, y: 0.045), model: "Test", requestMS: 1)
            XCTAssertFalse(near.hit)
            XCTAssertTrue(near.usefulCue)
            XCTAssertEqual(near.distanceOutsidePixels, CGFloat(5 * scale), accuracy: 0.01)
            XCTAssertEqual(near.cueMarginPixels, CGFloat(6 * scale))
            let miss = try page.compare(normalized: CGPoint(x: 83.0 / 1200, y: 0.045), model: "Test", requestMS: 1)
            XCTAssertFalse(miss.usefulCue)
        }
    }
}
