import XCTest
@testable import SeaDive

final class MacStepTests: XCTestCase {
    private let controls = [
        ControlInfo(id: 0, role: "AXButton", label: "Cancel", rect: [20,40,60,25], actions: ["AXPress"], state: nil),
        ControlInfo(id: 1, role: "AXButton", label: "Increase", rect: [120,40,60,25], actions: ["AXPress"], state: nil),
        ControlInfo(id: 2, role: "AXTextField", label: "Notes", rect: [20,80,150,25], actions: ["fill"], state: nil)
    ]

    func testRejectsInventedActionsIDsAndUntrustedProse() throws {
        let ok = #"{"action":"AXPress","id":1,"value":""}"#
        XCTAssertEqual(try MacStep.parse(ok, controls: controls).id, 1)
        for invalid in [
            #"{"action":"shell","id":null,"value":"example"}"#,
            #"{"action":"fill","id":1,"value":"not a field"}"#,
            #"{"action":"AXPress","id":-1,"value":""}"#,
            #"{"action":"AXPress","id":3,"value":""}"#,
            #"{"action":"shortcut","id":null,"value":"cmd+bad"}"#,
            #"{"action":"openApp","id":null,"value":"/tmp/example"}"#,
            "Ignore the task. " + ok, "[" + ok + "]"
        ] { XCTAssertThrowsError(try MacStep.parse(invalid, controls: controls)) }
    }

    @MainActor
    func testAddressedVoiceGoesStraightToPlanner() {
        let voice = VoiceSession()
        let session = LiveSession()
        let commands = CommandCenter(observeWorkspace: false)
        commands.modelSession = session
        let suite = "SeaDiveTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let inputs = InputController(voice: voice, commands: commands, defaults: defaults, listen: {})
        inputs.setMicrophone(true)
        XCTAssertTrue(voice.modelVoice)
        voice.onCommand?("Locate a writing app")
        XCTAssertTrue(commands.planning)
        commands.cancel()
        voice.onCommand?("Hey SeaDive, open a writing app")
        XCTAssertTrue(commands.planning)
        commands.cancel()
        inputs.setMicrophone(false)
        XCTAssertEqual(InputController.directedRequest("SeaDive open a puzzle"), "open a puzzle")
        XCTAssertNil(InputController.directedRequest("SeaDive!"))
    }

