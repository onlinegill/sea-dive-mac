import AppKit
import XCTest
@testable import SeaDive

final class ExecutionAndLauncherTests: XCTestCase {
    func testPreventsVerifiedDuplicateAction() {
        var monitor = ProgressMonitor()
        let step = MacStep(action: "AXPress", id: 4, value: "Submit", milestone: 1)
        XCTAssertFalse(monitor.isVerifiedDuplicate(step, stateFingerprint: 1001))
        monitor.recordAction(step, stateFingerprint: 1001, verified: true)
        XCTAssertTrue(monitor.isVerifiedDuplicate(step, stateFingerprint: 1001))
        XCTAssertFalse(monitor.isVerifiedDuplicate(step, stateFingerprint: 1002))
    }

    func testAllowsSafeNavigationActions() {
        var monitor = ProgressMonitor()
        let scroll = MacStep(action: "scrollDown", id: nil, value: "", milestone: 1)
        monitor.recordAction(scroll, stateFingerprint: 42, verified: true)
        XCTAssertFalse(monitor.isVerifiedDuplicate(scroll, stateFingerprint: 42))
    }

    func testDetectsOscillationAndStall() {
        var monitor = ProgressMonitor()
        XCTAssertTrue(monitor.recordObservation(100))
        XCTAssertTrue(monitor.recordObservation(200))
        XCTAssertTrue(monitor.recordObservation(100))
        XCTAssertFalse(monitor.recordObservation(200))
        XCTAssertFalse(monitor.recordObservation(100))
        XCTAssertFalse(monitor.recordObservation(200))
        XCTAssertFalse(monitor.recordObservation(100))
        XCTAssertTrue(monitor.isStalled)
    }

    func testEnforcesSameActionRepeatLimit() {
        var monitor = ProgressMonitor()
        let click = MacStep(action: "click", id: 7, value: "Save", milestone: 2)
        XCTAssertFalse(monitor.exceedsRepeatLimit(click, stateFingerprint: 55))
        monitor.recordAction(click, stateFingerprint: 55, verified: false)
        XCTAssertFalse(monitor.exceedsRepeatLimit(click, stateFingerprint: 55))
        monitor.recordAction(click, stateFingerprint: 55, verified: false)
        XCTAssertTrue(monitor.exceedsRepeatLimit(click, stateFingerprint: 55))
    }

    func testUserCorrectionResetsMonitor() {
        var monitor = ProgressMonitor()
        let click = MacStep(action: "click", id: 3, value: "Old", milestone: 1)
        monitor.recordObservation(10)
        monitor.recordObservation(10)
        monitor.recordObservation(10)
        monitor.recordObservation(10)
        monitor.recordObservation(10)
        monitor.recordAction(click, stateFingerprint: 10, verified: false)
        monitor.recordAction(click, stateFingerprint: 10, verified: false)
        XCTAssertTrue(monitor.isStalled)
        XCTAssertTrue(monitor.exceedsRepeatLimit(click, stateFingerprint: 10))
        monitor.invalidateForCorrection()
        XCTAssertFalse(monitor.isStalled)
        XCTAssertEqual(monitor.consecutiveNoProgress, 0)
        XCTAssertFalse(monitor.exceedsRepeatLimit(click, stateFingerprint: 10))
    }

    func testObservationCacheReuseAndInvalidation() {
        var cache = ObservationCache(mapTTL: .milliseconds(500), ocrTTL: .seconds(10))
        let t0 = ContinuousClock.now
        let map = ControlMap(pid: 999, name: "Notes", window: nil, nodes: [], limited: false, windowTitle: "Sprint Plan")
        cache.storeMap(map, expandedMenu: nil, now: t0)
        let hit = cache.validMap(for: 999, expandedMenu: nil, now: t0 + .milliseconds(200))
        XCTAssertEqual(hit?.name, "Notes")
        XCTAssertEqual(hit?.windowTitle, "Sprint Plan")
        XCTAssertEqual(cache.mapHits, 1)
        XCTAssertNil(cache.validMap(for: 999, expandedMenu: "File", now: t0 + .milliseconds(200)))
        XCTAssertNil(cache.validMap(for: 999, expandedMenu: nil, now: t0 + .milliseconds(900)))
        cache.storeMap(map, expandedMenu: nil, now: t0)
        cache.invalidateMap()
        XCTAssertNil(cache.validMap(for: 999, expandedMenu: nil, now: t0 + .milliseconds(10)))
    }

