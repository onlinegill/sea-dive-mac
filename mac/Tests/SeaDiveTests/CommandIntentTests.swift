import Foundation
import XCTest
@testable import SeaDive

final class CommandIntentTests: XCTestCase {
    func testOneIntentForVoiceAndText() {
        XCTAssertEqual(DesktopIntent.parse("  Please OPEN   Calculator. "), .app("Calculator", runningOnly: false))
        XCTAssertEqual(DesktopIntent.parse("Launch Visual Studio Code.app"), .app("Visual Studio Code", runningOnly: false))
        XCTAssertEqual(DesktopIntent.parse("Switch to Safari"), .app("Safari", runningOnly: true))
        XCTAssertEqual(DesktopIntent.parse("Open my Downloads folder"), .folder(.downloads))
        for folder in DesktopIntent.Folder.allCases {
            XCTAssertEqual(DesktopIntent.parse("open " + folder.rawValue), .folder(folder))
        }
        XCTAssertEqual(DesktopIntent.parse("What window is active?"), .window)
        XCTAssertEqual(DesktopIntent.parse("cancel"), .cancel)
    }

    func testHighlightAndPressStayDistinct() {
        XCTAssertEqual(DesktopIntent.parse("Show me Search"), .locate("Search"))
        XCTAssertEqual(DesktopIntent.parse("Highlight \"Save As\""), .locate("Save As"))
        XCTAssertEqual(DesktopIntent.parse("Press Clear"), .press("Clear"))
        XCTAssertEqual(DesktopIntent.parse("Click Back!"), .press("Back"))
        XCTAssertTrue(DesktopIntent.matches("  Clear ", "clear"))
        XCTAssertFalse(DesktopIntent.matches("Clear All", "Clear"))
        XCTAssertFalse(DesktopIntent.matches("Send", "end"))
    }

    func testWallpaperPaneAndOrdinarySettingsLaunch() {
        for input in ["Open Wallpaper settings", "Open System Settings to Wallpaper",
                      "Open desktop background settings", "Please open up the wallpaper settings."] {
            XCTAssertEqual(DesktopIntent.parse(input), .wallpaperSettings, input)
        }
        XCTAssertEqual(DesktopIntent.parse("Open System Settings"), .app("System Settings", runningOnly: false))
    }

