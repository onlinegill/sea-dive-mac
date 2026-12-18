#if os(macOS) && DEBUG
import AppKit
import XCTest
@testable import SeaDive

@MainActor
final class GitHubCommandTests: XCTestCase {
    private let phrase = "Open Safari and go to GitHub and circle the GitHub logo and take a screenshot of it"
    private let fixture = """
        <!doctype html><html><body class="logged-out" style="margin:0;background:#10131a">
        <header style="padding:32px"><a href="/" aria-label="Homepage">
        <svg class="octicon octicon-mark-github" width="32" height="32" viewBox="0 0 32 32">
        <rect x="5" y="5" width="22" height="22" fill="white"/></svg></a></header>
        <main style="color:white;margin:32px;font:32px system-ui"><h1>Offline test page</h1></main></body></html>
        """

    private func waitForResult(_ center: CommandCenter, seconds: Int = 5) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while center.result == "Checking…", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        if center.result == "Checking…" {
            center.cancel()
            XCTFail("Timed out waiting for the command to complete.")
        }
    }

    func testReadOnlyModesAndCancellationPreventCapture() async throws {
        var calls = 0
        let fake = GitHubLogoCommand(directory: FileManager.default.temporaryDirectory) {
            calls += 1
            throw CommandProblem("Unexpected screenshot")
        }
        let center = CommandCenter(observeWorkspace: false, githubCommand: fake)
        for mode in [CommandCenter.Mode.watch, .guide] {
            center.mode = mode
            center.submit(phrase)
            try await waitForResult(center)
            XCTAssertTrue(center.result.contains("Use Act"))
            XCTAssertNil(center.screenshot)
        }
        center.mode = .act
        center.submit(phrase)
        center.cancel()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(calls, 0)
        XCTAssertNil(center.screenshot)
    }

    func testInvalidPNGIsNeverSaved() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fake = GitHubLogoCommand(directory: folder) { .init(png: Data([0, 1]), source: "test") }
        let center = CommandCenter(observeWorkspace: false, githubCommand: fake)
        center.mode = .act
        center.submit(phrase)
        try await waitForResult(center)
        XCTAssertTrue(center.result.contains("incomplete"))
        XCTAssertNil(center.screenshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testMissingMarkFailsWithoutGuessing() async throws {
        _ = NSApplication.shared
        do {
            _ = try await GitHubSnapshot.renderFixture("<body class='logged-out'><header>No logo</header><main><h1>Home</h1></main></body>")
            XCTFail("A generic header must not produce a logo screenshot.")
        } catch is CommandProblem { }
    }

    /// Normal CI runs a local fixture. Only test-command.sh supplies a live mode.
    func testSubmittedCommand() async throws {
        _ = NSApplication.shared
        let env = ProcessInfo.processInfo.environment
        let input = env["SEA_DIVE_TEST_COMMAND"] ?? phrase
        let mode = env["SEA_DIVE_TEST_MODE"] ?? "fixture"
        guard DesktopIntent.parse(input) == .githubLogoScreenshot else {
            return XCTFail("Expected a complete GitHub screenshot request. No other command is executed.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let html = fixture
        let cue = SafariLogoCue()
        defer { cue.hide() }
        let action = GitHubLogoCommand(directory: folder) {
            switch mode {
            case "fixture":
                return .init(png: try await GitHubSnapshot.renderFixture(html), source: "offline fixture")
            case "safari":
                let desktop = try GitHubLogoCommand.live(cue: cue, savingIn: folder)
                let result = try await desktop.capture()
                print("Safari accepted github.com. Temporary Safari overlay shown: \(cue.didPresent).")
                return result
            case "live":
                if let png = try await Self.isolatedSafari(in: folder) {
                    return .init(png: png, source: "Safari automation window")
                }
                print("Safari automation unavailable. Using an isolated, signed-out WebKit page.")
                return .init(png: try await GitHubSnapshot.render(), source: "public GitHub page in WebKit")
            case "webkit":
                return .init(png: try await GitHubSnapshot.render(), source: "public GitHub page in WebKit")
            default:
                throw CommandProblem("Unknown test mode.")
            }
        }
        let center = CommandCenter(observeWorkspace: false, githubCommand: action)
        center.mode = .act
        center.submit(input)
        try await waitForResult(center, seconds: mode == "fixture" ? 10 : 100)
        let file = try XCTUnwrap(center.screenshot, center.result)
        let png = try Data(contentsOf: file)
        let image = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertGreaterThan(image.pixelsWide, 320)
        XCTAssertGreaterThan(image.pixelsHigh, 48)
        if mode == "fixture" { XCTAssertGreaterThan(image.pixelsHigh, 240) }
        XCTAssertTrue(center.result.contains("logo circled"))
        // Check the ring in the saved file, independently of the browser's DOM.
        let scale = max(1, image.pixelsWide / 1440)
        var mint = 0
        for y in stride(from: 0, to: min(image.pixelsHigh, 160 * scale), by: scale) {
            for x in stride(from: 0, to: image.pixelsWide, by: scale) {
                guard let col = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if col.greenComponent > 0.82, col.blueComponent > 0.60, col.redComponent < 0.55 { mint += 1 }
            }
        }
        guard mint > 120 else { return XCTFail("No visible mint ring in the header") }
        print("Command result: \(center.result) \(image.pixelsWide)×\(image.pixelsHigh)")
        if let path = env["SEA_DIVE_TEST_OUTPUT"], !path.isEmpty {
            let destination = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try png.write(to: destination.appendingPathComponent("GitHub.png"), options: .atomic)
            try center.result.write(to: destination.appendingPathComponent("Source.txt"), atomically: true, encoding: .utf8)
        }
    }

    private nonisolated static func isolatedSafari(in folder: URL) async throws -> Data? {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/SafariScreenshot.py")
        let png = folder.appendingPathComponent("Safari.png")
        let driver = Process()
        driver.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        driver.arguments = [script.path, png.path]
        driver.standardInput = FileHandle.nullDevice
        do { try driver.run() } catch { return nil }
        driver.waitUntilExit()
        try Task.checkCancellation()
        guard driver.terminationStatus == 0 else { return nil }
        return try Data(contentsOf: png)
    }
}
#endif
