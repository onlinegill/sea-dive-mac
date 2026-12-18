#if os(macOS) && DEBUG
import AppKit
import XCTest
@testable import SeaDive

@MainActor
final class GitHubBenchmarkTests: XCTestCase {
    func testUnmarkedViewportAndPixelCoordinates() async throws {
        _ = NSApplication.shared
        // Intentionally off-centre. The header itself is black with a simple white fixture icon.
        let html = """
            <!doctype html><style>@media (max-height: 300px) { header { display: none; } }</style>
            <body class="logged-out" style="margin:0;background:black">
            <header style="padding:30px 0 20px 250px">
            <a href="/" aria-label="Homepage"><svg style="display:block" width="32" height="32"
               class="octicon-mark-github"><rect x="5" y="5" width="22" height="22" fill="white"/></svg></a>
            </header><main><h1>Fixture</h1></main>
            """
        let sample = try await GitHubSnapshot.measureForTest(width: 980, height: 800, fixture: html)
        try verifyUnmarkedSample(sample, expectedHeight: 800)
        // The CSS hides the header in shorter windows. The same viewport must be laid out for both shots.
        let header = try await GitHubSnapshot.measureForTest(width: 980, height: 800, fixture: html,
                                                            headerOnly: true)
        try verifyUnmarkedSample(header, expectedHeight: 200)
        XCTAssertEqual(header.width, sample.width)
        XCTAssertEqual(header.target, sample.target)
    }

    private func verifyUnmarkedSample(_ sample: LogoSample, expectedHeight: CGFloat) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: sample.png))
        let scale = CGFloat(bitmap.pixelsWide) / 980
        XCTAssertEqual(sample.width, bitmap.pixelsWide)
        XCTAssertEqual(sample.height, bitmap.pixelsHigh)
        XCTAssertEqual(CGFloat(sample.height), expectedHeight * scale, accuracy: 1)
        XCTAssertEqual(sample.target, CGRect(x: 250 * scale, y: 30 * scale, width: 32 * scale, height: 32 * scale))
        XCTAssertGreaterThan(sample.lookupMS, 0)
        XCTAssertGreaterThan(sample.preparationMS, 0)
        let center = try XCTUnwrap(bitmap.colorAt(x: Int(266 * scale), y: Int(46 * scale))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(center.redComponent, 0.95)
        // A 32-point marked logo would have a mint border 23–25 points from its centre.
        for x in 287...295 {
            let color = try XCTUnwrap(bitmap.colorAt(x: Int(CGFloat(x) * scale), y: Int(46 * scale))?.usingColorSpace(.sRGB))
            XCTAssertLessThan(color.greenComponent, 0.05)
        }
    }

    func testHeaderDoesNotMoveOrExpandToFitTheLogo() async throws {
        _ = NSApplication.shared
        let html = """
            <!doctype html><body class="logged-out" style="margin:0">
            <header style="padding:150px 0 0 40px"><a href="/">
            <svg style="display:block" width="64" height="64" class="octicon-mark-github">
            <circle cx="32" cy="32" r="24"/></svg></a></header></body>
            """
        do {
            _ = try await GitHubSnapshot.measureForTest(width: 980, height: 800, fixture: html, headerOnly: true)
            XCTFail("The mark extends 14 points below the fixed screenshot.")
        } catch let error as CommandProblem {
            XCTAssertTrue(error.localizedDescription.contains("outside the header"))
        }
    }

    func testExportPublicBenchmark() async throws {
        guard let path = ProcessInfo.processInfo.environment["SEA_DIVE_BENCH_DIR"], !path.isEmpty else {
            throw XCTSkip("Set SEA_DIVE_BENCH_DIR to benchmark the public GitHub page.")
        }
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (suffix, width, height) in [("", 1440, 930), ("2", 980, 800), ("3", 1280, 800)] {
            let sample = try await GitHubSnapshot.measureForTest(width: width, height: height)
            let box = sample.target
            let fields: [String: Any] = [
                "width": sample.width, "height": sample.height, "x": Double(box.minX), "y": Double(box.minY),
                "w": Double(box.width), "h": Double(box.height),
                "lookupMS": sample.lookupMS, "preparationMS": sample.preparationMS
            ]
            let json = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .prettyPrinted])
            try sample.png.write(to: folder.appendingPathComponent("Input\(suffix).png"), options: .atomic)
            try json.write(to: folder.appendingPathComponent("Match\(suffix).json"), options: .atomic)
            print("Public GitHub \(sample.width)×\(sample.height), DOM lookup \(sample.lookupMS) ms, preparation \(sample.preparationMS) ms.")
        }
    }
}
#endif