    func testOCRCacheReuseByContentDigest() {
        var cache = ObservationCache(mapTTL: .milliseconds(500), ocrTTL: .seconds(10))
        let t0 = ContinuousClock.now
        let frameA = Data("synthetic-window-frame-v1".utf8)
        let frameB = Data("synthetic-window-frame-v2".utf8)
        cache.storeOCR(["Invoice #104", "Total: $42.00"], for: frameA, now: t0)
        XCTAssertEqual(cache.validOCR(for: frameA, now: t0 + .seconds(2)), ["Invoice #104", "Total: $42.00"])
        XCTAssertEqual(cache.ocrHits, 1)
        XCTAssertNil(cache.validOCR(for: frameB, now: t0 + .seconds(2)))
        XCTAssertNil(cache.validOCR(for: frameA, now: t0 + .seconds(12)))
    }

    func testFailureClassifierDistinguishesRootCauses() {
        let click = MacStep(action: "clickPoint", id: nil, value: "", milestone: 1)
        XCTAssertEqual(FailureClassifier.classify(CommandProblem("Enable SeaDive in Privacy & Security → Accessibility."), step: click, isAppFocused: true), .permissionDenied)
        XCTAssertEqual(FailureClassifier.classify(CommandProblem("A protected or system prompt in Safari needs you."), step: click, isAppFocused: true), .protectedPrompt)
        XCTAssertEqual(FailureClassifier.classify(CommandProblem("The control changed."), step: click, isAppFocused: false), .focusLost)
        XCTAssertEqual(FailureClassifier.classify(CommandProblem("The selected region is off screen."), step: click, isAppFocused: true), .coordinatesInvalid)
        XCTAssertEqual(FailureClassifier.classify(CommandProblem("The control changed."), step: click, isAppFocused: true), .targetChanged)
        XCTAssertEqual(FailureClassifier.classify(CommandProblem("Unknown control in window."), step: click, isAppFocused: true), .targetMissing)
    }

    func testLocalRecoveryBeforeDecisionModel() {
        let unchanged = RecoveryEvidence(
            issue: .noVisibleChange, partialMap: false, hasImage: false, retried: false
        )
        XCTAssertEqual(LocalRecoveryAdvisor.evaluate(evidence: unchanged, lastFailureCategory: .focusLost, isAppFocused: false, consecutiveNoProgress: 1, hasAlternativeMethod: false), .refocusTargetApp)
        if case .askUserIntervention = LocalRecoveryAdvisor.evaluate(evidence: unchanged, lastFailureCategory: .protectedPrompt, isAppFocused: true, consecutiveNoProgress: 1, hasAlternativeMethod: false) {} else {
            XCTFail("Expected askUserIntervention for protectedPrompt")
        }
        if case .askUserIntervention = LocalRecoveryAdvisor.evaluate(evidence: unchanged, lastFailureCategory: nil, isAppFocused: true, consecutiveNoProgress: ProgressMonitor.noProgressLimit, hasAlternativeMethod: false) {} else {
            XCTFail("Expected askUserIntervention on stall")
        }
        XCTAssertEqual(LocalRecoveryAdvisor.evaluate(evidence: unchanged, lastFailureCategory: .unknown, isAppFocused: true, consecutiveNoProgress: 1, hasAlternativeMethod: false), .consultDecisionModel)
    }

    @MainActor
    func testCommandCenterCancelResetsState() {
        let center = CommandCenter(observeWorkspace: false)
        center.cancel(reason: "Test cancel")
        XCTAssertFalse(center.busy)
        XCTAssertFalse(center.isPaused)
        XCTAssertEqual(center.execution.phase, .ready)
        XCTAssertTrue(center.execution.originalRequest.isEmpty)
    }

