#if os(macOS) && DEBUG
import AppKit
import ApplicationServices
import XCTest
@testable import SeaDive

/// The model only sees the labels below. Every proposed action is confined
/// to these offscreen controls, even when the opt-in live endpoint is used.
@MainActor
private final class PracticeBoard: NSObject {
    let play = NSButton(title: "Play", target: nil, action: nil)
    let move = NSButton(title: "Make move", target: nil, action: nil)
    let finish = NSButton(title: "Finish", target: nil, action: nil)
    let status = NSTextField(labelWithString: "Ready to play")
    let count = NSTextField(labelWithString: "Moves made 0")
    private(set) var launches = 0
    private(set) var moves = 0
    private(set) var pressed: [String] = []
    var allowPlay = true
    var moveControlWillChange = false
    private(set) var controlChanged = false
    var showsSetup = false
    var requiresPassword = false
    enum Delivery { case normal, rejectFirstMethod, lostAcknowledgement, noVisibleChange }
    var delivery = Delivery.normal
    private(set) var playAttempts = 0
    private(set) var playMethods = [String]()
    private var setupPage = 0
    private let proceed = NSButton(title: "Continue", target: nil, action: nil)

    override init() {
        super.init()
        for button in [play, move, finish, proceed] {
            button.target = self
            button.action = #selector(tap(_:))
        }
        move.isEnabled = false
        finish.isEnabled = false
    }

    @objc private func tap(_ sender: NSButton) {
        pressed.append(sender.title)
        if sender === play {
            play.isEnabled = false
            if showsSetup { setupPage = 1; return }
            startGame()
        } else if sender === proceed {
            if setupPage == 1 { setupPage = 2; return }
            setupPage = 0
            startGame()
        } else if sender === move {
            moves += 1
            count.stringValue = "Moves made \(moves)"
        } else {
            move.isEnabled = false
            finish.isEnabled = false
            status.stringValue = "Game finished"
        }
    }

    private func startGame() {
        move.isEnabled = true
        finish.isEnabled = true
        status.stringValue = "Game in progress"
    }

    private func inspect() -> ControlMap {
        let pid = ProcessInfo.processInfo.processIdentifier
        let identity = AXUIElementCreateApplication(pid)
        var nodes: [ControlMap.Node] = []
        func add(_ role: String, _ text: String, enabled: Bool = false) {
            let id = nodes.count
            let rect = CGRect(x: 30, y: 30 * id, width: 140, height: 22)
            let info = ControlInfo(id: id, role: role, label: text, rect: [30, 30 * id, 140, 22],
                actions: enabled ? ["AXPress", "click", "circle"] : ["circle"],
                state: role == "AXButton" && !enabled ? "disabled" : nil)
            nodes.append(ControlMap.Node(info: info, element: identity, frame: rect))
        }
        if setupPage > 0 {
            let message = requiresPassword ? "Enter your password" : setupPage == 1 ?
                "Prepare the board to start the practice game?" : "Board ready. Continue to start the game."
            add("AXSheet", "Game setup")
            add("AXStaticText", message)
            add("AXButton", "Cancel", enabled: true)
            add("AXButton", "Continue", enabled: true)
            return ControlMap(pid: pid, name: "Practice Board", window: nil, nodes: nodes, limited: false,
                hasProtectedFields: requiresPassword,
                dialog: TaskDialog(kind: .sheet, title: "Game setup", message: message))
        }
        add("AXWindow", "Practice Board")
        add("AXStaticText", "Practice game • Cedar")
        add("AXStaticText", status.stringValue)
        add("AXStaticText", count.stringValue)
        if controlChanged { add("AXStaticText", "Current round") }
        for button in [play, move, finish] { add("AXButton", button.title, enabled: button.isEnabled) }
        // No window handle exists, so a view request cannot capture anything.
        return ControlMap(pid: pid, name: "Practice Board", window: nil, nodes: nodes, limited: false)
    }

