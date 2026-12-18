#if os(macOS)
import CryptoKit
import Foundation
import NaturalLanguage
import SQLite3
import Security
import XCTest
@testable import SeaDive

final class TaskMemoryTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_764_324_000)
    private let key = SymmetricKey(size: .bits256)
    private let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let scope = MemoryScope(provider: .compatible, address: "https://memory.example/v1",
                                    credential: "opaque-test-credential")!
    private let other = MemoryScope(provider: .compatible, address: "https://memory.example/v1",
                                    credential: "another-test-credential")!
    private var file: URL { folder.appendingPathComponent("Tasks.sqlite") }
    private func archive(semantic: Bool = false) -> TaskArchive {
        TaskArchive(directory: folder, semantic: semantic, keyProvider: { [key] _ in key })
    }
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }
    private func task(_ text: String, at time: Date? = nil, reply: String = "") -> TaskMemoryRecord {
        let start = time ?? date
        var record = TaskMemoryRecord(.init(text, voice: false, time: start))
        record.update(state: .answered, reply: reply, app: nil, progress: nil, keys: [], at: start)
        return record
    }

    func testReopenKeepsVerbatimVoiceCorrectionAndChecklistWithNoPlaintextOrCrossAccountAccess() async throws {
        let storage = archive()
        let speech = SpeechTimecode(sequence: 32, start: date, end: date + 3, estimated: false)
        var record = TaskMemoryRecord(.init("Read the Misty Harbor forecast, and write it down.", voice: true, speech: speech))
        var progress = TaskProgress(steps: ["Read the Misty Harbor forecast", "Write the three facts"],
                                    checks: ["read", "write"])
        progress.begin(1)
        record.update(state: .unfinished, reply: "", app: "Forecast Reader", progress: progress, keys: [], at: date + 4)
        try await storage.save(record, scope: scope, retention: .month, now: date + 4)
        let snapshot = record
        progress.checklist.confirm(1, with: .source)
        progress.begin(2)
        progress.needsRepair()
        record.inputs.append(.init("Actually, make it one sentence, please.", voice: false, time: date + 5, steps: [2]))
        record.update(state: .blocked, reply: "No empty document.", app: "Practice Notebook", progress: progress,
                      keys: [], at: date + 6)
        try await storage.save(record, scope: scope, retention: .month, now: date + 6)
        try await storage.save(snapshot, scope: scope, retention: .month, now: date + 7)

        let reopened = archive()
        let result = try await reopened.search("one sentence,", scope: scope, retention: .month, mode: .exact, now: date + 8)
        XCTAssertEqual(result.total, 1)
        XCTAssertEqual(result.entries, [record])
        XCTAssertEqual(TaskRecollection(record).progress, progress.lines)
        let different = try await reopened.search("", scope: other, retention: .month, now: date + 8)
        XCTAssertTrue(different.entries.isEmpty)
        try await reopened.remove(record.id, scope: other, retention: .month)
        let retained = try await reopened.search("", scope: scope, retention: .month, now: date + 8)
        XCTAssertEqual(retained.entries, [record])
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: url)
            for needle in ["Misty Harbor", "one sentence", "memory.example", "opaque-test-credential",
                           "Practice Notebook", "No empty document", "verified", "blocked"] {
                XCTAssertNil(data.range(of: Data(needle.utf8)))
            }
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        try await reopened.remove(record.id, scope: scope, retention: .month)
        let after = try await archive().search("", scope: scope, retention: .month, now: date + 9)
        XCTAssertEqual(after.total, 0)
    }

    func testReopenEncryptedHistoryWithDisposableMacKeychainItem() async throws {
        guard ProcessInfo.processInfo.environment["SEA_DIVE_TEST_KEYCHAIN"] == "1" else {
            throw XCTSkip("Opt in to a disposable Keychain item.")
        }
        let service = "SeaDive.tests.memory." + UUID().uuidString
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                     kSecAttrAccount as String: "Task history",
                                     kSecAttrService as String: service]
        defer { XCTAssertEqual(SecItemDelete(query as CFDictionary), errSecSuccess) }
        func fresh() -> TaskArchive {
            TaskArchive(directory: folder, semantic: true) { try MemoryKey.load(create: $0, service: service) }
        }
        let original = task("Find the lighthouse and check the tide", at: Date(), reply: "The tide is rising.")
        try await fresh().save(original, scope: scope, retention: .week)
        let reopened = try await fresh().search("lighthouse", scope: scope, retention: .week)
        XCTAssertEqual(reopened.entries, [original])
        let loaded = try MemoryKey.load(create: false, service: service)
        XCTAssertEqual(loaded.bitCount, 256)
        let keyBytes = loaded.withUnsafeBytes { Data($0) }
        XCTAssertNil(try Data(contentsOf: file).range(of: keyBytes))
        try await fresh().clear()
    }

    func testTamperDetectedAndMissingKeyNeverSilentlyReplaced() async throws {
        let storage = archive()
        try await storage.save(task("Review vintage photographs"), scope: scope, retention: .indefinite)
        let withoutKey = TaskArchive(directory: folder, semantic: false) { create in
            XCTAssertFalse(create)
            throw MemoryProblem.key
        }
        do {
            _ = try await withoutKey.search("", scope: scope, retention: .indefinite)
            XCTFail("An existing database needs its original key")
        } catch MemoryProblem.key {}
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "UPDATE tasks SET updated=updated+1", nil, nil, nil), SQLITE_OK)
        do {
            _ = try await storage.search("", scope: scope, retention: .indefinite)
            XCTFail("Unauthenticated dates cannot be used for context")
        } catch MemoryProblem.integrity {}
    }

    func testSessionDoesNotReadKeychainOrPersistOnUpgradeAndRetentionPrunesEveryConnection() async throws {
        let volatile = TaskArchive(directory: folder, semantic: false) { _ in
            XCTFail("Session mode must never read Keychain")
            throw MemoryProblem.key
        }
        try await volatile.save(task("Only in RAM"), scope: scope, retention: .session)
        let first = try await volatile.search("", scope: scope, retention: .session)
        XCTAssertEqual(first.total, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let storage = archive()
        try await storage.save(task("Earlier private discussion"), scope: scope, retention: .session)
        try await storage.apply(.month, now: date)
        let prior = try await archive().search("", scope: scope, retention: .month, now: date)
        XCTAssertEqual(prior.total, 0)
        for connection in [scope, other] {
            for days in [1, 9, 32] {
                try await storage.save(task("Entry \(days)", at: date - Double(days * 86_400)),
                                       scope: connection, retention: .indefinite)
            }
        }
        try await storage.apply(.month, now: date)
        let month = try await archive().search("", scope: scope, retention: .indefinite)
        XCTAssertEqual(month.entries.map(\.title), ["Entry 1", "Entry 9"])
        try await storage.apply(.week, now: date)
        let week = try await archive().search("", scope: other, retention: .indefinite)
        XCTAssertEqual(week.entries.map(\.title), ["Entry 1"])
        try await storage.apply(.session)
        for connection in [scope, other] {
            let erased = try await archive().search("", scope: connection, retention: .indefinite)
            XCTAssertEqual(erased.total, 0)
        }
    }

    func testDatedExactAndRelatedRetrievalAfterTwoHundredUnrelatedTurns() async throws {
        let storage = archive()
        let calendar = Calendar(identifier: .gregorian)
        let original = task("Check the ferry timetable for Lákeview.", at: date - 86400, reply: "Pier 16, platform B.")
        try await storage.save(original, scope: scope, retention: .month, now: date)
        for n in 1...200 {
            try await storage.save(task("Practice chord \(n)", at: date + Double(n)), scope: scope,
                                   retention: .month, now: date + Double(n))
        }
        let page = try await storage.search("", scope: scope, retention: .month, limit: 6, now: date + 201)
        XCTAssertEqual(page.total, 201)
        XCTAssertEqual(page.entries.first?.title, "Practice chord 200")
        XCTAssertEqual(page.entries.count, 6)
        let format = DateFormatter()
        format.calendar = calendar
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        for query in ["What did we talk about yesterday?", "What was the ferry timetable?",
                      "yesterday Lakeview", format.string(from: original.updated)] {
            let result = try await storage.search(query, scope: scope, retention: .month, automatic: true,
                                                  limit: 4, now: date + 201, calendar: calendar)
            XCTAssertEqual(result.entries.map(\.id), [original.id], query)
        }
        let strict = try await storage.search("PIER 16, platform B.", scope: scope, retention: .month,
                                              mode: .exact, now: date + 201)
        XCTAssertEqual(strict.entries.map(\.id), [original.id])
        let fresh = try await storage.search("today ferry", scope: scope, retention: .month, now: date + 201)
        XCTAssertEqual(fresh.total, 0)
        let unrelated = try await storage.search("remember photosynthesis?", scope: scope, retention: .month,
                                                 automatic: true, now: date + 201)
        XCTAssertEqual(unrelated.total, 0)
        let deduped = try await storage.search("ferry", scope: scope, retention: .month, automatic: true,
                                              excluding: [original.id], now: date + 201)
        XCTAssertEqual(deduped.total, 0)
    }

    func testEnglishSemanticMatchWhenLocalModelAvailable() async throws {
        guard let words = NLEmbedding.wordEmbedding(for: .english), words.contains("vehicle") else {
            throw XCTSkip("Device lacks the English word model")
        }
        let neighbor = try XCTUnwrap(words.neighbors(for: "vehicle", maximumCount: 10).first {
            $0.1 < 1.0 && !$0.0.contains("vehicle") && $0.0.count >= 3
        }?.0)
        let storage = archive(semantic: true)
        let wanted = task("Find the \(neighbor) in the garage")
        try await storage.save(wanted, scope: scope, retention: .indefinite)
        let exact = try await storage.search("vehicle", scope: scope, retention: .indefinite, mode: .exact)
        let similar = try await archive(semantic: true).search("vehicle", scope: scope, retention: .indefinite)
        XCTAssertEqual(exact.total, 0)
        XCTAssertEqual(similar.entries, [wanted])
    }

    @MainActor
    func testRecallIsScopedBoundedAndDoesNotPublishVagueOrDisabledMatches() async throws {
        let suite = "SeaDiveTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = TaskMemory(archive: archive(), defaults: defaults)
        XCTAssertEqual(memory.retention, .session)
        XCTAssertTrue(memory.automatic)
        let first = task("Find the harbor forecast", at: Date(), reply: "Snow by noon.")
        memory.save(first, scope: scope)
        memory.save(task("Find the harbor forecast", at: Date(), reply: "Other connection"), scope: other)
        for request in ["Find the harbor forecast", "What was that?", "What did he say?", "continue", "Open it"] {
            let results = try await memory.recall(request, scope: scope, recent: [])
            XCTAssertTrue(results.isEmpty, request)
        }
        let query = "What did we say about the harbor forecast?"
        let results = try await memory.recall(query, scope: scope, recent: [])
        XCTAssertEqual(results.map(\.result), [first.reply])
        memory.automatic = false
        let off = try await memory.recall(query, scope: scope, recent: [])
        XCTAssertEqual(off, [])
        memory.select(first, scope: scope)
        let otherProfile = try await memory.recall("continue", scope: other, recent: [])
        XCTAssertTrue(otherProfile.isEmpty)
        let picked = try await memory.recall("continue", scope: scope, recent: [first.id])
        XCTAssertEqual(picked.map(\.request), [first.title])
        memory.forget([first.id], scope: scope)
        XCTAssertNil(memory.selected)
        memory.automatic = true
        let after = try await memory.recall(query, scope: scope, recent: [])
        XCTAssertTrue(after.isEmpty)

        let escapes = String(repeating: "\u{0001}", count: 1500)
        for number in 0..<20 {
            let long = task("Harbor forecast \(number) " + escapes, at: Date(), reply: escapes + " End.")
            memory.save(long, scope: scope)
        }
        let bounded = try await memory.recall(query, scope: scope, recent: [])
        XCTAssertFalse(bounded.isEmpty)
        XCTAssertLessThanOrEqual(bounded.count, 4)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(bounded).count, TaskMemory.excerptBudget)
        let otherHistory = await memory.search("", mode: .smart, scope: other)
        XCTAssertEqual(otherHistory.total, 1)
        await memory.eraseAll()
        for connection in [scope, other] {
            let empty = await memory.search("", mode: .smart, scope: connection)
            XCTAssertEqual(empty.total, 0)
        }
        XCTAssertNil(memory.problem)
        XCTAssertFalse(memory.saving)
    }

    @MainActor
    func testPolicyChangeIsSerializedWithCheckpointsAndDoesNotReviveExpiredEntries() async throws {
        let suite = "SeaDiveTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = TaskMemory(archive: archive(), defaults: defaults)
        await memory.setRetention(.week)
        let old = task("Already expired", at: Date() - 9 * 86400)
        try await archive().save(old, scope: scope, retention: .indefinite)
        await memory.setRetention(.indefinite)
        let history = await memory.search("", mode: .smart, scope: scope)
        XCTAssertEqual(history.total, 0)
        memory.save(task("Keep me until erase", at: Date()), scope: scope)
        let change = Task { await memory.setRetention(.session) }
        while !memory.saving && memory.retention != .session { await Task.yield() }
        await Task.yield()
        memory.save(task("Session check", at: Date()), scope: scope)
        await change.value
        await memory.flush()
        let disk = try await archive().search("", scope: scope, retention: .indefinite)
        XCTAssertTrue(disk.entries.isEmpty)
        XCTAssertEqual(memory.retention, .session)
        XCTAssertNil(memory.problem)
        let newSession = TaskMemory(archive: archive(), defaults: defaults)
        XCTAssertEqual(newSession.retention, .session)
    }

    func testEraseWithoutKeyAndSearchByState() async throws {
        var record = task("Draft the report")
        record.state = .blocked
        let saved = archive()
        try await saved.save(record, scope: scope, retention: .indefinite)
        try await saved.save(task("Read the report"), scope: scope, retention: .indefinite)
        for query in ["blocked tasks", "unfinished tasks", "blocked report tasks"] {
            let found = try await saved.search(query, scope: scope, retention: .indefinite)
            XCTAssertEqual(found.entries.map(\.id), [record.id])
        }
        let lost = TaskArchive(directory: folder, semantic: false) { _ in
            XCTFail("Erase-all must not require decryption or a replacement key")
            throw MemoryProblem.key
        }
        try await lost.clear()
        let after = try await archive().search("", scope: scope, retention: .indefinite)
        XCTAssertEqual(after.total, 0)
    }

    func testHistoryCannotEscalateAMemoryQuestionOrRetargetALiveTask() {
        let answer = TaskPlan(intent: .answer, steps: ["Answer"], needsWindow: false, continuePrevious: false)
        let act = TaskPlan(intent: .act, steps: ["Send the report"], needsWindow: true, continuePrevious: true,
                           relatedTurn: 15, resumeUnfinished: true)
        let question = TaskPlan(intent: .clarify, steps: ["Which file?"], needsWindow: false, continuePrevious: false)
        XCTAssertEqual(answer.interpretingHistory(act), answer)
        XCTAssertEqual(question.interpretingHistory(act), question)
        let new = act.interpretingHistory(act)
        XCTAssertEqual(new.relatedTurn, 0)
        XCTAssertFalse(new.continuePrevious)
        XCTAssertEqual(new.resumeUnfinished, false)
        var conversation = TaskConversation()
        let long = String(repeating: "\u{0001}", count: 8_000)
        for number in 1...50 {
            conversation.append(TaskTurn(request: "Request \(number)" + long + " finally stop",
                                         reply: long, app: "Practice Notebook", actions: [long, long, long]))
        }
        let turns = conversation.context()
        XCTAssertEqual(turns.last?.id, 50)
        XCTAssertTrue(turns.last?.request.hasSuffix("finally stop") == true)
        XCTAssertLessThanOrEqual((try? JSONEncoder().encode(turns).count) ?? .max, TaskConversation.contextBudget)
    }

    @MainActor
    func testVerbatimRecallFindsMiddleAndPreviousThreadWithoutRevivingAForgottenParent() async throws {
        let suite = "SeaDiveTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = TaskMemory(archive: archive(), defaults: defaults)
        let parent = task("Open the visitor guide.")
        let filler = String(repeating: "An unrelated paragraph. ", count: 262)
        var child = task(filler + "The Astrolabe workshop meets in Room 915." + filler)
        child.parent = parent.id
        memory.save(parent, scope: scope)
        memory.save(child, scope: scope)
        let words = "What did I say about Astrolabe?"
        let first = try await memory.recall(words, scope: scope, recent: [])
        XCTAssertEqual(first.first?.previousRequest, parent.title)
        XCTAssertTrue(first.first?.matchingWords?.contains("The Astrolabe workshop meets in Room 915.") == true)
        XCTAssertFalse(first.first?.request.contains("Astrolabe") == true)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(first).count, TaskMemory.excerptBudget)
        memory.forget([parent.id], scope: scope)
        let after = try await memory.recall(words, scope: scope, recent: [])
        XCTAssertNil(after.first?.previousRequest)
        XCTAssertEqual(after.count, 1)
    }

    func testRedactionRetainsLongNonSensitiveRequestsAndHidesCommonCredentialFormats() {
        let text = String(repeating: "🎸", count: 9_000) + " Then finish the note."
        XCTAssertEqual(TaskMemoryRecord.Input(text, voice: true).text.utf8.count, text.utf8.count)
        let secret = "not-real-value"
        for line in ["Password is \(secret)", "My PIN: \(secret)", "Bearer \(secret)",
                     "api_key=\(secret)", "{\"password\":\"\(secret)\"}", "passcode = \(secret)",
                     "https://example.org/report?token=\(secret)", "-----BEGIN PRIVATE KEY-----\n\(secret)"] {
            XCTAssertFalse(TaskMemoryRecord.redact(line, keys: []).contains(secret))
        }
        XCTAssertFalse(TaskMemoryRecord.redact("Look for \(secret)", keys: [secret]).contains(secret))
        XCTAssertFalse(TaskMemoryRecord.redact("Type “\(secret)” into the field", keys: []).contains(secret))
    }
}
#endif