    func testLauncherClickVsDragThreshold() {
        let start = CGPoint(x: 500, y: 300)
        XCTAssertFalse(LauncherGeometry.isDrag(start: start, current: CGPoint(x: 502, y: 301)))
        XCTAssertTrue(LauncherGeometry.isDrag(start: start, current: CGPoint(x: 504, y: 300)))
    }

    @MainActor
    func testLauncherSettingsPersistence() {
        let suiteName = "com.seadive.test.launcher.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = FloatingLauncherSettings(defaults: defaults)
        settings.enabled = false
        settings.size = .large
        settings.expanded = true
        let screen = CGRect(x: 0, y: 25, width: 1728, height: 1080)
        let record = LauncherGeometry.record(origin: CGPoint(x: 1500, y: 200), size: CGSize(width: 64, height: 64), in: [screen])
        settings.savePosition(record)

        let reloaded = FloatingLauncherSettings(defaults: defaults)
        XCTAssertFalse(reloaded.enabled)
        XCTAssertEqual(reloaded.size, .large)
        XCTAssertTrue(reloaded.expanded)
        XCTAssertEqual(reloaded.loadPosition(), record)
    }

    func testLauncherMultiMonitorAndDisconnectRecovery() {
        let primary = CGRect(x: 0, y: 25, width: 1512, height: 920)
        let leftExternal = CGRect(x: -2560, y: 0, width: 2560, height: 1415)
        let size = CGSize(width: 52, height: 52)
        let desired = CGPoint(x: -400, y: 700)
        let saved = LauncherGeometry.record(origin: desired, size: size, in: [primary, leftExternal])
        XCTAssertEqual(LauncherGeometry.restore(saved, size: size, in: [primary, leftExternal]), desired)

        let recovered = LauncherGeometry.restore(saved, size: size, in: [primary])
        XCTAssertTrue(primary.contains(CGRect(origin: recovered, size: size)))
    }

    func testLauncherScreenResolutionChangeAdaptation() {
        let hiRes = CGRect(x: 0, y: 25, width: 2560, height: 1415)
        let compactRes = CGRect(x: 0, y: 25, width: 1280, height: 775)
        let size = CGSize(width: 52, height: 52)
        let saved = LauncherGeometry.record(origin: CGPoint(x: 2450, y: 700), size: size, in: [hiRes])
        let adapted = LauncherGeometry.restore(saved, size: size, in: [compactRes])
        XCTAssertTrue(compactRes.contains(CGRect(origin: adapted, size: size)))
        XCTAssertGreaterThan(adapted.x, compactRes.midX)
    }

    func testLauncherVisualStateMapping() {
        XCTAssertEqual(LauncherVisualState.from(phase: .ready, voiceStatus: .off, hasError: false), .ready)
        XCTAssertEqual(LauncherVisualState.from(phase: .ready, voiceStatus: .listening, hasError: false), .listening)
        XCTAssertEqual(LauncherVisualState.from(phase: .executing, voiceStatus: .off, hasError: false), .executing)
        XCTAssertEqual(LauncherVisualState.from(phase: .paused, voiceStatus: .off, hasError: false), .paused)
        XCTAssertEqual(LauncherVisualState.from(phase: .needsUserIntervention, voiceStatus: .off, hasError: false), .needsAttention)
        XCTAssertEqual(LauncherVisualState.from(phase: .error, voiceStatus: .off, hasError: false), .error)
    }

