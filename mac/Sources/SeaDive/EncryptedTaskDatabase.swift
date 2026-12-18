import CryptoKit
import Foundation
import Security
import SQLite3

enum MemoryProblem: LocalizedError {
    case database, key, integrity

    var errorDescription: String? {
        switch self {
        case .database: "Couldn’t open or update local task memory. Check disk space and file access."
        case .key: "Task memory is locked. Check Keychain access and reopen SeaDive."
        case .integrity: "A saved task failed authentication. Its contents were not used."
        }
    }
}

struct MemoryKey {
    static func load(create: Bool) throws -> SymmetricKey {
        try load(create: create, service: KeychainKeys.namespace + ".memory.v1")
    }

    static func load(create: Bool, service: String) throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "Task history",
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound && create else { throw MemoryProblem.key }
        let key = SymmetricKey(size: .bits256)
        var entry = query
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        entry[kSecAttrLabel as String] = "SeaDive · Task history"
        entry[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let added = SecItemAdd(entry as CFDictionary, nil)
        // Two concurrent launches must never replace one another's key.
        if added == errSecDuplicateItem { return try load(create: false, service: service) }
        guard added == errSecSuccess else { throw MemoryProblem.key }
        return key
    }
}

struct IndexedTask: Codable {
    let record: TaskMemoryRecord
    let embedding: Data?
    let revision: Int?
}

