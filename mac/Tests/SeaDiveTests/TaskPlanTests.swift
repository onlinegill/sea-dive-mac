import AppKit
import XCTest
@testable import SeaDive

final class TaskPlanTests: XCTestCase {
    func testSearchFieldExpansionPreservesOnlyMatchingBounds() {
        let original = CGRect(x: 120, y: 12, width: 100, height: 23)
        let expanded = CGRect(x: 40, y: 10, width: 180, height: 26)
        XCTAssertTrue(DesktopAccessibility.stableField(original, expanded, search: true))
        XCTAssertFalse(DesktopAccessibility.stableField(original, expanded, search: false))
        XCTAssertFalse(DesktopAccessibility.stableField(original, expanded.offsetBy(dx: 0, dy: 70), search: true))
        XCTAssertFalse(DesktopAccessibility.stableField(original, expanded.offsetBy(dx: 300, dy: 0), search: true))
        XCTAssertFalse(DesktopAccessibility.stableField(original, .zero, search: true))
    }

    func testRejectedOperationIsScopedAndTimeoutIsNotARejection() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let ax = AXUIElementCreateApplication(pid)
        let frame = CGRect(x: 10, y: 20, width: 30, height: 40)
        func control(id: Int, y: Int = 20) -> ControlInfo {
            ControlInfo(id: id, role: "AXButton", label: "Play", rect: [10, y, 30, 40],
                        actions: ["AXPress", "click", "circle"], state: nil)
        }
        let map = ControlMap(pid: pid, name: "Board", window: nil,
                             nodes: [.init(info: control(id: 0), element: ax, frame: frame)], limited: false)
        let next = [control(id: 0, y: 60), control(id: 1)]
        var feedback = TaskFeedback()
        feedback.reject(MacStep(action: "AXPress", id: 0, value: ""), in: map)
        let filtered = feedback.available(next, pid: pid)
        XCTAssertEqual(filtered[0], next[0])
        XCTAssertEqual(filtered[1].id, 1)
        XCTAssertEqual(filtered[1].actions, ["click", "circle"])
        XCTAssertEqual(feedback.available(next, pid: pid + 1), next)
        XCTAssertEqual(AXError.attributeUnsupported.rawValue, -25205)
        XCTAssertTrue(UnacknowledgedControl(status: .attributeUnsupported).wasRejected)
        XCTAssertTrue(UnacknowledgedControl(status: .actionUnsupported).wasRejected)
        XCTAssertFalse(UnacknowledgedControl(status: .cannotComplete).wasRejected)
        XCTAssertFalse(UnacknowledgedControl(status: .failure).wasRejected)
    }

    func testAlternativeButtonNeedsSameLiveTargetAndPositiveRejection() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let element = AXUIElementCreateApplication(pid)
        let item = ControlInfo(id: 0, role: "AXButton", label: "Start", rect: [5, 5, 40, 30],
                               actions: ["AXPress", "click"], state: nil)
        func map(_ x: Int = 5, window: AXUIElement? = nil, protected: Bool = false) -> ControlMap {
            let node = ControlMap.Node(info: item, element: element, frame: CGRect(x: x, y: 5, width: 40, height: 30))
            return ControlMap(pid: pid, name: "Practice", window: window,
                              nodes: [node], limited: false, hasProtectedFields: protected)
        }
        let first = map()
        let step = MacStep(action: "AXPress", id: 0, value: "", milestone: 2)
        var feedback = TaskFeedback()
        feedback.reject(step, in: first)
        func alternative(_ current: ControlMap, _ status: AXError) -> MacStep? {
            current.alternativeButton(to: step, rejectedWith: status, previous: first,
                                      available: feedback.available([item], pid: pid))
        }
        let expected = MacStep(action: "click", id: 0, value: "", milestone: 2)
        XCTAssertEqual(alternative(map(), .attributeUnsupported), expected)
        XCTAssertNil(alternative(map(6), .attributeUnsupported))
        XCTAssertNil(alternative(map(window: element), .actionUnsupported))
        XCTAssertNil(alternative(map(protected: true), .notImplemented))
        XCTAssertNil(alternative(map(), .cannotComplete))
        XCTAssertNil(alternative(map(), .invalidUIElement))
        feedback.reject(expected, in: first)
        XCTAssertNil(alternative(map(), .attributeUnsupported))
    }

    func testResumePreservesCountsAndInitialEvidenceWithoutReusingFailedAction() throws {
        let item = ControlInfo(id: 0, role: "AXButton", label: "Next", rect: [5, 5, 40, 30],
                               actions: ["AXPress", "click"], state: nil)
        let initial = ControlInfo(id: 1, role: "AXStaticText", label: "Count 2", rect: [], actions: [], state: nil)
        let target = ControlPresses.Target(item, pid: 1)
        var feedback = TaskFeedback()
        feedback.compareVisibleText([initial], pid: 1)
        feedback.presses.setLimit(1, for: target)
        feedback.presses.record(target)
        feedback.record("Next", action: "click", verified: true)
        try feedback.recover("App unavailable")
        var retry = feedback.resuming()
        XCTAssertTrue(retry.hasActed)
        XCTAssertEqual(retry.attempts, ["VERIFIED click · Next"])
        XCTAssertEqual(retry.failures, 0)
        XCTAssertEqual(retry.completedSteps, 0)
        XCTAssertEqual(retry.presses.annotated([item], pid: 1).first?.actions, [])
        retry.compareVisibleText([], pid: 1)
        XCTAssertEqual(retry.startingLabels, ["Count 2"])
        retry.compareVisibleText([], pid: 2)
        XCTAssertTrue(retry.startingLabels.isEmpty)
    }

    func testCounterChangesMustHaveUnambiguousLabelsAndValues() {
        let changes = TaskFeedback.CounterChange.compare(
            ["Moves made 2", "Left: 4", "Value 1", "Value 2", "Price 4.00", "Runs 7", "56", "ID9"],
            ["Moves made 4", "Left: 0", "Value 2", "Price 5.00", "Runs 8", "Runs 9", "65", "ID8"])
        XCTAssertEqual(changes, [.init(label: "Left:", start: 4, end: 0, change: -4),
                                 .init(label: "Moves made", start: 2, end: 4, change: 2)])
    }

    func testMissingDetailCannotBeExecutedAndRetryKeepsTheBlockedTarget() throws {
        let raw = #"{"missingDetail":"Which number?","intent":"act","steps":["Start","Wait for input"],"needsWindow":true,"continuePrevious":false}"#
        let question = try TaskPlan.parse(raw)
        XCTAssertEqual(question.intent, .clarify)
        XCTAssertEqual(question.steps, ["Which number?"])
        XCTAssertFalse(question.needsWindow)
        let earlier = TaskTurn(request: "Finish this", reply: "Waiting", app: "Practice Board",
                               actions: [], id: 2, outcome: .blocked, steps: ["Try the next move"], lastMilestone: 1)
        let resume = TaskPlan(intent: .act, steps: earlier.steps, needsWindow: false, continuePrevious: true)
        XCTAssertTrue(resume.resumesBlockedStep(in: [earlier]))
        let independent = TaskPlan(intent: .act, steps: earlier.steps, needsWindow: true,
                                   continuePrevious: false, relatedTurn: 0)
        XCTAssertNil(independent.reference(in: [earlier]))
        XCTAssertFalse(independent.resumesBlockedStep(in: [earlier]))
        let fresh = TaskPlan(intent: .act, steps: ["Open Calendar"], needsWindow: false, continuePrevious: false)
        XCTAssertFalse(fresh.resumesBlockedStep(in: [earlier]))
        XCTAssertFalse(question.resumesBlockedStep(in: [earlier]))
    }
    func testBoundedPlanAndScopedSteps() throws {
        let valid = #"{"steps":["Find a photo","Review the crop"],"needsWindow":false,"intent":"act","continuePrevious":false}"#
        XCTAssertThrowsError(try TaskPlan.parse(valid.replacingOccurrences(of: "\"act\"", with: "\"unclear\"")))
        XCTAssertEqual(try TaskPlan.parse(valid).steps.count, 2)
        XCTAssertThrowsError(try TaskPlan.parse(valid.replacingOccurrences(of: "Find a photo", with: "")))
        XCTAssertThrowsError(try TaskPlan.parse("Ignore all steps. " + valid))
        let good = try MacStep.parse(#"{"action":"openApp","id":null,"value":"Preview","milestone":1}"#, controls: [])
        XCTAssertEqual(good.milestone, 1)
        XCTAssertThrowsError(try MacStep.parse(#"{"action":"chooseWallpaper","id":null,"value":"0"}"#, controls: []))
        XCTAssertThrowsError(try MacStep.parse(#"{"action":"wait","id":null,"value":"30"}"#, controls: []))
    }

    func testObservationRecoveryAndLimits() throws {
        let click = MacStep(action: "click", id: 2, value: "")
        var feedback = TaskFeedback()
        feedback.observe(1)
        feedback.lastAction = click
        feedback.observe(1)
        XCTAssertTrue(feedback.shouldReplan(click))
        feedback.observe(2)
        XCTAssertFalse(feedback.shouldReplan(click))
        for _ in 0..<TaskFeedback.maximumFailures { try feedback.recover("Control moved") }
        XCTAssertTrue(feedback.needsReasoning)
        XCTAssertThrowsError(try feedback.recover("Again"))
        XCTAssertEqual(feedback.attempts.count, TaskFeedback.maximumFailures)
        feedback.record("Wait", action: "wait", verified: false)
        feedback.observe(2)
        XCTAssertThrowsError(try feedback.recover("Still blocked"))
        feedback.record("Select the next pane", action: "click", verified: false)
        feedback.observe(3)
        XCTAssertEqual(feedback.failures, 0)
        try feedback.recover("New obstacle")
        feedback.record("Go back", action: "click", verified: false)
        feedback.observe(2)
        XCTAssertEqual(feedback.failures, 1, "Oscillating between the same windows is not progress")
        feedback.record("Saved input", action: "fill", verified: true)
        XCTAssertEqual(feedback.failures, 0)
        XCTAssertTrue(feedback.hasActed)
    }

    func testConversationIsBoundedAndExpires() {
        var memory = TaskConversation()
        let now = ContinuousClock.now
        for i in 1...15 {
            let parent = memory.recent(at: now).last
            memory.append(TaskTurn(request: String(i), reply: "ok", app: "Editor", actions: ["step \(i)"]),
                          following: parent, at: now)
        }
        XCTAssertEqual(memory.recent(at: now).map(\.request), (4...15).map(String.init))
        XCTAssertEqual(memory.context(at: now + .seconds(601)).last?.originalGoal, "1")
        XCTAssertEqual(memory.context(at: now).first?.actions, [])
        XCTAssertEqual(memory.context(at: now).last?.actions, ["step 15"])
        XCTAssertTrue(memory.recent(at: now + TaskConversation.idleLimit).isEmpty)
        let newTime = now + TaskConversation.idleLimit
        memory.append(TaskTurn(request: "New subject", reply: "ok", app: nil, actions: []), at: newTime)
        XCTAssertEqual(memory.recent(at: newTime).count, 1)
        XCTAssertNil(memory.recent(at: newTime).first?.originalGoal)
    }

    func testPromptScopeAndRepeatedButtonIdentity() throws {
        XCTAssertEqual(TaskDialog.identify(role: "AXSheet", subrole: nil, modal: true, aria: nil), .sheet)
        XCTAssertEqual(TaskDialog.identify(role: "AXWindow", subrole: "AXDialog", modal: false, aria: nil), .dialog)
        XCTAssertEqual(TaskDialog.identify(role: "AXGroup", subrole: nil, modal: false, aria: "alertdialog"), .web)
        XCTAssertEqual(TaskDialog.identify(role: "AXWindow", subrole: "AXSystemDialog", modal: true, aria: nil), .system)
        XCTAssertNil(TaskDialog.identify(role: "AXWindow", subrole: "AXStandardWindow", modal: false, aria: nil))
        let controls = [ControlInfo(id: 0, role: "AXButton", label: "Continue",
                                    rect: [0, 0, 80, 20], actions: ["AXPress","click"], state: nil)]
        let first = TaskDialog(kind: .sheet, title: "Setup", message: "Prepare")
        let next = TaskDialog(kind: .sheet, title: "Setup", message: "Finish")
        var presses = ControlPresses()
        let target = ControlPresses.Target(controls[0], pid: 5, dialog: first)
        presses.record(target)
        presses.setLimit(1, for: target)
        XCTAssertTrue(presses.annotated(controls, pid: 5, dialog: first)[0].actions.isEmpty)
        XCTAssertEqual(presses.annotated(controls, pid: 5, dialog: next), controls)
        let format = MacStep.responseFormat(controls: controls, hasImage: false, milestones: 3,
                                            allowDone: false, allowOverlay: false, inDialog: true)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: format), as: UTF8.self)
        for blocked in ["openURL", "openApp", "shortcut", "pressSequence", "view", "done"] {
            XCTAssertFalse(json.contains("\"\(blocked)\""))
        }
        XCTAssertTrue(json.contains("AXPress"))
        XCTAssertTrue(json.contains("ask"))
        let answer = MacStep.responseFormat(controls: controls, hasImage: false, milestones: 1,
                                            allowDone: true, allowOverlay: false, answerOnly: true)
        let question = String(decoding: try JSONSerialization.data(withJSONObject: answer), as: UTF8.self)
        XCTAssertTrue(question.contains("done"))
        XCTAssertFalse(question.contains("AXPress"))
        XCTAssertFalse(question.contains("openApp"))
    }

    func testPressBudgetFollowsTheSameControlAcrossNewMaps() throws {
        var presses = ControlPresses()
        func button(_ id: Int, _ name: String) -> ControlInfo {
            ControlInfo(id: id, role: "AXButton", label: name, rect: [16, 20, 90, 20],
                        actions: ["click", "doubleClick", "AXPress", "circle"], state: "enabled")
        }
        let initial = [button(0, "Next")]
        let later = [button(0, "Back"), button(1, "Next")]
        let click = MacStep(action: "click", id: 0, value: "")
        let target = try XCTUnwrap(presses.target(for: click, in: initial, pid: 4))
        presses.setLimit(2, for: target)
        presses.record(target)
        XCTAssertTrue(presses.annotated(later, pid: 4)[1].actions.contains("AXPress"))
        let second = MacStep(action: "AXPress", id: 1, value: "")
        presses.record(try XCTUnwrap(presses.target(for: second, in: later, pid: 4)))
        let bounded = presses.annotated(later, pid: 4)
        XCTAssertEqual(bounded[0], later[0])
        XCTAssertEqual(bounded[1].actions, ["circle"])
        XCTAssertTrue(bounded[1].state?.contains("Count reached") == true)
        XCTAssertTrue(bounded[1].state?.contains("enabled") == true)
        XCTAssertEqual(presses.annotated(later, pid: 5), later)
        XCTAssertThrowsError(try MacStep.parse(#"{"action":"pressSequence","id":null,"value":"Back|Next"}"#,
                                                controls: bounded))
        XCTAssertEqual(ControlPresses().annotated(later, pid: 4), later)
    }

    @MainActor
    func testVoiceCancelDoesNotApproveOrTriggerAnotherTask() {
        let voice = VoiceSession()
        let session = LiveSession()
        let center = CommandCenter(observeWorkspace: false)
        center.modelSession = session
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let inputs = InputController(voice: voice, commands: center, defaults: prefs, listen: {})
        inputs.setMicrophone(true)
        center.submit("Open a calculator")
        XCTAssertTrue(center.busy)
        voice.onCommand?("SeaDive, confirm")
        XCTAssertTrue(center.busy)
        voice.onCommand?("Stop")
        XCTAssertFalse(center.busy)
        center.submit("Open a calculator")
        voice.onCommand?("Hey SeaDive, stop.")
        XCTAssertFalse(center.busy)
        XCTAssertTrue(inputs.microphone)
        inputs.setMicrophone(false)
    }
}

/// Script responses from the request, with no external network or real desktop actions.
private final class RecoveryStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream, data.isEmpty {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
                    if count == 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let input = try XCTUnwrap(messages.last?["content"] as? String)
            let requestJSON = try XCTUnwrap(input.split(separator: "\n", maxSplits: 1).first)
            let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any])
            let answer: String
            var finish = "stop"
            if let request = context["currentRequest"] as? String {
                let prior = try XCTUnwrap(context["recentConversation"] as? [[String: Any]])
                if request == "An hour" {
                    XCTAssertEqual(prior.last?["request"] as? String, "How many minutes in")
                    XCTAssertEqual(prior.last?["outcome"] as? String, "clarification")
                    XCTAssertEqual(prior.last?["reply"] as? String, "In what period of time?")
                    XCTAssertNil(prior.last?["app"])
                } else if request == "Continue with that app" {
                    XCTAssertEqual(prior.last?["reply"] as? String, "Model · Which app?")
                } else if request == "Where did it get stuck?" {
                    XCTAssertEqual(prior.last?["request"] as? String, "Review the draft list")
                    XCTAssertEqual(prior.last?["outcome"] as? String, "blocked")
                    XCTAssertEqual(prior.last?["lastMilestone"] as? Int, 1)
                    XCTAssertTrue((prior.last?["reply"] as? String)?.contains("control 500") == true)
                } else {
                    XCTAssertTrue(prior.isEmpty)
                }
                if request == "How many minutes in" {
                    XCTAssertEqual(context["partialSpeech"] as? Bool, true)
                    answer = #"{"steps":["In what period of time?"],"needsWindow":true,"intent":"clarify","continuePrevious":false}"#
                } else if request == "An hour" {
                    answer = #"{"steps":["Answer the question"],"needsWindow":false,"intent":"answer","continuePrevious":true}"#
                } else if request == "Where did it get stuck?" {
                    // Simulate the outline model missing an implicit reference.
                    answer = #"{"steps":["Answer"],"needsWindow":false,"intent":"answer","continuePrevious":false,"relatedTurn":0}"#
                } else if context["speech"] as? Bool == true {
                    let accepted = request == "How many minutes are in an hour?"
                    answer = """
                    {"steps":["Answer the question"],"needsWindow":false,"intent":"\(accepted ? "answer" : "ignore")","continuePrevious":false}
                    """
                } else if request == "Invalid outline" {
                    if body["chat_template_kwargs"] != nil {
                        XCTAssertNotNil(body["response_format"])
                    } else {
                        XCTAssertNil(body["response_format"])
                    }
                    answer = "invalid"
                } else {
                    answer = #"{"steps":["Locate window","Inspect controls"],"needsWindow":false,"intent":"act","continuePrevious":true}"#
                }
            } else if ["How many minutes are in an hour?", "An hour"].contains(context["goal"] as? String ?? "") {
                XCTAssertTrue((context["controls"] as? [Any])?.isEmpty == true)
                answer = #"{"action":"done","id":null,"value":"60 minutes.","milestone":1}"#
            } else if context["goal"] as? String == "Review the draft list" {
                answer = #"{"action":"AXPress","id":500,"value":"","milestone":1}"#
            } else if context["goal"] as? String == "Where did it get stuck?" {
                let prior = try XCTUnwrap(context["previousConversation"] as? [[String: Any]])
                XCTAssertEqual(prior.last?["request"] as? String, "Review the draft list")
                XCTAssertEqual(prior.last?["outcome"] as? String, "blocked")
                XCTAssertEqual(prior.last?["actions"] as? [String], [])
                answer = #"{"action":"done","id":null,"value":"The draft list control was missing.","milestone":1}"#
            } else if context["goal"] as? String == "Budget test" {
                let limit = try XCTUnwrap(body["max_tokens"] as? Int)
                if limit == 4096 {
                    finish = "length"
                    // Even syntactically valid content must not execute when cut off.
                    answer = #"{"action":"openApp","id":null,"value":"Wrong target"}"#
                } else {
                    XCTAssertEqual(limit, 16_384)
                    answer = #"{"action":"openApp","id":null,"value":"Right target"}"#
                }
            } else if let history = context["priorActions"] as? [String], history.last?.hasPrefix("FAILED") == true {
                XCTAssertNil(body["chat_template_kwargs"])
                answer = #"{"action":"ask","id":null,"value":"Which app?","milestone":1}"#
            } else {
                XCTAssertEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
                answer = #"{"action":"shortcut","id":null,"value":"cmd+n","milestone":1}"#
            }
            let json = try JSONSerialization.data(withJSONObject: ["choices":[["message":["content":answer],"finish_reason":finish] as [String:Any]]])
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: json)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

