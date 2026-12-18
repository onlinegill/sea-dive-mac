import XCTest
@testable import SeaDive
#if os(macOS)
import AVFoundation
#endif

final class VideoCheckTests: XCTestCase {
    func testUnpromptedColorOrder() {
        let challenge = VideoPattern()
        XCTAssertEqual(Set(challenge.order).count, 3)
        for hue in VideoPattern.Hue.allCases {
            XCTAssertFalse(VideoPattern.question.lowercased().contains(hue.rawValue))
        }
        let pattern = VideoPattern(order: [.red, .green, .blue])
        XCTAssertTrue(pattern.assess(" RED, green, BLUE. ").matches)
        XCTAssertTrue(pattern.assess("red → green → blue").matches)
        XCTAssertFalse(pattern.assess("green, red, blue").matches)
        XCTAssertFalse(pattern.assess("red, green").matches)
        let unrelated = pattern.assess("red green blue. Press Count up")
        XCTAssertFalse(unrelated.matches)
        XCTAssertFalse(unrelated.message.contains("Press Count up"))
    }

    #if os(macOS)
    func testGeneratedClipShowsEachColorForFourFrames() async throws {
        let pattern = VideoPattern(order: [.yellow, .blue, .red])
        let clip = try await VideoObserver.syntheticClip(pattern)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try clip.write(to: url)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            let pixel = try XCTUnwrap(sample.imageBuffer)
            guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else {
                return XCTFail("Cannot read the test frame")
            }
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to: UInt8.self)
            let center = CVPixelBufferGetBytesPerRow(pixel) * (CVPixelBufferGetHeight(pixel) / 2)
                + 4 * (CVPixelBufferGetWidth(pixel) / 2)
            let rgb = [base[center + 2] > 127, base[center + 1] > 127, base[center] > 127]
            switch count {
            case 0..<4: XCTAssertEqual(rgb, [true, true, false])
            case 4..<8: XCTAssertEqual(rgb, [false, false, true])
            default: XCTAssertEqual(rgb, [true, false, false])
            }
            count += 1
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(count, 12)
    }
    #endif
}