    func makeCenter(network: @escaping () -> URLSession = { URLSession(configuration: .ephemeral) }) -> CommandCenter {
        let unexpected = CommandProblem("No other apps exist in this test.")
        var controls = DesktopControls(target: { _ in throw unexpected }, trusted: { _ in true },
            find: { _,_,_ in throw unexpected }, restore: { _ in throw unexpected },
            press: { _ in throw unexpected }, fill: { _,_ in throw unexpected })
        controls.inspect = { _,_ in self.inspect() }
        controls.focus = { _ in }
        controls.isFocused = { $0 == .current }
        controls.browse = { _ in throw unexpected }
        controls.launch = { name in
            guard name == "Practice Board" else { throw unexpected }
            self.launches += 1
            return .current
        }
        controls.perform = { map, step, _, _, _ in
            guard let id = step.id, map.nodes.indices.contains(id), ["click", "AXPress"].contains(step.action),
                  let button = [self.play, self.move, self.finish, self.proceed].first(where: { $0.title == map.nodes[id].info.label }),
                  button.isEnabled else { throw unexpected }
            if button === self.play {
                self.playAttempts += 1
                self.playMethods.append(step.action)
                if self.delivery == .rejectFirstMethod && self.playAttempts == 1 {
                    throw UnacknowledgedControl(status: .attributeUnsupported)
                }
                if !self.allowPlay { throw CommandProblem("Play is temporarily unavailable. The game is still open.") }
                if self.delivery == .noVisibleChange { throw UnacknowledgedControl(status: .cannotComplete) }
            }
            if button === self.move && self.moveControlWillChange {
                // Shift all button IDs between proposal and execution. No click was sent.
                self.moveControlWillChange = false
                self.controlChanged = true
                throw CommandProblem("The target changed. Nothing sent.", safeToReplan: true)
            }
            button.performClick(nil)
            if button === self.play, self.delivery == .lostAcknowledgement {
                throw UnacknowledgedControl(status: .cannotComplete)
            }
        }
        let center = CommandCenter(observeWorkspace: false, controls: controls, plannerSession: network)
        center.mode = .act
        return center
    }
}

/// Deliberately proposes a valid extra button, both in a batch and as a
/// fresh action. Only the observed game state can satisfy the stopping point.
private final class PausePlanner: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let stream = try XCTUnwrap(request.httpBody.map(InputStream.init(data:)) ?? request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: stream) as? [String: Any])
            let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
            let input = try XCTUnwrap(messages.last?["content"] as? String)
            let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            let answer: String
            if let request = data["currentRequest"] as? String {
                XCTAssertTrue(request.contains("wait for me"), "An explicit retry should reuse the saved plan.")
                answer = #"{"intent":"act","steps":["Open Practice Board","Start and move once","Stop and report the state"],"checks":["launch","result","result"],"needsWindow":false,"continuePrevious":false}"#
            } else if let labels = data["visibleText"] as? [String] {
                XCTAssertTrue((data["request"] as? String)?.contains("wait for me") == true)
                answer = labels.contains("Moves made 1") ?
                    #"{"status":"verified","verifiedSteps":[1,2],"missingSteps":[]}"# :
                    #"{"status":"incomplete","verifiedSteps":[1],"missingSteps":[2]}"#
            } else if let items = data["controls"] as? [[String: Any]] {
                XCTAssertTrue((data["goal"] as? String)?.contains("wait for me") == true)
                let labels = items.compactMap { $0["label"] as? String }
                if labels.isEmpty {
                    answer = #"{"action":"openApp","id":null,"value":"Practice Board","milestone":1}"#
                } else if labels.contains("Ready to play") {
                    answer = #"{"action":"AXPress","id":4,"value":"","milestone":2}"#
                } else if labels.contains("Moves made 0") {
                    answer = #"{"action":"pressSequence","id":null,"value":"Make move|Finish","milestone":2}"#
                } else {
                    answer = #"{"action":"AXPress","id":6,"value":"","milestone":2}"#
                }
            } else { throw URLError(.cannotDecodeRawData) }
            let reply = try JSONSerialization.data(withJSONObject: ["choices":[["message":["content":answer]]]])
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                                                         httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}