/// Owned by TaskArchive, away from the main actor. SQLite sees only opaque
/// identifiers, a timestamp for retention, a keyed partition and ciphertext.
/// Text and search vectors never reach a plaintext full-text index or journal.
final class EncryptedTaskDatabase {
    private let db: OpaquePointer
    private let key: SymmetricKey
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func connect(directory: URL) throws -> OpaquePointer {
        let fs = FileManager.default
        try fs.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw MemoryProblem.database
        }
        // Resolve system aliases such as /var first, but never follow a
        // replacement database file or a redirected Task memory directory.
        guard let resolved = realpath(directory.path, nil) else { throw MemoryProblem.database }
        defer { free(resolved) }
        var location = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let file = location.appendingPathComponent("Tasks.sqlite")
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try? location.setResourceValues(attributes)
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        let status = sqlite3_open_v2(file.path, &connection, flags, nil)
        guard status == SQLITE_OK, let handle = connection else {
            if let connection { sqlite3_close(connection) }
            throw MemoryProblem.database
        }
        do {
            try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            sqlite3_busy_timeout(handle, 1500)
            let schema = """
                PRAGMA trusted_schema=OFF;
                PRAGMA secure_delete=ON;
                PRAGMA journal_mode=DELETE;
                PRAGMA temp_store=MEMORY;
                CREATE TABLE IF NOT EXISTS tasks(
                  id TEXT PRIMARY KEY, owner BLOB NOT NULL, updated INTEGER NOT NULL, payload BLOB NOT NULL
                );
                CREATE INDEX IF NOT EXISTS byDate ON tasks(owner,updated DESC);
                """
            guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else { throw MemoryProblem.database }
            return handle
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    /// Erase-all is explicitly confirmed in the UI. It must remain possible
    /// after Keychain loss without ever reading a task or creating a new key.
    static func eraseAll(in directory: URL) throws {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("Tasks.sqlite").path) else { return }
        let handle = try connect(directory: directory)
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, "DELETE FROM tasks", nil, nil, nil) == SQLITE_OK else { throw MemoryProblem.database }
    }

    init(directory: URL, keyProvider: (Bool) throws -> SymmetricKey) throws {
        let handle = try Self.connect(directory: directory)
        do {
            var query: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT EXISTS(SELECT 1 FROM tasks)", -1, &query, nil) == SQLITE_OK
                else { throw MemoryProblem.database }
            defer { sqlite3_finalize(query) }
            guard sqlite3_step(query) == SQLITE_ROW else { throw MemoryProblem.database }
            key = try keyProvider(sqlite3_column_int(query, 0) == 0)
            db = handle
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    private func owner(_ scope: MemoryScope) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: scope.fingerprint, using: key))
    }

    private func metadata(_ id: UUID, _ account: Data, _ time: Int64) -> Data {
        Data("SeaDive.Tasks.v1|\(id.uuidString)|\(time)|".utf8) + account
    }

    private func query(_ sql: String, _ body: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw MemoryProblem.database }
        defer { sqlite3_finalize(statement) }
        try body(statement)
    }

    private func bind(_ data: Data, to statement: OpaquePointer, at position: Int32) throws {
        let code = data.withUnsafeBytes {
            sqlite3_bind_blob(statement, position, $0.baseAddress, Int32($0.count), Self.transient)
        }
        guard code == SQLITE_OK else { throw MemoryProblem.database }
    }

    private func finish(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw MemoryProblem.database }
    }

    func save(_ item: IndexedTask, scope: MemoryScope) throws {
        let id = item.record.id
        let time = Int64(item.record.updated.timeIntervalSince1970 * 1000)
        let account = owner(scope)
        let box = try AES.GCM.seal(JSONEncoder().encode(item), using: key,
                                   authenticating: metadata(id, account, time))
        guard let data = box.combined, data.count <= 2_000_000 else { throw MemoryProblem.database }
        try query("""
            INSERT INTO tasks(id,owner,updated,payload) VALUES(?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET updated=excluded.updated, payload=excluded.payload
            WHERE tasks.owner=excluded.owner AND tasks.updated<=excluded.updated
            """) { stmt in
            guard sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.transient) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 3, time) == SQLITE_OK else { throw MemoryProblem.database }
            try bind(account, to: stmt, at: 2)
            try bind(data, to: stmt, at: 4)
            try finish(stmt)
        }
    }

    func count(_ scope: MemoryScope) throws -> Int {
        var total = 0
        try query("SELECT count(*) FROM tasks WHERE owner=?") { stmt in
            try bind(owner(scope), to: stmt, at: 1)
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw MemoryProblem.database }
            total = Int(sqlite3_column_int64(stmt, 0))
        }
        return total
    }

    /// Read newest first. A selected task is a direct, partition-bound lookup.
    func scan(_ scope: MemoryScope, selected: UUID? = nil, limit: Int = -1, visit: (IndexedTask) throws -> Bool) throws {
        let account = owner(scope)
        let filter = selected == nil ? "" : " AND id=?3"
        let sql = "SELECT id,updated,payload FROM tasks WHERE owner=?1" + filter + " ORDER BY updated DESC,rowid DESC LIMIT ?2"
        try query(sql) { stmt in
            try bind(account, to: stmt, at: 1)
            guard sqlite3_bind_int64(stmt, 2, Int64(limit)) == SQLITE_OK else { throw MemoryProblem.database }
            if let selected, sqlite3_bind_text(stmt, 3, selected.uuidString, -1, Self.transient) != SQLITE_OK {
                throw MemoryProblem.database
            }
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return }
                guard result == SQLITE_ROW else { throw MemoryProblem.database }
                guard let value = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: value)),
                      let bytes = sqlite3_column_blob(stmt, 2) else { throw MemoryProblem.integrity }
                let time = sqlite3_column_int64(stmt, 1)
                let size = Int(sqlite3_column_bytes(stmt, 2))
                guard (28...2_000_000).contains(size),
                      let box = try? AES.GCM.SealedBox(combined: Data(bytes: bytes, count: size)),
                      let clear = try? AES.GCM.open(box, using: key, authenticating: metadata(id, account, time)),
                      let item = try? JSONDecoder().decode(IndexedTask.self, from: clear),
                      item.record.id == id else { throw MemoryProblem.integrity }
                if try !visit(item) { return }
            }
        }
    }

    func remove(_ id: UUID, scope: MemoryScope) throws {
        try query("DELETE FROM tasks WHERE id=? AND owner=?") { stmt in
            guard sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.transient) == SQLITE_OK else {
                throw MemoryProblem.database
            }
            try bind(owner(scope), to: stmt, at: 2)
            try finish(stmt)
        }
    }

    func expire(before cutoff: Date) throws {
        try query("DELETE FROM tasks WHERE updated<?") { stmt in
            let time = Int64(cutoff.timeIntervalSince1970 * 1000)
            guard sqlite3_bind_int64(stmt, 1, time) == SQLITE_OK else { throw MemoryProblem.database }
            try finish(stmt)
        }
    }

    func clear() throws {
        try query("DELETE FROM tasks") { try finish($0) }
    }
}
