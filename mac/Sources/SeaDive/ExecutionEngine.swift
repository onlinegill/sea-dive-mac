import AppKit
import CryptoKit
import Foundation

/// High-level execution phase surfaced to the floating launcher, HUD, and logs.
enum ExecutionPhase: String, Codable, Equatable, Sendable {
    case ready = "Ready"
    case listening = "Listening"
    case inspecting = "Inspecting"
    case planning = "Planning"
    case executing = "Executing"
    case waiting = "Waiting"
    case retrying = "Retrying"
    case paused = "Paused"
    case needsUserIntervention = "Needs input"
    case error = "Error"

    var isActiveWork: Bool {
        switch self {
        case .inspecting, .planning, .executing, .waiting, .retrying:
            return true
        case .ready, .listening, .paused, .needsUserIntervention, .error:
            return false
        }
    }
}

/// Root-cause category for a failed interaction so recovery chooses a targeted
/// fix instead of blindly retrying the same click or burning model requests.
enum FailureCategory: String, Codable, Equatable, Sendable {
    case targetMissing = "Target control missing"
    case targetChanged = "Target control changed"
    case coordinatesInvalid = "Coordinates no longer match"
    case focusLost = "Application focus lost"
    case permissionDenied = "Permission required"
    case interactionRejected = "Interaction rejected"
    case windowUnavailable = "Window unavailable"
    case protectedPrompt = "Protected prompt"
    case timeout = "Action timed out"
    case unknown = "Interaction failed"

    var requiresUserIntervention: Bool {
        switch self {
        case .permissionDenied, .protectedPrompt:
            return true
        default:
            return false
        }
    }

    var shouldTryLocalRefocus: Bool {
        self == .focusLost
    }
}

/// Five-state action outcome model so the engine never confuses an unverified
/// dispatch with a clean failure or a verified success.
enum ActionOutcomeState: Equatable, Sendable {
    case notAttempted
    case dispatchedUnverified(detail: String)
    case failed(category: FailureCategory, reason: String)
    case succeeded(evidence: String)
    case needsUserIntervention(reason: String)

    var isTerminalForRetry: Bool {
        switch self {
        case .succeeded, .needsUserIntervention:
            return true
        case .notAttempted, .dispatchedUnverified, .failed:
            return false
        }
    }
}

/// Authoritative snapshot of what SeaDive is currently doing.
struct ExecutionSnapshot: Equatable, Sendable {
    var originalRequest: String = ""
    var activeAppName: String = ""
    var activeWindowTitle: String = ""
    var currentStepIndex: Int = 0
    var totalSteps: Int = 0
    var currentStepTitle: String = ""
    var verifiedSteps: Int = 0
    var phase: ExecutionPhase = .ready
    var activity: String = ""
    var retryReason: String? = nil
    var interventionReason: String? = nil
    var isPaused: Bool = false
    var modelRequests: Int = 0
    var observationCacheHits: Int = 0
    var ocrReuses: Int = 0
    var lastActionState: ActionOutcomeState = .notAttempted

    var hasActiveTask: Bool {
        !originalRequest.isEmpty && phase != .ready
    }

    var targetSummary: String {
        if activeAppName.isEmpty { return "" }
        if activeWindowTitle.isEmpty || activeWindowTitle == activeAppName {
            return activeAppName
        }
        return "\(activeAppName) · \(activeWindowTitle)"
    }

    var stepSummary: String {
        guard totalSteps > 0 else { return "" }
        return "Step \(min(currentStepIndex + 1, totalSteps)) of \(totalSteps)"
    }

    var verifiedSummary: String {
        guard totalSteps > 0 else { return "" }
        return "\(verifiedSteps)/\(totalSteps) verified"
    }
}

