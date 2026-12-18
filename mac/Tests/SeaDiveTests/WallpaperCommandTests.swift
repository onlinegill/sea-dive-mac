#if os(macOS)
import AppKit
import XCTest
@testable import SeaDive

@MainActor
final class WallpaperCommandTests: XCTestCase {
    // Exercise the real command and decoder with local test files. No Settings or wallpaper changes.
    private let phrase = "Open up the settings and change the desktop background"
    private var events: [String] = []
    private var screen = WallpaperCommand.Display(id: 7, name: "Fixture", size: CGSize(width: 1280, height: 800))

    private func picture() throws -> URL {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Lake.png")
        let image = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(WallpaperFixture.image().tiffRepresentation)))
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: file)
        return file.resolvingSymlinksInPath()
    }

    private func stub(_ file: URL?, verified: Bool = true,
                      approval: @escaping @MainActor () -> Bool = { true }) -> WallpaperCommand {
        WallpaperCommand(openSettings: { self.events.append("settings") }, pictures: {
            self.events.append("pictures")
            return try XCTUnwrap(file?.deletingLastPathComponent())
        }, choose: {
            self.events.append("picker")
            return file
        }, display: { self.screen }, review: { image, filename, target in
            self.events.append("review")
            XCTAssertGreaterThan(image.size.width, 0)
            XCTAssertEqual(filename, "Lake.png")
            XCTAssertEqual(target, self.screen)
            return approval()
        }, apply: { url, target in
            self.events.append("write")
            XCTAssertEqual(url, file)
            XCTAssertEqual(target, self.screen)
            return verified
        })
    }

    private func submit(_ phrase: String, to center: CommandCenter) async throws {
        center.submit(phrase)
        let limit = ContinuousClock.now + .seconds(5)
        while center.result == "Checking…", ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotEqual(center.result, "Checking…")
    }

    func testSettingsLinkHasAnInstalledHandler() async throws {
        let url = WallpaperCommand.settingsURL
        XCTAssertEqual(url.absoluteString, "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")
        XCTAssertNotNil(NSWorkspace.shared.urlForApplication(toOpen: url))
    }

    func testSpokenSettingsDestinations() async {
        for phrase in [
            "open up my wallpaper settings", "Can you please open my Wallpaper Settings?",
            "Could you open up the wallpaper settings for me, please?",
            "Go to desktop background settings.", "Take me to my wall paper settings!",
            "Please, open up my wallpaper settings.", "Open System Settings to my wallpaper",
            "Open my desktop background settings in System Settings",
            "  OPEN   UP   MY   WALLPAPER   SETTINGS.  "
        ] {
            XCTAssertEqual(DesktopIntent.parse(phrase), .wallpaperSettings, phrase)
        }
        XCTAssertEqual(DesktopIntent.parse("Open up Calculator"), .app("Calculator", runningOnly: false))
        XCTAssertEqual(DesktopIntent.parse("Open up my Downloads folder"), .folder(.downloads))
        XCTAssertEqual(DesktopIntent.parse("Open up System Settings"), .app("System Settings", runningOnly: false))
        for phrase in [
            "Open up my wallpaper settings and delete a file",
            "Open my desktop background settings, then press Apply",
            "Go to my wallpaper settings and change my wallpaper",
            "Open up my system settings to wallpaper and launch Safari",
            "Can you please open my wallpaper settings and click OK?",
            "Don't open up my wallpaper settings"
        ] {
            XCTAssertNil(DesktopIntent.parse(phrase), phrase)
        }
    }

    func testOpenMyWallpaperSettingsOnlyNavigatesOnceInAct() async throws {
        let center = CommandCenter(observeWorkspace: false, wallpaper: stub(nil))
        for mode in [CommandCenter.Mode.watch, .guide, .act] {
            center.mode = mode
            try await submit("Open up my wallpaper settings.", to: center)
            XCTAssertEqual(events, mode == .act ? ["settings"] : [], mode.rawValue)
        }
    }

    func testTypedSettingsAndWallpaperCommands() async throws {
        let center = CommandCenter(observeWorkspace: false, wallpaper: stub(try picture()))
        for mode in [CommandCenter.Mode.guide, .watch] {
            center.mode = mode
            try await submit("Open Wallpaper settings", to: center)
            try await submit(phrase, to: center)
            XCTAssertTrue(center.result.contains("Use Act"))
            XCTAssertTrue(events.isEmpty)
        }
        center.mode = .act
        try await submit("Open Wallpaper settings", to: center)
        XCTAssertEqual(events, ["settings"])
        events = []
        try await submit(phrase, to: center)
        XCTAssertEqual(events, ["settings", "picker", "review", "write"])
        XCTAssertTrue(center.result.contains("Lake.png"), center.result)
        events = []
        try await submit("Set my wallpaper to “Lake.png”", to: center)
        XCTAssertEqual(events, ["pictures", "review", "write"])
    }

    func testPickerAndReviewCancellation() async throws {
        let _ = try await stub(nil).change(filename: nil, openingSettings: false)
        XCTAssertEqual(events, ["picker"])
        events = []
        let command = stub(try picture()) { false }
        let result = try await command.change(filename: nil, openingSettings: false)
        XCTAssertEqual(events, ["picker", "review"])
        XCTAssertTrue(result.contains("unchanged"))
    }

    func testStopDuringReviewOverridesApproval() async throws {
        let command = stub(try picture()) {
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        do {
            _ = try await Task { try await command.change(filename: nil, openingSettings: false) }.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(events, ["picker", "review"])
    }

    func testChangedDisplayOrFileAndMalformedImageBlockWrite() async throws {
        let file = try picture()
        let changed = stub(file) {
            self.screen = .init(id: 8, name: "Fixture", size: self.screen.size)
            return true
        }
        let replaced = stub(file) {
            do { try Data("replaced".utf8).write(to: file, options: .atomic) }
            catch { XCTFail("Failed to replace fixture") }
            return true
        }
        for command in [changed, replaced, stub(file)] {
            do {
                _ = try await command.change(filename: nil, openingSettings: false)
                XCTFail("Expected the command to stop before writing")
            } catch is CommandProblem {}
        }
        XCTAssertEqual(events, ["picker", "review", "picker", "review", "picker"])
    }

    func testNoFalseSuccessForUnconfirmedReadback() async throws {
        let message = try await stub(try picture(), verified: false).change(filename: nil, openingSettings: false)
        XCTAssertTrue(message.contains("couldn’t be verified"))
        XCTAssertEqual(events, ["picker", "review", "write"])
    }
}
#endif