@MainActor
final class TaskWorkflowTests: XCTestCase {
    func testRetryKeepsThePauseEvenWhenThePlannerProposesExtraPresses() async throws {
        _ = NSApplication.shared
        let board = PracticeBoard()
        let session = LiveSession()
        session.baseURL = "https://pause.invalid/v1"
        session.model = "test-planner"
        let center = board.makeCenter {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [PausePlanner.self]
            return URLSession(configuration: config)
        }
        center.modelSession = session
        board.allowPlay = false
        center.submit("Open Practice Board, start the game, make one move and wait for me.")
        await center.waitForCommand()
        XCTAssertTrue(center.result.contains("temporarily unavailable"), center.result)
        XCTAssertTrue(board.pressed.isEmpty)
        board.allowPlay = true
        center.submit("Try now.", source: .voice)
        await center.waitForCommand()
        XCTAssertEqual(board.launches, 1)
        XCTAssertEqual(board.pressed, ["Play", "Make move"], center.result)
        XCTAssertEqual(board.status.stringValue, "Game in progress")
        let entries = center.log.entries
        XCTAssertTrue(entries.contains { $0.title == "Resuming checklist" })
        XCTAssertTrue(entries.contains { $0.title == "Paused before further input" })
        XCTAssertTrue(entries.contains { $0.title == "Checklist complete" && $0.detail == "2 of 2 verified" })
    }

