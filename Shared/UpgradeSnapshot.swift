import CryptoKit
import Foundation
import SQLite3

/// A rollback copy of the managed data, published only after verification.
nonisolated struct UpgradeSnapshot {
    private let root: URL?
    private let inventory: [String: FileStamp]
    let url: URL

    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date
        let identifier: UInt64
    }

    private static let managed = ["Recordings", "People", "Digests", "Inbox", "Videos", "Hosts"]
    private static let databaseFiles: Set<String> = ["People/people.sqlite", "People/people.sqlite-wal", "People/people.sqlite-shm", "People/people.sqlite-journal"]
    private static let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey]

    static func create(database: URL, root: URL?, tables: [String: String]) throws -> UpgradeSnapshot {
        let fm = FileManager.default
        let parent = (root ?? database.deletingLastPathComponent()).appendingPathComponent("UpgradeBackups", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw PeopleDB.Error.sql("升级备份目录是符号链接")
        }
        let id = UUID().uuidString
        let pending = parent.appendingPathComponent(".pending-\(id)", isDirectory: true)
        let verified = parent.appendingPathComponent("schema-1-\(id)", isDirectory: true)
        try fm.createDirectory(at: pending, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if fm.fileExists(atPath: pending.path) { try? fm.removeItem(at: pending) } }

        let before = try root.map(files) ?? [:]
        var manifest: [String: String] = [:]
        if let root {
            for path in before.keys.sorted() {
                let original = root.appendingPathComponent(path)
                let copy = pending.appendingPathComponent(path)
                try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: original, to: copy)
                let hash = try checksum(copy)
                guard try checksum(original) == hash else { throw PeopleDB.Error.sql("升级备份期间文件发生变化：\(path)") }
                manifest[path] = hash
            }
            try validateRecordingIndex(pending, inventory: before)
        }
        let dbCopy = pending.appendingPathComponent("People/people.sqlite")
        try fm.createDirectory(at: dbCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try copyDatabase(from: database, to: dbCopy, expected: tables)
        manifest["People/people.sqlite"] = try checksum(dbCopy)
        let snapshot = UpgradeSnapshot(root: root, inventory: before, url: verified)
        try snapshot.checkFiles()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: pending.appendingPathComponent("SHA256.json"), options: .atomic)
        try fm.moveItem(at: pending, to: verified)
        return snapshot
    }

    func checkFiles() throws {
        if let root, try Self.files(root) != inventory {
            throw PeopleDB.Error.sql("升级备份期间数据目录发生变化，请关闭其他写入方后重试")
        }
    }

    private static func files(_ root: URL) throws -> [String: FileStamp] {
        let fm = FileManager.default
        var result: [String: FileStamp] = [:]
        func visit(_ path: String) throws {
            if databaseFiles.contains(path) { return }
            let url = root.appendingPathComponent(path)
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink == false else { throw PeopleDB.Error.sql("受管路径是符号链接：\(path)") }
            if values.isDirectory == true {
                for name in try fm.contentsOfDirectory(atPath: url.path) { try visit("\(path)/\(name)") }
            } else {
                guard values.isRegularFile == true, let size = values.fileSize, let modified = values.contentModificationDate,
                      let identifier = values.fileIdentifier else { throw PeopleDB.Error.sql("无法核对受管文件：\(path)") }
                result[path] = FileStamp(size: size, modified: modified, identifier: identifier)
            }
        }
        let entries = Set(try fm.contentsOfDirectory(atPath: root.path))
        for name in managed where entries.contains(name) { try visit(name) }
        return result
    }

    private static func validateRecordingIndex(_ snapshot: URL, inventory: [String: FileStamp]) throws {
        let path = "Recordings/library.json"
        guard inventory[path] != nil else {
            if inventory.keys.contains(where: { $0.hasPrefix("Recordings/") }) {
                throw PeopleDB.Error.sql("录音目录存在文件，但缺少录音索引")
            }
            return
        }
        let list = try JSONDecoder().decode([Recording].self, from: Data(contentsOf: snapshot.appendingPathComponent(path)))
        guard Set(list.map(\.id)).count == list.count else { throw PeopleDB.Error.sql("录音索引含重复 ID") }
        for item in list where !item.textOnly {
            guard inventory["Recordings/\(item.id).wav"] != nil else {
                throw PeopleDB.Error.sql("录音索引引用的音频缺失：\(item.id)")
            }
        }
    }

    private static func checksum(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty { digest.update(data: bytes) }
        return hex(digest.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func open(_ url: URL, flags: Int32) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw PeopleDB.Error.sql("无法打开升级备份数据库")
        }
        return db
    }

    private static func copyDatabase(from source: URL, to destination: URL, expected: [String: String]) throws {
        // The caller holds BEGIN IMMEDIATE on the live database. A separate read handle
        // sees the last committed snapshot, including any committed WAL frames.
        let input = try open(source, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(input) }
        do {
            let output = try open(destination, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            defer { sqlite3_close(output) }
            guard let backup = sqlite3_backup_init(output, "main", input, "main") else {
                throw PeopleDB.Error.sql("无法建立 SQLite 快照")
            }
            let step = sqlite3_backup_step(backup, -1)
            let finish = sqlite3_backup_finish(backup)
            guard step == SQLITE_DONE, finish == SQLITE_OK,
                  try strings(output, "PRAGMA journal_mode=DELETE") == ["delete"] else {
                throw PeopleDB.Error.sql("SQLite 快照无法关闭 WAL")
            }
        }
        let fm = FileManager.default
        let wal = destination.path + "-wal"
        guard !fm.fileExists(atPath: wal) else { throw PeopleDB.Error.sql("SQLite 快照仍依赖 WAL") }
        // Only the unpublished copy is touched here. SQLite can leave its shared-memory
        // index after switching modes, even though the standalone database no longer uses it.
        let shm = destination.path + "-shm"
        if fm.fileExists(atPath: shm) { try fm.removeItem(atPath: shm) }
        let verified = try open(destination, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(verified) }
        guard try strings(verified, "PRAGMA user_version") == ["1"],
              try strings(verified, "PRAGMA integrity_check") == ["ok"],
              try fingerprints(verified) == expected else { throw PeopleDB.Error.sql("SQLite 快照核验失败") }
    }

    private static func strings(_ db: OpaquePointer, _ sql: String) throws -> [String] {
        var result: [String] = []
        try query(db, sql) { stmt in
            if let raw = sqlite3_column_text(stmt, 0) { result.append(String(cString: raw)) }
        }
        return result
    }

    private static func query(_ db: OpaquePointer, _ sql: String, row: (OpaquePointer) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw PeopleDB.Error.sql(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            try row(stmt)
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw PeopleDB.Error.sql(String(cString: sqlite3_errmsg(db))) }
    }

    /// Compare every old field, including embeddings and merge payloads, within the transaction.
    static func fingerprints(_ db: OpaquePointer) throws -> [String: String] {
        let tables = try strings(db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        var result: [String: String] = [:]
        for table in tables {
            let quoted = "\"" + table.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            var hash = SHA256()
            try query(db, "SELECT * FROM \(quoted) ORDER BY rowid") { stmt in
                for column in 0..<sqlite3_column_count(stmt) {
                    if table == "persons", String(cString: sqlite3_column_name(stmt, column)) == "avatar_key" { continue }
                    let type = sqlite3_column_type(stmt, column)
                    let value = sqlite3_column_blob(stmt, column)
                    let length = Int(sqlite3_column_bytes(stmt, column))
                    hash.update(data: Data("\(type):\(length):".utf8))
                    if let value, length > 0 { hash.update(data: Data(bytes: value, count: length)) }
                }
            }
            result[table] = hex(hash.finalize())
        }
        return result
    }
}
