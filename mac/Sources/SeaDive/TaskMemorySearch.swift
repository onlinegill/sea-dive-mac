import CryptoKit
import Foundation
import NaturalLanguage

enum MemoryMatch: String, CaseIterable {
    case smart = "Related"
    case exact = "Exact phrase"
}

/// On-device only. The text index exists in RAM. Sentence vectors, when
/// available, are stored inside the same authenticated box as the text.
final class MemoryLanguage {
    private lazy var sentences = NLEmbedding.sentenceEmbedding(for: .english)
    private lazy var words = NLEmbedding.wordEmbedding(for: .english)
    private let enabled: Bool
    init(enabled: Bool) { self.enabled = enabled }

    func entry(_ record: TaskMemoryRecord) -> IndexedTask {
        guard enabled, record.state != .unfinished, let model = sentences,
              let vector = model.vector(for: record.semanticText) else {
            return IndexedTask(record: record, embedding: nil, revision: nil)
        }
        let values = vector.map(Float.init)
        return IndexedTask(record: record, embedding: values.withUnsafeBytes { Data($0) },
                           revision: model.revision)
    }

    func vector(_ phrase: String) -> (Int, [Float])? {
        guard enabled, let model = sentences, let values = model.vector(for: String(phrase.prefix(480)))
        else { return nil }
        return (model.revision, values.map(Float.init))
    }

    func related(to terms: [String]) -> Set<String> {
        guard enabled, let words else { return [] }
        var result = Set<String>()
        for term in terms.prefix(5) where term.count >= 3 && words.contains(term) {
            for (token, distance) in words.neighbors(for: term, maximumCount: 10) where distance < 1.0 {
                result.insert(token)
            }
        }
        return result.subtracting(terms)
    }
}