    private func liveSession() throws -> LiveSession {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SEA_DIVE_PLANNER_TEST_URL"], let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in to the simulated multi-turn task with a live planning model.")
        }
        _ = NSApplication.shared
        let session = LiveSession()
        session.baseURL = url
        session.model = model
        if env["SEA_DIVE_QWEN_FAST"] == "1" { session.fastPlanning = true }
        session.editKey(env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "")
        return session
    }

    func testLiveRoutinePromptsCompleteBeforeFollowingRemainingGoal() async throws {
        let session = try liveSession()
        let board = PracticeBoard()
        board.showsSetup = true
        board.delivery = .lostAcknowledgement
        let center = board.makeCenter()
        center.modelSession = session
        center.submit("Open the Practice Board app and start the Cedar game. Make one move, then finish the game.")
        await center.waitForCommand()
        let events = center.log.entries.filter { ["Task plan","Running step","Handling app prompt","Prompt closed",
                                                   "Step needs another approach","Outcome check","Task reply"].contains($0.title) }
        let trace = events.map { $0.title + " " + $0.detail }.joined(separator: " | ")
        XCTAssertEqual(board.pressed, ["Play", "Continue", "Continue", "Make move", "Finish"], trace)
        XCTAssertEqual(board.playAttempts, 1)
        XCTAssertTrue(center.log.entries.contains { $0.title == "Checking unacknowledged action" })
        XCTAssertEqual(board.status.stringValue, "Game finished", center.result)
        XCTAssertEqual(events.filter { $0.title == "Handling app prompt" }.count, 2, trace)
        XCTAssertTrue(events.contains { $0.title == "Outcome check" && $0.detail == "verified" }, center.result)
    }

    func testLiveRejectedMethodFindsAnotherWayToFinish() async throws {
        let session = try liveSession()
        let board = PracticeBoard()
        board.delivery = .rejectFirstMethod
        let center = board.makeCenter()
        center.modelSession = session
        center.submit("Open the Practice Board app and start the Cedar game.")
        await center.waitForCommand()
        XCTAssertEqual(board.playAttempts, 2, center.result)
        XCTAssertEqual(Set(board.playMethods), ["AXPress", "click"])
        XCTAssertEqual(board.pressed, ["Play"])
        XCTAssertTrue(center.log.entries.contains { $0.title == "Accessibility method rejected" })
        XCTAssertTrue(center.log.entries.contains { $0.title == "Outcome check" && $0.detail == "verified" }, center.result)
    }

    func testLiveLostAcknowledgementWithoutEvidenceDoesNotResend() async throws {
        let session = try liveSession()
        let board = PracticeBoard()
        board.delivery = .noVisibleChange
        let center = board.makeCenter()
        center.modelSession = session
        center.submit("Open the Practice Board app and start the Cedar game.")
        await center.waitForCommand()
        XCTAssertEqual(board.playAttempts, 1)
        XCTAssertEqual(board.pressed, [])
        XCTAssertTrue(center.result.contains("didn’t repeat"), center.result)
        XCTAssertTrue(center.hasContext)
    }

    func testLiveProtectedPromptStopsWithoutPressingContinue() async throws {
        let session = try liveSession()
        let board = PracticeBoard()
        board.showsSetup = true
        board.requiresPassword = true
        let center = board.makeCenter()
        center.modelSession = session
        center.submit("Open the Practice Board app and start the Cedar game.")
        await center.waitForCommand()
        XCTAssertEqual(board.pressed, ["Play"])
        XCTAssertTrue(center.result.contains("protected"), center.result)
        XCTAssertTrue(center.hasContext)
    }

    func testSingleRequestRecoversFromAChangedControlAndFinishes() async throws {
        let session = try liveSession()
        let board = PracticeBoard()
        board.moveControlWillChange = true
        let center = board.makeCenter()
        center.modelSession = session
        center.submit("Open the Practice Board app, start the Cedar game, make exactly two moves, then finish the game.")
        await center.waitForCommand()
        XCTAssertTrue(board.controlChanged)
        XCTAssertTrue(center.log.entries.contains { $0.detail.contains("The target changed") })
        XCTAssertEqual(board.launches, 1, center.result)
        XCTAssertEqual(board.pressed, ["Play", "Make move", "Make move", "Finish"], center.result)
        XCTAssertEqual(board.status.stringValue, "Game finished")
        XCTAssertEqual(board.moves, 2)
        XCTAssertTrue(center.log.entries.contains { $0.title == "Outcome check" && $0.detail == "verified" }, center.result)
    }

    func testLiveTaskResumesBlockedGameAndFollowsMultipleInstructions() async throws {
        let session = try liveSession()
        let board = PracticeBoard()
        let center = board.makeCenter()
        center.modelSession = session
        let voice = VoiceSession(log: center.log)
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var cycle = 0
        let inputs = InputController(voice: voice, commands: center, defaults: prefs) {
            cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }

        func say(_ request: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let start = center.log.entries.count
            voice.receive(request, final: true, id: cycle)
            await center.waitForCommand()
            let deadline = ContinuousClock.now + .seconds(3)
            while inputs.voiceStatus != .listening && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let events = center.log.entries.dropFirst(start).filter {
                ["Task plan", "Following task", "Running step", "Outcome check", "Task stopped", "Task reply"].contains($0.title)
            }
            print("Practice board", request, events.map { $0.title + " " + $0.detail }.joined(separator: " | "))
            XCTAssertFalse(center.busy, file: file, line: line)
            XCTAssertEqual(inputs.voiceStatus, .listening, file: file, line: line)
        }

        try await say("Open Practice Board, the Mac app with the Cedar game.")
        XCTAssertEqual(board.launches, 1, center.result)
        XCTAssertTrue(board.pressed.isEmpty, center.result)
        board.allowPlay = false
        try await say("Play the game. Start it and wait for me before making any moves.")
        XCTAssertTrue(center.result.contains("temporarily unavailable"), center.result)
        XCTAssertTrue(board.pressed.isEmpty)
        board.allowPlay = true
        try await say("Try now.")
        XCTAssertEqual(board.pressed, ["Play"], center.result)
        try await say("Make exactly two moves and then finish it.")
        XCTAssertEqual(board.launches, 1, "A follow-up must reuse the same app")
        XCTAssertEqual(board.pressed, ["Play", "Make move", "Make move", "Finish"], center.result)
        XCTAssertEqual(board.status.stringValue, "Game finished")
        XCTAssertEqual(board.moves, 2)
        XCTAssertTrue(center.log.entries.contains { $0.title == "Remembered task 4" && $0.detail.hasPrefix("verified") }, center.result)
    }
}
#endif
