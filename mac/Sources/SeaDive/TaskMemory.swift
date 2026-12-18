import Combine
import Foundation

/// A single writer orders snapshots, completion and erasure. Work that
/// accesses a database, vector model or Keychain runs on the archive actor.
@MainActor
final class TaskMemory: ObservableObject {
    private let archive: TaskArchive
    private let defaults: UserDefaults
    private var writer: Task<Void, Never>?
    private var serial = 0
    private var selectedScope: MemoryScope?
    private var selectionVersion = 0
    @Published private(set) var selected: TaskMemoryRecord?
    @Published private(set) var revision = 0
    @Published private(set) var problem: String?
    @Published private(set) var retention: MemoryRetention
    @Published var automatic: Bool {
        didSet { defaults.set(automatic, forKey: "taskMemory.recall") }
    }
    var saving: Bool { writer != nil }
    static let excerptBudget = 7_500

    init(archive: TaskArchive? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let location = URL.applicationSupportDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "org.seadive.mac", isDirectory: true)
            .appendingPathComponent("Task memory", isDirectory: true)
        self.archive = archive ?? TaskArchive(directory: location)
        retention = MemoryRetention(rawValue: defaults.integer(forKey: "taskMemory.retention")) ?? .session
        automatic = defaults.object(forKey: "taskMemory.recall") as? Bool ?? true
    }

    func prepare() {
        let policy = retention
        guard policy != .session else { return }
        if let cutoff = policy.cutoff(at: Date()), let selected, selected.updated < cutoff { select(nil) }
        enqueue { [self] archive in
            if retention != .session { try await archive.apply(retention) }
        }
    }

    @discardableResult
    private func enqueue(_ operation: @escaping @MainActor (TaskArchive) async throws -> Void) -> Task<Void, Never> {
        let previous = writer
        serial += 1
        let version = serial
        let pending = Task { [weak self, archive] in
            await previous?.value
            do {
                try await operation(archive)
                self?.revision += 1
            } catch { self?.report(error) }
            if self?.serial == version { self?.writer = nil }
        }
        writer = pending
        return pending
    }

    private func report(_ error: Error) {
        problem = (error as? MemoryProblem)?.localizedDescription ?? MemoryProblem.database.localizedDescription
    }

    func flush() async {
        while let pending = writer { await pending.value }
    }

    func select(_ entry: TaskMemoryRecord?, scope: MemoryScope? = nil) {
        selectionVersion += 1
        selectedScope = scope
        selected = entry
    }

    func save(_ record: TaskMemoryRecord, scope: MemoryScope) {
        // Read the policy in writer order. A save arriving during an erase
        // must never re-open the old persistent database after the erase.
        enqueue { [self] in try await $0.save(record, scope: scope, retention: retention) }
    }

    func forget(_ ids: Set<UUID>, scope: MemoryScope) {
        if let selected, ids.contains(selected.id) { select(nil) }
        enqueue { [self] archive in
            for id in ids { try await archive.remove(id, scope: scope, retention: retention) }
        }
    }

    func eraseAll() async {
        await enqueue { [self] archive in
            try await archive.clear()
            select(nil)
            problem = nil
        }.value
    }

    func setRetention(_ next: MemoryRetention) async {
        await enqueue { [self] archive in
            guard next != retention else { return }
            // Do not promote records that have already expired under the old policy.
            if retention.cutoff(at: Date()) != nil, next != .session { try await archive.apply(retention) }
            try await archive.apply(next)
            select(nil)
            retention = next
            defaults.set(next.rawValue, forKey: "taskMemory.retention")
            problem = nil
        }.value
    }

    func search(_ phrase: String, mode: MemoryMatch, scope: MemoryScope, limit: Int = 80) async -> MemorySearchResults {
        await flush()
        do {
            try Task.checkCancellation()
            return try await archive.search(phrase, scope: scope, retention: retention, mode: mode, limit: limit)
        } catch {
            if !Task.isCancelled { report(error) }
            return MemorySearchResults(entries: [], total: 0)
        }
    }

    func hasSelection(for scope: MemoryScope?) -> Bool {
        scope != nil && selectedScope == scope && selected != nil
    }

    func recall(_ words: String, scope: MemoryScope, recent: Set<UUID>) async throws -> [TaskRecollection] {
        let version = selectionVersion
        let picked = selectedScope == scope ? selected?.id : nil
        guard picked != nil || (automatic && MemoryQuery.asksForHistory(words)) else { return [] }
        await flush()
        try Task.checkCancellation()
        do {
            let found = try await archive.search(words, scope: scope, retention: retention, automatic: true,
                                                 excluding: picked == nil ? recent : [], selected: picked, limit: 4)
            try Task.checkCancellation()
            guard version == selectionVersion, automatic || picked != nil else {
                throw CommandProblem("Task memory changed while looking up this request. Ask again.")
            }
            if picked != nil && found.entries.isEmpty {
                select(nil)
                throw CommandProblem("The selected memory expired. Pick another task or describe it again.")
            }
            var snippets = [TaskRecollection]()
            for item in found.entries {
                var parent: TaskMemoryRecord?
                if let id = item.parent, id != item.id, !recent.contains(id),
                   !found.entries.contains(where: { $0.id == id }) {
                    let earlier = try await archive.search("", scope: scope, retention: retention, selected: id, limit: 1)
                    parent = earlier.entries.first
                }
                for compact in [false, true] {
                    let next = snippets + [TaskRecollection(item, query: words, parent: parent, compact: compact)]
                    if try JSONEncoder().encode(next).count <= Self.excerptBudget {
                        snippets = next
                        break
                    }
                }
            }
            try Task.checkCancellation()
            guard version == selectionVersion, automatic || picked != nil else {
                throw CommandProblem("Task memory changed while looking up this request. Ask again.")
            }
            return snippets
        } catch let issue as CommandProblem {
            throw issue
        } catch {
            try Task.checkCancellation()
            report(error)
            if picked != nil { throw CommandProblem("I couldn’t read the selected memory. Check Task memory.") }
            return []
        }
    }
}