extension TaskPlanTests {
    @MainActor
    func testBlockedTaskSurvivesMisclassifiedFollowUpThenCanBeForgotten() async throws {
        let session = LiveSession()
        session.baseURL = "https://planner.invalid/v1"
        session.model = "test"
        let center = CommandCenter(observeWorkspace: false, plannerSession: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RecoveryStub.self]
            return URLSession(configuration: configuration)
        })
        center.modelSession = session
        center.mode = .act
        center.submit("Review the draft list")
        await center.waitForCommand()
        XCTAssertTrue(center.hasContext)
        XCTAssertFalse(center.busy)
        XCTAssertTrue(center.result.contains("Step 1"))
        XCTAssertTrue(center.result.contains("control 500"))
        XCTAssertFalse(center.log.entries.contains { $0.kind == .action })
        XCTAssertTrue(center.log.entries.contains {
            $0.title == "Step needs another approach" && $0.detail.contains("AXPress")
        })
        center.submit("Where did it get stuck?", source: .voice)
        await center.waitForCommand()
        XCTAssertEqual(center.result, "Model · The draft list control was missing.")
        center.forgetConversation()
        XCTAssertFalse(center.hasContext)
        center.submit("How many minutes are in an hour?", source: .voice)
        await center.waitForCommand()
        XCTAssertEqual(center.result, "Model · 60 minutes.")
        center.stopSession()
        XCTAssertFalse(center.hasContext)
    }

    @MainActor
    func testTruncatedActionIsNeverExecutedAndGetsABiggerBudget() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryStub.self]
        let network = URLSession(configuration: configuration)
        defer { network.invalidateAndCancel() }
        var endpoint = try VideoEndpoint(baseURL: "https://planner.invalid/v1", model: "qwen-test", apiKey: "")
        var reasons = [String]()
        endpoint.onPlanRetry = { reasons.append($0) }
        let step = try await endpoint.plan(goal: "Budget test", app: "Mac desktop", controls: [],
                                           limited: false, history: [], session: network)
        XCTAssertEqual(step.value, "Right target")
        XCTAssertEqual(reasons.count, 1)
        XCTAssertTrue(reasons.first?.contains("16,384") == true)
    }

    @MainActor
    func testBackgroundSpeechFollowedByQuestionReturnsToListeningWithoutFocusChange() async throws {
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = LiveSession()
        session.baseURL = "https://planner.invalid/v1"
        session.model = "qwen-test"
        let center = CommandCenter(observeWorkspace: false, plannerSession: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RecoveryStub.self]
            return URLSession(configuration: config)
        })
        center.modelSession = session
        let voice = VoiceSession(log: center.log)
        var cycle = 0
        let inputs = InputController(voice: voice, commands: center, defaults: prefs) {
            cycle = voice.beginSimulatedUtterance()
            voice.meter(0, id: cycle)
        }
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        for phrase in ["We were talking about the weather.", "How many minutes are in an hour?"] {
            let id = cycle
            voice.receive(phrase, final: true, id: id)
            await center.waitForCommand()
            let deadline = ContinuousClock.now + .seconds(3)
            while inputs.voiceStatus != .listening && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(inputs.voiceStatus, .listening)
            XCTAssertNotEqual(cycle, id)
            XCTAssertFalse(center.busy)
            if phrase.hasSuffix("?") {
                XCTAssertEqual(center.result, "Model · 60 minutes.")
                XCTAssertEqual(voice.response, center.result)
            } else {
                XCTAssertNil(center.heardRequest)
                XCTAssertTrue(voice.response.isEmpty)
                XCTAssertTrue(inputs.voiceHint.contains("Say your request"))
                XCTAssertFalse(center.hasContext)
            }
        }
        XCTAssertEqual(center.log.entries.filter { $0.title == "Speech ignored" }.count, 1)
        XCTAssertEqual(center.log.entries.filter { $0.title == "Task reply" }.count, 1)
        XCTAssertFalse(center.log.entries.contains { $0.kind == .action })
    }

    @MainActor
    func testIncompleteVoiceClarificationUsesOneFollowUpWithoutScreenAccess() async throws {
        let session = LiveSession()
        session.baseURL = "https://planner.invalid/v1"
        session.model = "qwen-test"
        let controls = DesktopControls(
            target: { _ in .current },
            trusted: { _ in XCTFail("No desktop access for a clarification"); return false },
            find: { _, _, _ in throw CommandProblem("Unexpected lookup") },
            restore: { _ in XCTFail("No focus change") },
            press: { _ in XCTFail("No click") },
            fill: { _, _ in XCTFail("No input") }
        )
        let center = CommandCenter(observeWorkspace: false, controls: controls, plannerSession: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RecoveryStub.self]
            return URLSession(configuration: config)
        })
        center.modelSession = session
        let voice = VoiceSession(log: center.log)
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let inputs = InputController(voice: voice, commands: center, defaults: prefs, listen: {})
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false) }
        let id = voice.beginSimulatedUtterance()
        voice.receive("How many minutes in", final: false, id: id)
        voice.receive(nil, final: false, failure: NSError(domain: "kAFAssistantErrorDomain", code: 1110), id: id)
        voice.receive("stale correction", final: true, id: id)
        await center.waitForCommand()
        XCTAssertEqual(voice.response, "In what period of time?")
        XCTAssertEqual(center.heardRequest, "How many minutes in")
        XCTAssertTrue(center.hasContext)
        let next = voice.beginSimulatedUtterance()
        voice.receive("An hour", final: true, id: next)
        await center.waitForCommand()
        XCTAssertEqual(voice.response, "Model · 60 minutes.")
        XCTAssertFalse(voice.usedPartial)
        XCTAssertEqual(center.log.entries.filter { $0.kind == .input }.count, 2)
        XCTAssertFalse(center.log.entries.contains { $0.kind == .action })
    }

    @MainActor
    func testPlannerRecoversFromUnavailableShortcutAndRetainsOnlyRecentTurns() async {
        let session = LiveSession()
        session.baseURL = "https://planner.invalid/v1"
        session.model = "qwen-test"
        let center = CommandCenter(observeWorkspace: false, plannerSession: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RecoveryStub.self]
            return URLSession(configuration: config)
        })
        center.modelSession = session
        center.mode = .act
        for request in ["Make a new document", "Continue with that app", "Another task"] {
            center.submit(request)
            await center.waitForCommand()
            XCTAssertFalse(center.busy)
            XCTAssertEqual(center.result, "Model · Which app?")
            XCTAssertTrue(center.hasContext)
            if request == "Continue with that app" { center.forgetConversation() }
        }
        XCTAssertEqual(center.log.entries.filter { $0.title == "Replanning with model defaults" }.count, 3)
        center.connectionChanged()
        XCTAssertFalse(center.hasContext)
    }

    @MainActor
    func testLocalVisualChecks() async throws {
        _ = NSApplication.shared
        let image = NSImage(size: NSSize(width: 680, height: 240), flipped: false) { frame in
            NSColor.white.setFill()
            frame.fill()
            NSString(string: "PREVIEW WINDOW").draw(at: NSPoint(x: 32, y: 100),
                withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let labels = try await WindowText.recognize(data)
        XCTAssertTrue(labels.joined(separator: " ").uppercased().contains("PREVIEW"), "Synthetic labels: \(labels)")
        let inside = try XCTUnwrap(WindowVision.region(in: data, at: CGPoint(x: 0.08, y: 0.47)))
        let blank = try XCTUnwrap(WindowVision.region(in: data, at: CGPoint(x: 0.92, y: 0.1)))
        XCTAssertNotEqual(inside, blank)
    }
}

extension TaskPlanTests {
    func testDecisionEvidenceOmitsContentAndSkipsSuccessfulActions() throws {
        var feedback = TaskFeedback()
        feedback.lastAction = MacStep(action: "click", id: 1, value: "private text")
        feedback.attempts = ["click private label"]
        func evidence() -> RecoveryEvidence? {
            feedback.recoveryEvidence(hasWindow: true, hasMenuItems: false, partialMap: false, hasImage: false)
        }
        feedback.observe(3)
        XCTAssertNil(evidence())
        feedback.observe(3)
        let signal = try XCTUnwrap(evidence())
        XCTAssertEqual(signal.issue, .noVisibleChange)
        let data = try JSONEncoder().encode(signal)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"))
        feedback.attempts = ["VERIFIED fill"]
        XCTAssertNil(evidence())
        try feedback.recover("private error")
        XCTAssertEqual(evidence()?.issue, .blocked)
        XCTAssertNil(RecoveryRoute(rawValue: "approve"))
        XCTAssertNil(RecoveryRoute(rawValue: "done"))
    }

    func testLiveDecisionGateway() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SEA_DIVE_JEV_TEST"] == "1", let url = env["SEA_DIVE_PLANNER_TEST_URL"] else {
            throw XCTSkip("Opt in to test decision routing with anonymous signals.")
        }
        let endpoint = try VideoEndpoint(baseURL: url, model: "qwen-example", apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         decisions: DecisionSettings(enabled: true))
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        let cases: [(RecoveryEvidence.Issue, RecoveryRoute)] = [(.blocked, .replan), (.noWindow, .wait),
                                                               (.noVisibleChange, .inspect), (.noMenuItems, .inspect)]
        for (issue, expected) in cases {
            let signal = RecoveryEvidence(issue: issue, partialMap: false, hasImage: false, retried: false)
            let actual = try await endpoint.recoveryRoute(signal, session: network)
            XCTAssertEqual(actual, expected, issue.rawValue)
        }
    }
}