/// Classifies local and Accessibility errors into actionable failure categories.
enum FailureClassifier {
    static func classify(_ error: Error, step: MacStep?, isAppFocused: Bool) -> FailureCategory {
        if let unack = error as? UnacknowledgedControl {
            return unack.wasRejected ? .interactionRejected : .timeout
        }
        let message = error.localizedDescription.lowercased()
        if message.contains("accessibility") && (message.contains("enable") || message.contains("allow") || message.contains("permission")) {
            return .permissionDenied
        }
        if message.contains("screen recording") && message.contains("access") {
            return .permissionDenied
        }
        if message.contains("protected") || message.contains("password manager") || message.contains("system prompt") {
            return .protectedPrompt
        }
        if !isAppFocused || message.contains("lost focus") || message.contains("target app changed") || message.contains("regain focus") {
            return .focusLost
        }
        if message.contains("off screen") || message.contains("invalid point") || message.contains("reviewed location") || message.contains("selected region") {
            return .coordinatesInvalid
        }
        if message.contains("target changed") || message.contains("field changed") || message.contains("control changed") || message.contains("window changed") {
            return .targetChanged
        }
        if message.contains("unknown control") || message.contains("missing from the current window") || message.contains("no visible control") || message.contains("obscured") {
            return .targetMissing
        }
        if message.contains("no active window") || message.contains("window") && (message.contains("closed") || message.contains("unavailable") || message.contains("minimized")) {
            return .windowUnavailable
        }
        if message.contains("rejected") || message.contains("didn't acknowledge") || message.contains("didn’t acknowledge") {
            return .interactionRejected
        }
        if let step, step.movesPointer && message.contains("region") {
            return .coordinatesInvalid
        }
        return .unknown
    }
}

/// Local recovery decision evaluated BEFORE spending a Jev or planner model call.
enum LocalRecoveryDecision: Equatable, Sendable {
    case refocusTargetApp
    case askUserIntervention(String)
    case skipRedundantAction(String)
    case waitLocally(milliseconds: Int, guidance: String)
    case usePlannerDirectly(guidance: String)
    case consultDecisionModel
}

/// Resolves straightforward recovery cases using local evidence so we only call
/// Jev or the task model when it adds real value.
enum LocalRecoveryAdvisor {
    static func evaluate(
        evidence: RecoveryEvidence,
        lastFailureCategory: FailureCategory?,
        isAppFocused: Bool,
        consecutiveNoProgress: Int,
        hasAlternativeMethod: Bool
    ) -> LocalRecoveryDecision {
        if let category = lastFailureCategory {
            if category.requiresUserIntervention {
                return .askUserIntervention(category.rawValue)
            }
            if category == .focusLost && !isAppFocused {
                return .refocusTargetApp
            }
            if category == .interactionRejected && hasAlternativeMethod {
                return .usePlannerDirectly(guidance: "Previous method was rejected; use an alternate advertised control method.")
            }
            if category == .coordinatesInvalid {
                return .usePlannerDirectly(guidance: "Coordinates did not match the live window; re-check controls or request a fresh view.")
            }
        }

        if consecutiveNoProgress >= ProgressMonitor.noProgressLimit {
            return .askUserIntervention("No measurable progress after \(consecutiveNoProgress) consecutive attempts on the same state.")
        }

        if evidence.issue == .noWindow && !evidence.retried {
            return .waitLocally(milliseconds: 500, guidance: "Waited briefly for the newly opened window to appear.")
        }

        if evidence.issue == .noMenuItems && !evidence.retried {
            return .usePlannerDirectly(guidance: "That menu exposed no items; inspect a different menu or use an on-screen control.")
        }

        return .consultDecisionModel
    }
}

/// Tracks state fingerprints and action signatures to detect thrashing,
/// A->B->A->B oscillation, and repeated no-progress loops early.
struct ProgressMonitor: Equatable, Sendable {
    static let noProgressLimit = 4
    static let maxSameActionRepeats = 2

    struct ActionSignature: Hashable, Sendable {
        let action: String
        let targetID: Int?
        let valueHash: Int
        let stateFingerprint: Int
    }

    private(set) var recentFingerprints: [Int] = []
    private(set) var consecutiveNoProgress: Int = 0
    private var attemptedInState: [ActionSignature: Int] = [:]
    private var verifiedActions: Set<ActionSignature> = []

    mutating func reset() {
        recentFingerprints.removeAll()
        consecutiveNoProgress = 0
        attemptedInState.removeAll()
        verifiedActions.removeAll()
    }

    mutating func invalidateForCorrection() {
        consecutiveNoProgress = 0
        attemptedInState.removeAll()
    }

    /// Record an observed UI fingerprint. Returns `true` if measurable progress
    /// occurred (a genuinely new state rather than unchanged or oscillating).
    @discardableResult
    mutating func recordObservation(_ fingerprint: Int, pixelsChanged: Bool = false) -> Bool {
        if pixelsChanged {
            consecutiveNoProgress = 0
            recentFingerprints.append(fingerprint)
            if recentFingerprints.count > 12 { recentFingerprints.removeFirst() }
            return true
        }
        let unchanged = recentFingerprints.last == fingerprint
        let oscillating = isOscillating(next: fingerprint)
        recentFingerprints.append(fingerprint)
        if recentFingerprints.count > 12 { recentFingerprints.removeFirst() }

        if unchanged || oscillating {
            consecutiveNoProgress += 1
            return false
        } else {
            consecutiveNoProgress = 0
            return true
        }
    }

