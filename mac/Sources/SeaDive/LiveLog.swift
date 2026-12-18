import Combine
import Foundation

/// Local wall-clock bounds of a phrase, independent of model and UI latency.
/// Some partial results have no segment timings. Mark those times as estimates.
struct SpeechTimecode: Codable, Equatable, Sendable {
    let sequence: Int
    let start: Date
    let end: Date
    let estimated: Bool

    static func make(sequence: Int, origin: Date, first: Date, now: Date,
                     range: Range<TimeInterval>?) -> SpeechTimecode {
        if let range, range.lowerBound.isFinite, range.upperBound.isFinite,
           range.lowerBound >= 0, !range.isEmpty, range.upperBound <= 120 {
            return SpeechTimecode(sequence: sequence, start: origin + range.lowerBound,
                                  end: origin + range.upperBound, estimated: false)
        }
        return SpeechTimecode(sequence: sequence, start: first, end: max(now, first), estimated: true)
    }

    private static let clock: DateFormatter = {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss.SSS"
        return clock
    }()
    var sequenceLabel: String { String(format: "%04d", sequence) }
    var label: String { sequenceLabel + "   " + span }
    var span: String {
        "\(Self.clock.string(from: start)) – \(Self.clock.string(from: end))" +
            (estimated ? "  ·  approximate" : "")
    }
}

/// One ordered, memory-only stream shared by every panel in this instance of the app.
@MainActor
final class LiveLog: ObservableObject {
    enum Kind: String, CaseIterable {
        case session = "Session", voice = "Voice", input = "Input", decision = "Decision"
        case action = "Action", response = "Response", model = "Model", error = "Error"
    }

    struct Entry: Identifiable {
        let id: Int
        let timestamp: Date
        let kind: Kind
        let title: String
        let detail: String
        let trace: Int?
        let context: [String]
        let speech: SpeechTimecode?
    }

    @Published private(set) var entries: [Entry] = []
    private var sequence = 0
    private var traceID = 0
    private var speechID = 0
    var currentKey: (() -> String)?
    var currentDecisionKey: (() -> String)?

    func nextTrace() -> Int {
        traceID += 1
        return traceID
    }

    func nextSpeech() -> Int {
        speechID += 1
        return speechID
    }

    /// One row per utterance. A final revision supersedes all interim hypotheses.
    var transcript: [Entry] {
        var seen = Set<Int>()
        return entries.reversed().filter { entry in
            guard let seq = entry.speech?.sequence else { return false }
            return seen.insert(seq).inserted
        }.reversed()
    }

    func record(_ kind: Kind, _ title: String, _ detail: String = "", trace: Int? = nil,
                redacting secret: String = "", context: [String] = [], speech: SpeechTimecode? = nil) {
        let keys = [secret, currentKey?() ?? "", currentDecisionKey?() ?? ""].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        sequence += 1
        let entry = Entry(id: sequence, timestamp: Date(), kind: kind,
                          title: Self.sanitize(title, keys: keys),
                          detail: Self.sanitize(detail, keys: keys), trace: trace,
                          context: (speech.map { [$0.label] } ?? []) + context.map { Self.sanitize($0, keys: keys) },
                          speech: speech)
        if entries.count >= 500 { entries.removeFirst() }
        entries.append(entry)
    }

    func clear() { entries.removeAll() }

    func related(to entry: Entry) -> [Entry] {
        guard let id = entry.trace else { return [entry] }
        return entries.filter { $0.trace == id }
    }

    func text(for entries: [Entry]) -> String {
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return entries.map { event in
            let tag = event.trace.map { " #\($0)" } ?? ""
            let body = event.detail.isEmpty ? "" : " — " + event.detail
            let context = event.context.isEmpty ? "" : " · " + event.context.joined(separator: " · ")
            return "\(clock.string(from: event.timestamp)) [\(event.kind.rawValue)\(tag)] \(event.title)\(body)\(context)"
        }.joined(separator: "\n")
    }

    // Redact before publishing. Treat the log as sensitive even after these substitutions.
    nonisolated static func sanitize(_ raw: String, keys: [String], byteLimit: Int = 16384) -> String {
        var text = raw
        for key in keys where !key.isEmpty {
            text = text.replacingOccurrences(of: key, with: "[redacted]")
        }
        for (pattern, replacement) in [
            (#"(?i)\b(https?://)[^/\s@]+@"#, "$1[redacted]@"),
            (#"(?i)\b(https?://[^\s?#]+)[?#]\S+"#, "$1?[redacted]"),
            (#"(?i)\b(bearer\s+|(?:api[_ -]?key|password|token)\s*[:=]\s*)[^\s,;]+"#, "$1[redacted]"),
            (#"(?i)\b(?:sk|sess)-[A-Za-z0-9_-]{8,}"#, "[redacted]"),
            (#"(?i)\b(?:access_token|refresh_token|id_token|client_secret|x-api-key)["']?\s*[:=]\s*["']?[^\s,;}"']+"#, "[redacted]"),
            (#"\beyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#, "[redacted]"),
            (#"(?is)^((?:please +)?type +)["“].*?(?:["”] +into +(.+)|$)"#, "$1[hidden] $2")
        ] {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text.utf8.count > byteLimit ? String(decoding: text.utf8.prefix(byteLimit), as: UTF8.self) + "…" : text
    }
}