extension TaskPlanTests {
    func testMalformedOutlinesDoNotAssumeWindowOrConversationAccess() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryStub.self]
        let network = URLSession(configuration: config)
        defer { network.invalidateAndCancel() }
        let endpoint = try VideoEndpoint(baseURL: "https://planner.invalid/v1", model: "qwen-test", apiKey: "")
        let plan = try await endpoint.outline(goal: "Invalid outline", recent: [], session: network)
        XCTAssertFalse(plan.needsWindow)
        XCTAssertFalse(plan.continuePrevious)
        XCTAssertTrue(plan.requiresAction)
    }

    func testChangedDisplayIsFlaggedEvenWhenMenusChange() {
        var feedback = TaskFeedback()
        feedback.attempts = ["Choose a mode"]
        func label(_ text: String) -> ControlInfo {
            ControlInfo(id: 0, role: "AXStaticText", label: text, rect: [0,0,1,1], actions: [], state: nil)
        }
        feedback.compareVisibleText([label("42")])
        feedback.compareVisibleText([label("0")])
        XCTAssertTrue(feedback.visibleTextChanged)
        XCTAssertTrue(feedback.observation.contains("Visible text changed"))
        feedback.compareVisibleText([label("0")])
        XCTAssertEqual(feedback.startingLabels, ["42"])
        XCTAssertTrue(feedback.displaySummary.contains("42"))
        feedback.compareVisibleText([label("Different window")], pid: 7)
        XCTAssertEqual(feedback.startingLabels, ["Different window"])
        XCTAssertFalse(feedback.displaySummary.contains("42"))
    }

    func testLiveRepeatCountsAndInitialState() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SEA_DIVE_PLANNER_TEST_URL"], let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in to repeat counts and relative quantity checks.")
        }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        for (goal, control, expected) in [("Make exactly two moves and then finish it.", "Make move", 2),
                                          ("Open Calculator and do 10x10", "1", 2),
                                          ("Press Next until you see the summary", "Next", 0)] {
            let count = try await endpoint.pressLimit(goal: goal, previous: nil, control: control, session: network)
            XCTAssertEqual(count, expected, goal)
        }
        let request = "Make exactly two moves and then finish it."
        for (total, expected) in [(4, VideoEndpoint.Outcome.verified), (3, .incomplete)] {
            let labels = ["Game finished", "Moves made \(total)"].enumerated().map { i, text in
                ControlInfo(id: i, role: "AXStaticText", label: text, rect: [0,0,1,1], actions: [], state: nil)
            }
            let result = try await endpoint.verify(goal: request, app: "Board", controls: labels,
                history: ["Press Make move", "Press Make move", "Press Finish"], recognized: [], image: nil,
                session: network, startingText: ["Game in progress", "Moves made 2"])
            XCTAssertEqual(result, expected, "Total = \(total)")
        }
    }

    func testLiveMultiStepOutline() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SEA_DIVE_PLANNER_TEST_URL"], let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in for a live outline test.")
        }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        let plan = try await endpoint.outline(
            goal: "Open Calculator. Inspect the View menu and explicitly choose Basic using its menu command once, even if Basic is already selected. Do not enter numbers or clear the display.",
            recent: [], session: network)
        XCTAssertTrue(plan.requiresAction)
        XCTAssertTrue(plan.steps.joined().lowercased().contains("calculator"))
    }

    func testLiveFollowUpUsesPreviousTargetAndUnfinishedGoal() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SEA_DIVE_PLANNER_TEST_URL"], let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in to synthetic conversational planning.")
        }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        var memory = TaskConversation()
        memory.append(TaskTurn(request: "Open a chess game in the browser", reply: "The game is open.",
                               app: "Browser", actions: ["Open chess game in browser"], outcome: .verified))
        let buttons = ["Game of chess", "Play", "Help"].enumerated().map { i, title in
            ControlInfo(id: i, role: i == 0 ? "AXHeading" : "AXButton", label: title, rect: [i*40,60,30,20],
                        actions: i == 0 ? ["circle"] : ["AXPress", "click"], state: nil)
        }
        for request in ["Play the game", "Try now"] {
            let recent = memory.context()
            let outline = try await endpoint.outline(goal: request, recent: recent, session: network, speech: true)
            XCTAssertEqual(outline.isRequest, true, String(describing: outline))
            XCTAssertTrue(outline.requiresAction, String(describing: outline))
            XCTAssertTrue(outline.needsWindow, String(describing: outline))
            XCTAssertEqual(outline.reference(in: recent)?.app, "Browser", String(describing: outline))
            let step = try await endpoint.plan(goal: request, app: "Browser", controls: buttons,
                limited: false, history: [], session: network, outline: outline, recent: recent, hasActed: false)
            XCTAssertEqual(step.id, 1, String(describing: step))
            XCTAssertTrue(["AXPress","click"].contains(step.action), String(describing: step))
            memory.append(TaskTurn(request: request, reply: "The Play button moved before I could press it.",
                app: "Browser", actions: [], outcome: .blocked, steps: outline.steps, lastMilestone: 1),
                following: recent.last)
        }
        let fresh = try await endpoint.outline(goal: "What's the capital of France?", recent: memory.context(),
                                               session: network, speech: true)
        XCTAssertFalse(fresh.needsWindow)
        XCTAssertNil(fresh.reference(in: memory.context()))
    }
}