    func isOscillating(next fingerprint: Int) -> Bool {
        // Detects A -> B -> A -> B cycles (length 2 oscillation).
        guard recentFingerprints.count >= 3 else { return false }
        let n = recentFingerprints.count
        return recentFingerprints[n - 2] == fingerprint &&
               recentFingerprints[n - 3] == recentFingerprints[n - 1] &&
               recentFingerprints[n - 1] != fingerprint
    }

    var isStalled: Bool {
        consecutiveNoProgress >= Self.noProgressLimit
    }

    static func signature(for step: MacStep, stateFingerprint: Int) -> ActionSignature {
        var hasher = Hasher()
        hasher.combine(step.value)
        return ActionSignature(
            action: step.action,
            targetID: step.id,
            valueHash: hasher.finalize(),
            stateFingerprint: stateFingerprint
        )
    }

    func isVerifiedDuplicate(_ step: MacStep, stateFingerprint: Int) -> Bool {
        guard !["wait", "view", "inspectMenu", "done", "ask", "scrollDown", "scrollUp"].contains(step.action) else {
            return false
        }
        let sig = Self.signature(for: step, stateFingerprint: stateFingerprint)
        return verifiedActions.contains(sig)
    }

    func exceedsRepeatLimit(_ step: MacStep, stateFingerprint: Int) -> Bool {
        guard !["wait", "done", "ask", "scrollDown", "scrollUp"].contains(step.action) else {
            return false
        }
        let sig = Self.signature(for: step, stateFingerprint: stateFingerprint)
        return (attemptedInState[sig] ?? 0) >= Self.maxSameActionRepeats
    }

    mutating func recordAction(_ step: MacStep, stateFingerprint: Int, verified: Bool) {
        let sig = Self.signature(for: step, stateFingerprint: stateFingerprint)
        attemptedInState[sig, default: 0] += 1
        if verified {
            verifiedActions.insert(sig)
            consecutiveNoProgress = 0
        }
    }
}

/// Short-TTL cache for Accessibility control maps and window OCR results.
/// Prevents redundant AX tree walks and expensive Vision OCR passes when the
/// target window has not mutated since the previous observation.
struct ObservationCache {
    struct MapEntry {
        let pid: pid_t
        let expandedMenu: String?
        let map: ControlMap
        let capturedAt: ContinuousClock.Instant
    }

    struct OCREntry {
        let imageDigest: String
        let recognized: [String]
        let capturedAt: ContinuousClock.Instant
    }

    let mapTTL: Duration
    let ocrTTL: Duration
    private var cachedMap: MapEntry?
    private var cachedOCR: OCREntry?
    private(set) var mapHits: Int = 0
    private(set) var ocrHits: Int = 0

    init(mapTTL: Duration = .milliseconds(900), ocrTTL: Duration = .seconds(15)) {
        self.mapTTL = mapTTL
        self.ocrTTL = ocrTTL
    }

    mutating func invalidateMap() {
        cachedMap = nil
    }

    mutating func invalidateAll() {
        cachedMap = nil
        cachedOCR = nil
    }

    mutating func validMap(for pid: pid_t, expandedMenu: String?, now: ContinuousClock.Instant = .now) -> ControlMap? {
        guard let entry = cachedMap,
              entry.pid == pid,
              entry.expandedMenu == expandedMenu,
              entry.capturedAt.duration(to: now) <= mapTTL else {
            return nil
        }
        mapHits += 1
        return entry.map
    }

    mutating func storeMap(_ map: ControlMap, expandedMenu: String?, now: ContinuousClock.Instant = .now) {
        guard map.pid != 0 else { return }
        cachedMap = MapEntry(pid: map.pid, expandedMenu: expandedMenu, map: map, capturedAt: now)
    }

    static func digest(of data: Data) -> String {
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    mutating func validOCR(for imageData: Data, now: ContinuousClock.Instant = .now) -> [String]? {
        let key = Self.digest(of: imageData)
        guard let entry = cachedOCR,
              entry.imageDigest == key,
              entry.capturedAt.duration(to: now) <= ocrTTL else {
            return nil
        }
        ocrHits += 1
        return entry.recognized
    }

    mutating func storeOCR(_ recognized: [String], for imageData: Data, now: ContinuousClock.Instant = .now) {
        cachedOCR = OCREntry(imageDigest: Self.digest(of: imageData), recognized: recognized, capturedAt: now)
    }
}