    func testVoicePanelPositionPersistenceAndClamping() {
        let suiteName = "com.seadive.test.voicepanel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let primary = CGRect(x: 0, y: 25, width: 1512, height: 920)
        let secondary = CGRect(x: 1512, y: 0, width: 1920, height: 1055)
        let size = CGSize(width: 354, height: 56)

        let defaultOrigin = VoicePanelGeometry.restoreOrigin(saved: nil, size: size, in: [primary])
        XCTAssertEqual(defaultOrigin.x, (primary.midX - size.width / 2).rounded())
        XCTAssertEqual(defaultOrigin.y, (primary.maxY - size.height - 12).rounded())

        let moved = CGPoint(x: 1800, y: 420)
        let record = LauncherGeometry.record(origin: moved, size: size, in: [primary, secondary])
        VoicePanelGeometry.savePosition(record, to: defaults)
        let loaded = VoicePanelGeometry.loadPosition(from: defaults)
        XCTAssertEqual(loaded, record)
        XCTAssertEqual(VoicePanelGeometry.restoreOrigin(saved: loaded, size: size, in: [primary, secondary]), moved)

        let recovered = VoicePanelGeometry.restoreOrigin(saved: loaded, size: size, in: [primary])
        XCTAssertTrue(primary.contains(CGRect(origin: recovered, size: size)))
    }

    func testCapturePermissionErrorDetection() {
        let declined = NSError(domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain", code: -3801, userInfo: [NSLocalizedDescriptionKey: "The user declined TCCs for application, window, display capture"])
        XCTAssertTrue(DisplayCapture.isPermissionError(declined))
        let generic = NSError(domain: NSPOSIXErrorDomain, code: 5, userInfo: [NSLocalizedDescriptionKey: "I/O error"])
        XCTAssertFalse(DisplayCapture.isPermissionError(generic))
    }

    func testLayaIsDefaultDecisionEngineAndNormalizesEndpoint() throws {
        let settings = DecisionSettings()
        XCTAssertEqual(settings.source, .laya)
        XCTAssertEqual(settings.model, DecisionService.layaDefaultModel)
        XCTAssertEqual(settings.enabled, true)
        XCTAssertEqual(try settings.endpoint(sharedBase: "").path, "/v1/systemone")

        var withV1 = settings
        withV1.gateway = DecisionService.layaDefaultBaseURL + "/v1"
        XCTAssertEqual(try withV1.endpoint(sharedBase: "").path, "/v1/systemone")

        var alreadyFull = settings
        alreadyFull.gateway = DecisionService.layaDefaultBaseURL + "/v1/systemone"
        XCTAssertEqual(try alreadyFull.endpoint(sharedBase: "").path, "/v1/systemone")

        let legacy = DecisionSettings(enabled: true, model: "typesafe/jev-latest", service: nil, gateway: nil)
        let migrated = legacy.migratingLegacyDefault()
        XCTAssertEqual(migrated.source, .laya)
        XCTAssertEqual(migrated.model, DecisionService.layaDefaultModel)
        XCTAssertEqual(migrated.gateway, DecisionService.layaDefaultBaseURL)
    }

    func testLayaConnectionRequiresNoLocalKeyAndRespectsAbstain() throws {
        let settings = DecisionSettings()
        let connection = try DecisionConnection(
            settings: settings,
            provider: .compatible,
            baseURL: DecisionService.layaDefaultBaseURL + "/v1",
            planner: "qwen4-fast",
            sharedKey: "",
            separateKey: ""
        )
        XCTAssertEqual(connection.source, .laya)
        XCTAssertEqual(connection.endpointURL.path, "/v1/systemone")

        let normalPayload = Data(#"{"answers":{"next":{"choice":"replan","confidence":0.91,"abstain":false}}}"#.utf8)
        XCTAssertEqual(try DecisionConnection.decodeRoute(from: normalPayload, source: .laya), .replan)

        let abstainedPayload = Data(#"{"answers":{"next":{"choice":"replan","confidence":0.42,"abstain":true,"route":"review"}}}"#.utf8)
        XCTAssertEqual(try DecisionConnection.decodeRoute(from: abstainedPayload, source: .laya), .inspect)
    }

    func testLayaAddonScriptsResolveToExecutableFiles() throws {
        for name in ["setup-laya.sh", "run-laya.sh"] {
            let script = try XCTUnwrap(LayaAddonManager.scriptURL(name))
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: script.path), script.path)
        }
    }
}