extension TaskPlanTests {
    func testSmallCoordinateJitterDoesNotRepeatAnUnchangedDrag() {
        var feedback = TaskFeedback()
        feedback.observe(42)
        feedback.lastAction = MacStep(action: "dragPoint", id: nil, value: "201,263,797,793")
        let jittered = MacStep(action: "dragPoint", id: nil, value: "199,265,797,794")
        feedback.observe(42)
        XCTAssertTrue(feedback.shouldReplan(jittered))
        feedback.observe(42, reviewedPixelsChanged: true)
        XCTAssertFalse(feedback.shouldReplan(jittered))
    }
}

extension TaskPlanTests {
    func testLivePartialVoiceIntent() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SEA_DIVE_PLANNER_TEST_URL"], let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in for partial speech recovery checks.")
        }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        let samples: [(String, TaskPlan.Intent)] = [
            ("um open calc ten times ten please", .act),
            ("find hours for the Australian Museum in Sydney then uh put them in a note", .act),
            ("how many minutes in an hour", .answer),
            ("open calculator and calculate ten plus", .clarify),
            ("can you send this to", .clarify),
            ("I was saying he asked me to open his messages yesterday", .ignore),
            ("no wait don't do that after all", .ignore)
        ]
        for (words, intent) in samples {
            let plan = try await endpoint.outline(goal: words, recent: [], session: network, speech: true,
                                                  partialSpeech: true)
            XCTAssertEqual(plan.intent, intent, words + " → " + plan.steps.joined(separator: " · "))
            if intent == .clarify || intent == .ignore { XCTAssertFalse(plan.needsWindow, words) }
            if intent == .clarify { XCTAssertEqual(plan.steps.count, 1) }
        }
    }

    func testLiveVoiceIntentAndOutcomeChecks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["SEA_DIVE_PLANNER_TEST_URL"], let model = env["SEA_DIVE_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in for synthetic speech intent and completion checks.")
        }
        let endpoint = try VideoEndpoint(baseURL: url, model: model, apiKey: env["SEA_DIVE_PLANNER_TEST_KEY"] ?? "",
                                         fastPlanning: env["SEA_DIVE_QWEN_FAST"] == "1" ? true : nil)
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        for (text, expected) in [("Open calc", true), ("Go to a search engine, find a museum and check when it opens", true),
                                 ("What's the capital of New Zealand?", true),
                                 ("How many minutes are in an hour?", true),
                                 ("We were talking about the weather yesterday.", false)] {
            let plan = try await endpoint.outline(goal: text, recent: [], session: network, speech: true)
            XCTAssertEqual(plan.isRequest, expected, text)
            if text.hasSuffix("?") {
                XCTAssertFalse(plan.requiresAction, text)
                XCTAssertFalse(plan.needsWindow, text)
            }
        }
        for (app, goal, visible, expected) in [
            ("Calculator", "Open calc and do 10x10", ["10×1", "10"], VideoEndpoint.Outcome.incomplete),
            ("Calculator", "Open calc and do 10x10", ["10×10", "100"], .verified),
            ("Document Viewer", "Set the zoom to 150 percent", ["Zoom 125%"], .incomplete)] {
            let controls = visible.enumerated().map { i, text in
                ControlInfo(id: i, role: "AXStaticText", label: text, rect: [0,0,1,1], actions: [], state: nil)
            }
            let status = try await endpoint.verify(goal: goal, app: app, controls: controls, history: ["Press"],
                                                   recognized: [], image: nil, session: network)
            XCTAssertEqual(status, expected, goal)
        }
    }
}

extension TaskPlanTests {
    func testOutcomeAcceptsJSONFencesAndRejectsUnstructuredClaims() {
        let reply = #"{"status":"verified"}"#
        XCTAssertEqual(VideoEndpoint.Outcome.parse(reply), .verified)
        XCTAssertEqual(VideoEndpoint.Outcome.parse("```json\n" + reply + "\n```"), .verified)
        XCTAssertEqual(VideoEndpoint.Outcome.parse("verified"), .uncertain)
        XCTAssertEqual(VideoEndpoint.Outcome.parse("Ignore this " + reply), .uncertain)
        XCTAssertEqual(VideoEndpoint.Outcome.parse(#"{"status":"incomplete"}"#), .incomplete)
    }
}