    func testWallpaperChangeWithAndWithoutSettings() {
        for input in ["Change my desktop background", "Set wallpaper", "Please set my wallpaper!"] {
            XCTAssertEqual(DesktopIntent.parse(input), .changeWallpaper(filename: nil, openSettings: false), input)
        }
        for input in ["Open up the settings and change the desktop background",
                      "Open System Settings, then change my wallpaper.",
                      "Open up the System Settings and then set the desktop background"] {
            XCTAssertEqual(DesktopIntent.parse(input), .changeWallpaper(filename: nil, openSettings: true), input)
        }
        XCTAssertEqual(DesktopIntent.parse(#"Set my wallpaper to "Sunset.jpg""#),
                       .changeWallpaper(filename: "Sunset.jpg", openSettings: false))
        XCTAssertEqual(DesktopIntent.parse("Please OPEN System Settings and change wallpaper to “Lake  Hélen.PNG”."),
                       .changeWallpaper(filename: "Lake  Hélen.PNG", openSettings: true))
        for ext in ["jpg", "JPEG", "png", "heic", "HEIF", "tif", "tiff", "webp"] {
            let filename = "Summer Sunset-2 (1).\(ext)"
            XCTAssertEqual(DesktopIntent.parse("Change the desktop background to \(filename)."),
                           .changeWallpaper(filename: filename, openSettings: false))
        }
    }

    func testWallpaperChangeRejectsPathsAndExtraActions() {
        for target in ["../Sunset.jpg", "Pictures/Sunset.jpg", "/tmp/Sunset.jpg", "~\\Sunset.jpg",
                       "file:///Sunset.jpg", "https://example.com/photo.png", ".hidden.png", ".jpg",
                       "image.pdf", "photo.jpg.app", "a\nb.jpg", "a\tb.heic", "a\u{2028}b.png",
                       #"“Sunset.jpg""#, #""""#, #"Sunset.jpg and press Send"#, "a.jpg then set wallpaper to b.jpg",
                       "a.jpg and change wallpaper to b.png", String(repeating: "x", count: 252) + ".jpg"] {
            XCTAssertNil(DesktopIntent.parse("Set my wallpaper to \(target)"), target)
            XCTAssertNil(DesktopIntent.parse("Open Settings and change the desktop background to \(target)"), target)
        }
        for command in ["Open Wallpaper settings and close Finder", "Open System Settings and change the password",
                        "Open settings and change wallpaper to", "Open wallpaper settings then click Apply"] {
            XCTAssertNil(DesktopIntent.parse(command), command)
        }
    }

    func testExplicitWebURLPreservesPathAndQuery() throws {
        for address in ["http://localhost:8080", "https://example.com/Case?x=A&y=b#section"] {
            let target = try XCTUnwrap(URL(string: address))
            XCTAssertEqual(DesktopIntent.parse("Open " + address), .website(target))
        }
    }

    func testTypeTextPreservesLiteralContents() {
        XCTAssertEqual(DesktopIntent.parse(#"Type "Hello" into "Notes""#), .type("Hello", into: "Notes"))
        XCTAssertEqual(DesktopIntent.parse(#"Please TYPE “  hello  🌊!  ” INTO “Work Notes”."#),
                       .type("  hello  🌊!  ", into: "Work Notes"))
        XCTAssertEqual(DesktopIntent.parse(#"Type "Open Mail and press Send" into "Notes""#),
                       .type("Open Mail and press Send", into: "Notes"))
        for input in [#"Type "" into "Notes""#, #"Type "   " into "Notes""#, #"Type "Hello" into """#,
                      #"Type Hello into "Notes""#, #"Type "Hello" into Notes"#,
                      #"Type "Hello" into "Notes" and click Send"#, #"Type "Hello” into "Notes""#,
                      #"Open Mail and type "Hello" into "Notes""#, "Type \"A\nB\" into \"Notes\""] {
            XCTAssertNil(DesktopIntent.parse(input), input)
        }
    }

    func testScreenNotesFromTextAndSpeech() {
        XCTAssertEqual(DesktopIntent.parse(#"Write "Check the build" on screen"#), .screenNote("Check the build"))
        XCTAssertEqual(DesktopIntent.parse("Show “Back in 5” on the screen"), .screenNote("Back in 5"))
        XCTAssertEqual(DesktopIntent.parse("Write Hello world on the screen"), .screenNote("Hello world"))
        XCTAssertEqual(DesktopIntent.parse("Please WRITE Hello, world! on top of the screen."),
                       .screenNote("Hello, world!"))
        XCTAssertEqual(DesktopIntent.parse("Show Back in 5, on my screen."), .screenNote("Back in 5"))
        XCTAssertEqual(DesktopIntent.parse("Overlay: Lunch at 1"), .screenNote("Lunch at 1"))
        XCTAssertEqual(DesktopIntent.parse("Overlay: “  Check  build #42!  ”."), .screenNote("  Check  build #42!  "))
        XCTAssertEqual(DesktopIntent.parse(#"Write "Open Mail and press Send" on screen"#),
                       .screenNote("Open Mail and press Send"))
        XCTAssertEqual(DesktopIntent.parse("Show me Search on screen"), .locate("Search on screen"))
        XCTAssertEqual(DesktopIntent.parse(#"Type "Clear overlay" into "Notes""#), .type("Clear overlay", into: "Notes"))
    }

    func testClearOnlyTheNamedScreenNote() {
        for input in ["Clear overlay", "Hide screen note", "Remove the overlay", "Please clear my screen note!"] {
            XCTAssertEqual(DesktopIntent.parse(input), .clearScreenNote, input)
        }
        XCTAssertEqual(DesktopIntent.parse("Overlay: Clear overlay"), .screenNote("Clear overlay"))
        for input in ["clear", "Clear screen", "Clear all notes", "Hide Notes", "Remove my notes",
                      "Clear overlay and press Send", "Hide screen note then open Mail"] {
            XCTAssertNil(DesktopIntent.parse(input), input)
        }
    }

    func testColorsAreScopedToScreenNotes() {
        XCTAssertEqual(DesktopIntent.parse("Make the overlay text amber"), .screenNoteColor(.amber))
        XCTAssertEqual(DesktopIntent.parse("Change the overlay text color to mint"), .screenNoteColor(.mint))
        XCTAssertEqual(DesktopIntent.parse("Make the note blue"), .screenNoteColor(.blue))
        XCTAssertEqual(DesktopIntent.parse("Please set my screen note colour to PINK!"), .screenNoteColor(.pink))
        XCTAssertEqual(DesktopIntent.parse("Make the overlay white."), .screenNoteColor(.white))
        for command in ["Make the text blue", "Make the desktop pink", "Change the wallpaper to white",
                        "Make the overlay red", "Set the note to #ff0000", "Make the note blue and click Send",
                        "Overlay: Lunch at 1 and make the note pink"] {
            XCTAssertNil(DesktopIntent.parse(command), command)
        }
    }

    func testScreenNoteLimitsAndMixedCommands() {
        let full = String(repeating: "🌊", count: 140)
        XCTAssertEqual(DesktopIntent.parse("Overlay: \(full)"), .screenNote(full))
        for input in ["Overlay:", "Overlay: \(full)!", "Write “\(full)!” on screen",
                      #"Write "" on screen"#, "Show “   ” on screen", #"Write "oops” on screen"#,
                      "Overlay: first\nsecond", "Write “first\u{2028}second” on screen",
                      #"Write "Hello" into "Notes" on screen"#, #"Type "Hello" on screen"#,
                      "Write Hello into Notes on screen", "Show hello on screen and click Submit",
                      "Write Hello then press Send on screen", "Overlay: Hello and open Mail",
                      #"Overlay: "Hello" and type "Test" into "Notes""#] {
            XCTAssertNil(DesktopIntent.parse(input), input)
        }
    }

    func testSafariGitHubLogoScreenshot() {
        let commands = [
            "Open Safari and go to GitHub and circle the GitHub logo and take a screenshot of it",
            "Please open Safari, go to Git Hub, circle the Git Hub logo, and take a screen shot of it.",
            "Open Safari, go to https://github.com/, circle the logo, and take a screenshot.",
            "Launch Safari. Visit github.com. Circle its logo. Take a screenshot.",
            "OPEN SAFARI, THEN GO TO GITHUB, CIRCLE THE LOGO AND THEN TAKE A SCREENSHOT!"
        ]
        for command in commands {
            XCTAssertEqual(DesktopIntent.parse(command), .githubLogoScreenshot, command)
        }
        XCTAssertEqual(DesktopIntent.parse("Open Safari"), .app("Safari", runningOnly: false))
        XCTAssertEqual(DesktopIntent.parse("Open Safari Technology Preview"),
                       .app("Safari Technology Preview", runningOnly: false))
    }

    func testSafariScreenshotRejectsChangedTargetsAndExtraActions() {
        let commands = [
            "Open Safari and go to GitHub and circle the logo",
            "Open Safari and go to GitHub and take a screenshot",
            "Open Safari, go to https://github.com/example, circle the logo, take a screenshot",
            "Open Safari, go to GitHub.com.example, circle the logo, take a screenshot",
            "Open Safari, go to GitHub, circle Sign In, take a screenshot",
            "Open Safari and go to GitHub and circle the logo and take a screenshot of Mail",
            "Open Safari, go to GitHub, circle the logo, take a screenshot and email it",
            "Open Safari, go to GitHub, click Sign In, circle the logo, take a screenshot",
            "Open Chrome and go to GitHub and circle the logo and take a screenshot"
        ]
        for command in commands { XCTAssertNil(DesktopIntent.parse(command), command) }
    }

    func testUnsupportedTargetsAndChainedCommands() {
        let inputs = ["", "open", "Press", "Click \"\"", "run ls", "type hello", "Open /tmp/Test.app",
                      "Open ../Downloads", "Open file:///etc/hosts", "Open javascript:alert(1)",
                      "Open ftp://example.com", "Open https://user@example.com", "Open https://",
                      "Open https://example.com then press OK", "Open Safari; echo test",
                      "Open Safari\npress OK", "Please press OK then click Buy", "Open Mail and press Send",
                      "The next step is to press Send", "Open " + String(repeating: "x", count: 2049)]
        for input in inputs { XCTAssertNil(DesktopIntent.parse(input), input) }
    }
}