struct MemoryQuery {
    private let needle: String
    private let terms: Set<String>
    private let related: Set<String>
    private let embedding: (Int, [Float])?
    private let mode: MemoryMatch
    private let dates: DateInterval?
    private let allowedStates: Set<TaskMemoryRecord.State>?
    private let explicitlyRecent: Bool
    let wantsRecent: Bool

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let fillers: Set<String> = Set("""
        a an and are at as be by can could did do does doing done for from go have had he here hey how i in into
        is it its just last let like me my now of on or our please recently she should show so some tell than that
        the then there these they this those to up us was we were what when where which who why will with would you your
        about ago ask asked asking before earlier previous previously remember recall resume continue keep going try again
        back find bring pull yesterday today week month night said say saying session sessions history talk talked discuss discussed conversation conversations thing things task tasks time
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func tokens(_ text: String) -> [String] {
        normalized(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { !fillers.contains($0) && ($0.count > 1 || $0.first?.isNumber == true) }
    }

    /// Do not send a search result for an unrelated new command merely because
    /// the app name matches. A manually selected memory is handled separately.
    static func asksForHistory(_ request: String) -> Bool {
        let text = normalized(request)
        return explicitHistory(text) || text.range(of: #"\b(?:earlier|previous(?:ly)?|last (?:time|night|week|task|conversation|session)|yesterday|remember|recall|continue|resume|keep going|try (?:again|now)|what (?:did|was|were)|where (?:did|was|were)|(?:we|i|you) (?:said|discussed|asked|wrote|made|started|left|talked|saved|found|opened|played)|same (?:one|app|task|game|document|note|report)|that (?:one|task|game|report|document|note)|(?:play|finish|edit|summarize|summarise|read|open|change) (?:the game|it|that)|\d{4}-\d\d-\d\d)\b"#,
                          options: .regularExpression) != nil
    }

    // “What was that?” may be about a live window. A vague pronoun
    // never justifies sharing unrelated old tasks with the provider.
    static func explicitHistory(_ request: String) -> Bool {
        normalized(request).range(of: #"\b(?:last (?:time|night|week|month|task|conversation|session)|yesterday|previous (?:tasks?|conversation|session)|(?:my|our|earlier) (?:tasks?|requests?|conversation|history)|(?:we|i|you) (?:said|say|discuss(?:ed)?|ask(?:ed)?|wrote|write|talk(?:ed)?|decide(?:d)?|worked? on)|\d{4}-\d\d-\d\d)\b"#,
                                  options: .regularExpression) != nil
    }

    private static func timeRange(_ text: String, _ now: Date, _ calendar: Calendar) -> DateInterval? {
        let day = calendar.startOfDay(for: now)
        if text.contains("yesterday") || text.contains("last night"), let start = calendar.date(byAdding: .day, value: -1, to: day) {
            return DateInterval(start: start, end: day)
        } else if text.contains("today") {
            return calendar.dateInterval(of: .day, for: now)
        } else if text.contains("last week"), let start = calendar.date(byAdding: .weekOfYear, value: -1, to: day) {
            return calendar.dateInterval(of: .weekOfYear, for: start)
        } else if text.contains("last month"), let start = calendar.date(byAdding: .month, value: -1, to: day) {
            return calendar.dateInterval(of: .month, for: start)
        }
        if let range = text.range(of: #"\b\d{4}-\d\d-\d\d\b"#, options: .regularExpression) {
            let format = DateFormatter()
            format.calendar = calendar
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = calendar.timeZone
            format.dateFormat = "yyyy-MM-dd"
            if let date = format.date(from: String(text[range])) { return calendar.dateInterval(of: .day, for: date) }
        }
        return nil
    }

    init(_ words: String, mode: MemoryMatch, language: MemoryLanguage, now: Date, calendar: Calendar) {
        needle = Self.normalized(words)
        self.mode = mode
        dates = mode == .smart ? Self.timeRange(needle, now, calendar) : nil
        let clean = needle.replacingOccurrences(of: #"\b\d{4}-\d\d-\d\d\b"#, with: " ", options: .regularExpression)
        var list = Self.tokens(clean)
        let states: [String: Set<TaskMemoryRecord.State>] = [
            "blocked": [.blocked], "unfinished": [.unfinished, .blocked, .unverified, .clarification],
            "pending": [.unfinished, .blocked, .unverified, .clarification],
            "cancelled": [.cancelled], "canceled": [.cancelled], "verified": [.verified],
            "answered": [.answered], "completed": [.verified, .answered], "unverified": [.unverified]
        ]
        if mode == .smart, let word = list.first(where: { states[$0] != nil }),
           list.count == 1 || needle.range(of: #"\b(?:tasks?|requests?|steps?)\b"#, options: .regularExpression) != nil {
            allowedStates = states[word]
            list.removeAll { $0 == word || ["request", "requests", "step", "steps"].contains($0) }
        } else { allowedStates = nil }
        terms = Set(list)
        explicitlyRecent = Self.explicitHistory(needle) || dates != nil || allowedStates != nil
        wantsRecent = needle.isEmpty || (mode == .smart && terms.isEmpty && explicitlyRecent)
        if mode == .smart && !wantsRecent {
            related = language.related(to: list)
            embedding = language.vector(clean)
        } else {
            related = []
            embedding = nil
        }
    }

    private func similarity(_ item: IndexedTask) -> Double {
        guard let (rev, vector) = embedding, item.revision == rev, let data = item.embedding,
              data.count == vector.count * MemoryLayout<Float>.size else { return 0 }
        var product: Double = 0, a: Double = 0, b: Double = 0
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            for index in vector.indices {
                let x = Double(vector[index])
                let y = Double(buffer.loadUnaligned(fromByteOffset: index * 4, as: Float.self))
                product += x * y
                a += x * x
                b += y * y
            }
        }
        guard a > 0 && b > 0 else { return 0 }
        return max(0, min(1, product / sqrt(a * b)))
    }

    func score(_ item: IndexedTask, automatic: Bool) -> Double? {
        let entry = item.record
        if let dates, !(dates.start..<dates.end).contains(entry.updated) { return nil }
        if let allowedStates, !allowedStates.contains(entry.state) { return nil }
        if wantsRecent { return 1 }
        if automatic, terms.isEmpty { return nil }
        let content = Self.normalized(entry.searchText)
        if !needle.isEmpty && content.contains(needle) { return 12 }
        guard mode == .smart else { return nil }
        let words = Set(Self.tokens(content))
        let direct = terms.intersection(words)
        let ratio = Double(direct.count) / Double(max(terms.count, 1))
        let near = related.intersection(words)
        let cosine = similarity(item)
        // A common fragment may be useful while browsing. Automatic recall
        // needs a stronger signal because it can reach a configured provider.
        if automatic {
            guard !direct.isEmpty && (ratio >= 0.2 || direct.count >= 2) ||
                    (!near.isEmpty && cosine >= 0.20) || cosine >= 0.68 else { return nil }
        } else if direct.isEmpty && near.isEmpty && cosine < 0.56 { return nil }
        return 4 * ratio + min(1, Double(near.count) * 0.4) + cosine
    }
}

struct MemorySearchResults: Sendable {
    let entries: [TaskMemoryRecord]
    let total: Int
}

actor TaskArchive {
    private let directory: URL
    private let keyProvider: (Bool) throws -> SymmetricKey
    private var database: EncryptedTaskDatabase?
    private var transient: [MemoryScope: [UUID: IndexedTask]] = [:]
    private let language: MemoryLanguage

    init(directory: URL, semantic: Bool = true, keyProvider: @escaping (Bool) throws -> SymmetricKey = MemoryKey.load) {
        self.directory = directory
        self.keyProvider = keyProvider
        language = MemoryLanguage(enabled: semantic)
    }

    private func open() throws -> EncryptedTaskDatabase {
        if let database { return database }
        let db = try EncryptedTaskDatabase(directory: directory, keyProvider: keyProvider)
        database = db
        return db
    }

    func save(_ record: TaskMemoryRecord, scope: MemoryScope, retention: MemoryRetention,
              now: Date = Date()) throws {
        let item = language.entry(record)
        if retention == .session || transient[scope]?[record.id] != nil {
            transient[scope, default: [:]][record.id] = item
        } else {
            let db = try open()
            if let cutoff = retention.cutoff(at: now) {
                try db.expire(before: cutoff)
                if record.updated < cutoff { return }
            }
            try db.save(item, scope: scope)
        }
    }

    func apply(_ retention: MemoryRetention, now: Date = Date()) throws {
        if retention == .session {
            try clear()
            database = nil
        } else {
            let db = try open()
            if let cutoff = retention.cutoff(at: now) { try db.expire(before: cutoff) }
            // Earlier session-only conversations stay in RAM, even on retry.
            if let cutoff = retention.cutoff(at: now) {
                transient = transient.mapValues { $0.filter { $0.value.record.updated >= cutoff } }
            }
        }
    }

    func remove(_ id: UUID, scope: MemoryScope, retention: MemoryRetention) throws {
        transient[scope]?[id] = nil
        if retention != .session { try open().remove(id, scope: scope) }
    }

    func clear() throws {
        if let database { try database.clear() }
        else { try EncryptedTaskDatabase.eraseAll(in: directory) }
        transient.removeAll()
    }

    func search(_ query: String, scope: MemoryScope, retention: MemoryRetention, mode: MemoryMatch = .smart,
                automatic: Bool = false, excluding: Set<UUID> = [], selected: UUID? = nil, limit: Int = 80,
                now: Date = Date(), calendar: Calendar = .current) throws -> MemorySearchResults {
        let request = MemoryQuery(selected == nil ? query : "", mode: mode, language: language,
                                  now: now, calendar: calendar)
        var matches = [(Double, TaskMemoryRecord)]()
        var total = 0
        let cap = min(max(1, limit), 100_000)
        func precedes(_ lhs: (Double, TaskMemoryRecord), _ rhs: (Double, TaskMemoryRecord)) -> Bool {
            lhs.0 == rhs.0 ? lhs.1.updated > rhs.1.updated : lhs.0 > rhs.0
        }
        func collect(_ value: IndexedTask) throws -> Bool {
            try Task.checkCancellation()
            if let selected, value.record.id != selected { return true }
            guard !excluding.contains(value.record.id),
                  let score = request.score(value, automatic: automatic) else { return true }
            total += 1
            matches.append((score, value.record))
            if matches.count > max(cap * 2, 64) {
                matches.sort(by: precedes)
                matches.removeSubrange(cap...)
            }
            return selected == nil && !(automatic && request.wantsRecent && matches.count >= cap)
        }
        if retention != .session {
            let db = try open()
            if let cutoff = retention.cutoff(at: now) {
                try db.expire(before: cutoff)
                transient[scope] = transient[scope]?.filter { $0.value.record.updated >= cutoff }
            }
            if query.isEmpty && selected == nil && excluding.isEmpty {
                // The first page need not decrypt every task in a long archive.
                let count = try db.count(scope)
                try db.scan(scope, limit: cap, visit: collect)
                total = count
            } else {
                try db.scan(scope, selected: selected, visit: collect)
            }
        }
        for item in (transient[scope] ?? [:]).values.sorted(by: { $0.record.updated > $1.record.updated }) {
            if try !collect(item) { break }
        }
        let best = matches.sorted(by: precedes)
        return MemorySearchResults(entries: best.prefix(cap).map(\.1), total: total)
    }
}