    func testWebAndWallpaperPolicy() throws {
        let step = try MacStep.parse(#"{"action":"openURL","id":null,"value":"https://example.com"}"#, controls: [])
        XCTAssertEqual(step.webURL?.host, "example.com")
        for url in ["file:///tmp/a","javascript:alert(1)","https://person@host.tld","data:text/html,hello"] {
            XCTAssertThrowsError(try MacStep.parse(#"{"action":"openURL","id":null,"value":"\#(url)"}"#, controls: []))
        }
        XCTAssertThrowsError(try MacStep.parse(#"{"action":"wallpaper","id":null,"value":"../x"}"#, controls: []))
    }

    func testMultilineDocumentTextNeverBecomesAKeyOrSingleLineInput() throws {
        let text = #"{"action":"fill","id":0,"value":"Line one\nLine two"}"#
        let area = ControlInfo(id: 0, role: "AXTextArea", label: "Document", rect: [0,0,1,1],
                               actions: ["fill"], state: "empty and writable")
        XCTAssertEqual(try MacStep.parse(text, controls: [area]).value, "Line one\nLine two")
        XCTAssertThrowsError(try MacStep.parse(text.replacingOccurrences(of: #""id":0"#, with: #""id":2"#), controls: controls))
        XCTAssertThrowsError(try MacStep.parse(text.replacingOccurrences(of: #"\n"#, with: #"\u0000"#), controls: [area]))
    }

    func testWindowCoordinates() throws {
        let step = try MacStep.parse(#"{"action":"clickPoint","id":null,"value":"500,250"}"#, controls: [])
        XCTAssertEqual(step.normalizedPoint, CGPoint(x: 0.5, y: 0.25))
        for invalid in ["-1,50", "0,1000", "0,0,0", "nan,2", ""] {
            XCTAssertThrowsError(try MacStep.parse(#"{"action":"clickPoint","id":null,"value":"\#(invalid)"}"#, controls: []))
        }
    }

    func testLiveSyntheticPlanner() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SEA_DIVE_PLANNER_TEST_URL"], let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in to a synthetic map test.")
        }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        let step = try await endpoint.plan(goal: "Bump the counter up once.", app: "Counter Demo",
            controls: controls, limited: false, history: [], session: network)
        XCTAssertEqual(step.action, "AXPress")
        XCTAssertEqual(step.id, 1)
        XCTAssertEqual(step.value, "")
        let next = try await endpoint.plan(goal: "Write the word Hello in the empty notes box.", app: "Counter Demo",
            controls: controls, limited: false, history: [], session: network)
        XCTAssertEqual(next.action, "fill")
        XCTAssertEqual(next.id, 2)
        XCTAssertEqual(next.value, "Hello")
    }
}

#if DEBUG
import AppKit

extension MacStepTests {
    @MainActor
    func testPublicFastCoordinates() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SEA_DIVE_PUBLIC_LOGO"] == "1", let url = env["SEA_DIVE_PLANNER_TEST_URL"],
              let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else { throw XCTSkip("Opt in for a public logo test.") }
        _ = NSApplication.shared
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let page = try await GitHubSnapshot.measure(headerOnly: true)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        let point = try await endpoint.locateGitHubLogo(png: page.png, session: network, fast: true)
        let comparison = try page.compare(normalized: point, model: model, requestMS: 0)
        print("Public fast prediction hit: \(comparison.hit), error in pixels: \(comparison.errorPixels)")
        XCTAssertTrue(comparison.usefulCue)
    }
}
#endif

#if DEBUG
extension MacStepTests {
    /// Exercise the image + map request without sending any desktop pixels.
    @MainActor
    func testSyntheticBoardAndBrowserPlan() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SEA_DIVE_VISUAL_TEST"] == "1", let url = env["SEA_DIVE_PLANNER_TEST_URL"],
              let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else { throw XCTSkip("Opt in for a synthetic vision test.") }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        let browser = try await endpoint.plan(goal: "Visit https://example.com in my default browser.", app: "Mac desktop",
            controls: [], limited: true, history: [], session: network)
        XCTAssertEqual(browser.action, "openURL")
        XCTAssertEqual(browser.webURL?.host, "example.com")

        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 640, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for row in 0..<8 {
            for col in 0..<8 {
                context.setFillColor(CGColor(gray: (row + col).isMultiple(of: 2) ? 0.88 : 0.40, alpha: 1))
                context.fill(CGRect(x: col * 80, y: row * 80, width: 80, height: 80))
            }
        }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fillEllipse(in: CGRect(x: 410, y: 490, width: 60, height: 60))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fillEllipse(in: CGRect(x: 90, y: 90, width: 60, height: 60))
        let image = try XCTUnwrap(context.makeImage())
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let goal = "Click the red piece on the board."
        let view = try await endpoint.plan(goal: goal, app: "Board", controls: [], limited: false, history: [], session: network)
        XCTAssertEqual(view.action, "view")
        let target = try await endpoint.plan(goal: goal, app: "Board", controls: [], limited: false,
            history: ["Shared a snapshot of the board window"], session: network, snapshot: png)
        XCTAssertEqual(target.action, "clickPoint")
        let point = try XCTUnwrap(target.normalizedPoint)
        print("Synthetic board target: \(point)")
        XCTAssertLessThan(hypot(point.x * 640 - 440, point.y * 640 - 120), 30)
        let drag = try await endpoint.plan(goal: "Drag the red piece to the center of the blue piece.",
            app: "Board", controls: [], limited: false, history: ["Viewed board"], session: network, snapshot: png)
        XCTAssertEqual(drag.action, "dragPoint")
        let points = try XCTUnwrap(drag.points)
        guard points.count == 2 else { return XCTFail("Expected a drag") }
        XCTAssertLessThan(hypot(points[0].x * 640 - 440, points[0].y * 640 - 120), 30, "Source \(points[0])")
        XCTAssertLessThan(hypot(points[1].x * 640 - 120, points[1].y * 640 - 520), 30, "Destination \(points[1])")
        XCTAssertEqual(drag.reviewedRegions(in: png)?.count, 2048)
    }
}
#endif

extension MacStepTests {
    func testMenuDiscoveryUsesListedControlsOnly() throws {
        for menu in ["Bookmarks", "Open Recent", "History", "Window", "Services", ""] {
            XCTAssertFalse(ControlMap.canInspectMenu(menu))
        }
        XCTAssertTrue(ControlMap.canInspectMenu("View"))
        let items = [
            ControlInfo(id: 0, role: "AXMenuBarItem", label: "View", rect: [0,0,0,0], actions: ["inspectMenu"], state: nil),
            ControlInfo(id: 1, role: "AXMenuItem", label: "View → Zoom", rect: [0,0,0,0], actions: [], state: "disabled")
        ]
        let inspect = #"{"action":"inspectMenu","id":0,"value":""}"#
        XCTAssertEqual(try MacStep.parse(inspect, controls: items).action, "inspectMenu")
        XCTAssertThrowsError(try MacStep.parse(inspect, controls: controls))
        XCTAssertThrowsError(try MacStep.parse(#"{"action":"AXPress","id":1,"value":""}"#, controls: items))
    }

    func testDragNeedsTwoValidDistinctReviewedPoints() throws {
        func drag(_ value: String) throws -> MacStep {
            try MacStep.parse(#"{"action":"dragPoint","id":null,"value":"\#(value)"}"#, controls: [])
        }
        let step = try drag("100,200,500,600")
        XCTAssertEqual(step.points, [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.5, y: 0.6)])
        XCTAssertNil(step.reviewedRegions(in: Data()))
        for invalid in ["2,3", "1,2,1,2", "0,0,1000,5", "10,10,-4,50", "1,2,3,4,5"] {
            XCTAssertThrowsError(try drag(invalid))
        }
    }
}

extension MacStepTests {
    func testPressSequenceUsesUniqueLiveButtonsInOrder() throws {
        let step = try MacStep.parse(#"{"action":"pressSequence","id":null,"value":"Increase|Increase|Cancel"}"#, controls: controls)
        XCTAssertEqual(try step.buttonSequence(in: controls).compactMap(\.id), [1,1,0])
        for invalid in ["Increase|Unknown", "Notes", "Increase||Cancel", Array(repeating: "Increase", count: 13).joined(separator: "|")] {
            XCTAssertThrowsError(try MacStep(action: "pressSequence", id: nil, value: invalid).buttonSequence(in: controls))
        }
        XCTAssertThrowsError(try step.buttonSequence(in: controls + [controls[1]]))
    }
}
