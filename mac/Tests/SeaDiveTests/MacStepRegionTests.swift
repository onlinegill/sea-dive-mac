import AppKit
import XCTest
@testable import SeaDive

final class MacStepRegionTests: XCTestCase {
    func testVisualHighlightReviewsTheSameRegionAsAClickWithoutMovingThePointer() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 128, height: 64, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 64))
        func frame() throws -> Data {
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let mark = MacStep(action: "circlePoint", id: nil, value: "250,500")
        let click = MacStep(action: "clickPoint", id: nil, value: "250,500")
        XCTAssertFalse(mark.movesPointer)
        let before = try frame()
        let region = try XCTUnwrap(mark.reviewedRegions(in: before))
        XCTAssertEqual(region, click.reviewedRegions(in: before))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 80, y: 0, width: 48, height: 64))
        XCTAssertEqual(region, try XCTUnwrap(mark.reviewedRegions(in: frame())))
        context.fill(CGRect(x: 24, y: 24, width: 16, height: 16))
        XCTAssertNotEqual(region, try XCTUnwrap(mark.reviewedRegions(in: frame())))
        XCTAssertNil(mark.reviewedRegions(in: Data()))
    }
}
