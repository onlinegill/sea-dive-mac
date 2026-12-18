import Foundation

/// An explicit time interval in the user's instructions is different from
/// waiting briefly for an app to load. Only a matching plan step can start it.
struct RequestedDelay {
    let step: Int
    let milliseconds: Int
    let start: ContinuousClock.Instant

    var deadline: ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    // A later proposal (even "done") cannot start the clock for a draft or
    // marker that the agent hasn't produced. Launch and read steps can be
    // satisfied by inspecting an already-open document with no separate input.
    func missingPrerequisite(in checklist: TaskChecklist) -> Int? {
        checklist.items.first {
            $0.step < step && ($0.check == .write || $0.check == .highlight) &&
                ($0.state == .pending || $0.state == .blocked)
        }?.step
    }

    func secondsLeft(at now: ContinuousClock.Instant = .now) -> Int {
        let remaining = now.duration(to: deadline).components
        return max(0, Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
    }

    private static let interval = try! NSRegularExpression(
        pattern: #"(?i)\b(?:wait|pause|hold|delay)(?:\s+(?:there|here|on))?(?:\s+for)?(?:\s+(?:about|exactly|at least))?\s+(\d+(?:\.\d+)?|[a-z]+(?:[ -][a-z]+){0,2}?)\s*(milliseconds?|ms|seconds?|secs?|s|minutes?|mins?)\b"#)

    private static func intervals(in words: String, title: Bool) -> [Int] {
        let phrase = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(phrase.startIndex..., in: phrase)
        return interval.matches(in: phrase, range: range).compactMap { match in
            guard !title || match.range.location == 0, let full = Range(match.range, in: phrase),
                  let value = Range(match.range(at: 1), in: phrase),
                  let unit = Range(match.range(at: 2), in: phrase) else { return nil }
            let before = String(phrase[..<full.lowerBound].suffix(18))
            guard before.range(of: #"(?:don't|don’t|never|do not|no need to)\s+$"#, options: .regularExpression) == nil else { return nil }
            // A time limit on a condition is not a mandatory delay.
            if phrase[full.upperBound...].prefix(16).range(of: #"^\s+(?:for|until|or until|while)\b"#,
                                                            options: .regularExpression) != nil { return nil }
            let amount = String(phrase[value])
            let number: Double
            if let digits = Double(amount) {
                number = digits
            } else {
                let words = NumberFormatter()
                words.locale = Locale(identifier: "en_US")
                words.numberStyle = .spellOut
                guard let parsed = words.number(from: amount) else { return nil }
                number = parsed.doubleValue
            }
            let name = phrase[unit]
            let factor = name.hasPrefix("min") ? 60_000.0 : name.hasPrefix("s") ? 1000.0 : 1.0
            let result = number * factor
            guard result.isFinite, (1...1_800_000).contains(result) else { return nil }
            return Int(result.rounded(.up))
        }
    }

    static func duration(title: String, request: String) -> Int? {
        let planned = intervals(in: title, title: true)
        guard planned.count == 1, let ms = planned.first,
              intervals(in: request, title: false).contains(ms) else { return nil }
        return ms
    }

    static func due(before proposal: MacStep, progress: TaskProgress, request: String,
                    now: ContinuousClock.Instant = .now) -> Self? {
        guard proposal.action != "ask" else { return nil }
        let through = proposal.action == "done" ? progress.steps.count : (proposal.milestone ?? progress.index + 1)
        for item in progress.checklist.items where item.step <= through && item.check == .result && item.state != .verified {
            guard let ms = duration(title: progress.steps[item.step - 1], request: request) else { continue }
            return Self(step: item.step, milliseconds: ms, start: now)
        }
        return nil
    }
}
