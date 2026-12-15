import Foundation
import SQLite3
import Testing
import CaptainsLogKit

/// Backs up and restores between temp folders, with an unencrypted key so age never asks for a passphrase.
@Suite(.enabled(if: findExecutable("age") != nil && findExecutable("age-keygen") != nil))
struct BackupTests {
    private let root: URL
    private let store: URL
    private let backups: URL
    private let storage: LocalBackupStorage

    init() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "BackupTests-\(UUID().uuidString)")
        store = root.appending(path: "CaptainsLog")
        backups = root.appending(path: "backups")
        storage = LocalBackupStorage(directory: backups)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        _ = try await runProcess(findExecutable("age-keygen")!, arguments: ["-o", path(backups.appending(path: "identity.age"))])
        let recipient = try await runProcess(findExecutable("age-keygen")!, arguments: ["-y", path(backups.appending(path: "identity.age"))])
        try recipient.stdout.write(to: backups.appending(path: "recipient.txt"))
    }

    @Test func aBackupTakenMidWriteRestoresWhatWasCommitted() async throws {
        // An open connection with the row still in the WAL, as while the app is running.
        let db = try open(store.appending(path: "CaptainsLog.store"))
        defer { sqlite3_close(db) }
        try exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE t(x); INSERT INTO t VALUES (42);")
        try #require(FileManager.default.fileExists(atPath: path(store.appending(path: "CaptainsLog.store-wal"))))
        try Data("{}".utf8).write(to: store.appending(path: "sync-history.json"))

        let created = try await Backup.create(storeDirectory: store, storage: storage, keep: 5)
        #expect(try await Backup.backups(storage: storage).map(\.name) == [created.file.name])
        try exec(db, "INSERT INTO t VALUES (99);")

        var offered: URL?
        let aside = try await Backup.restore(created.file, storeDirectory: store, storage: storage) {
            offered = $0
            return true
        }
        #expect(aside != nil && aside == offered)
        #expect(try values(in: store.appending(path: "CaptainsLog.store")) == [42])
        #expect(FileManager.default.fileExists(atPath: path(store.appending(path: "sync-history.json"))))
        #expect(try values(in: aside!.appending(path: "CaptainsLog.store")) == [42, 99])
        try? FileManager.default.removeItem(at: root)
    }

    @Test func declinedRestoreChangesNothing() async throws {
        _ = try await runProcess("/usr/bin/sqlite3", arguments: [path(store.appending(path: "CaptainsLog.store")), "CREATE TABLE t(x); INSERT INTO t VALUES (1);"])
        let created = try await Backup.create(storeDirectory: store, storage: storage, keep: 5)
        await #expect(throws: BackupError.self) {
            _ = try await Backup.restore(created.file, storeDirectory: store, storage: storage) { _ in false }
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: path(root)).sorted()
        #expect(left == ["CaptainsLog", "backups"])
        try? FileManager.default.removeItem(at: root)
    }

    @Test func pruneKeepsTheNewestByNameAndNothingElse() async throws {
        let names = ["CaptainsLog-2026-10-01T090000.tar.xz.age", "CaptainsLog-2026-10-03T090000.tar.xz.age",
                     "CaptainsLog-2026-10-02T090000.tar.xz.age", "CaptainsLog-2026-09-01T090000.tar.xz.age.partial",
                     "notes.txt"]
        for name in names { try Data().write(to: backups.appending(path: name)) }

        #expect(try await Backup.prune(storage, keep: 2) == ["CaptainsLog-2026-10-01T090000.tar.xz.age"])
        let left = try FileManager.default.contentsOfDirectory(atPath: path(backups)).sorted()
        #expect(left == ["CaptainsLog-2026-09-01T090000.tar.xz.age.partial", "CaptainsLog-2026-10-02T090000.tar.xz.age",
                         "CaptainsLog-2026-10-03T090000.tar.xz.age", "identity.age", "notes.txt", "recipient.txt"])
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aNewKeyDecryptsBackupsWithItsPassphraseAndIsNeverReplaced() async throws {
        let keyed = root.appending(path: "keyed")
        let keyedStorage = LocalBackupStorage(directory: keyed)
        let passphrase = "correct horse battery"
        try await Backup.createKey(passphrase: passphrase, storage: keyedStorage)
        #expect(try await Backup.status(storage: keyedStorage).stage == .ready)
        let identity = try Data(contentsOf: keyed.appending(path: "identity.age"))
        #expect(String(decoding: identity, as: UTF8.self).hasPrefix("age-encryption.org/v1"))

        _ = try await runProcess("/usr/bin/sqlite3", arguments: [path(store.appending(path: "CaptainsLog.store")), "CREATE TABLE t(x); INSERT INTO t VALUES (7);"])
        let created = try await Backup.create(storeDirectory: store, storage: keyedStorage, keep: 5)
        // What a restore does, with script(1) standing in for the person typing the passphrase. A local
        // file's id is its path.
        let archive = root.appending(path: "decrypted.tar.xz")
        _ = try await runProcess(
            "/usr/bin/script",
            arguments: ["-q", "/dev/null", findExecutable("age")!, "-d", "-i", path(keyed.appending(path: "identity.age")),
                        "-o", path(archive), created.file.stored.id],
            stdinData: Data((passphrase + "\n").utf8))
        let unpacked = root.appending(path: "unpacked")
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
        _ = try await runProcess("/usr/bin/tar", arguments: ["-xJf", path(archive), "-C", path(unpacked)])
        #expect(try values(in: unpacked.appending(path: "CaptainsLog/CaptainsLog.store")) == [7])

        await #expect(throws: BackupError.self) {
            try await Backup.createKey(passphrase: "another passphrase", storage: keyedStorage)
        }
        #expect(try Data(contentsOf: keyed.appending(path: "identity.age")) == identity)
        try? FileManager.default.removeItem(at: root)
    }

    /// Fails uploading `recipient.txt`, as a dropped connection would halfway through setup.
    private struct FailingRecipient: BackupStorage {
        let base: LocalBackupStorage
        var location: String { base.location }
        func needsLogin() -> Bool { false }
        func list() throws -> [StoredFile] { try base.list() }
        func folderURL() -> URL? { base.folderURL() }
        func download(_ file: StoredFile, to destination: URL) throws { try base.download(file, to: destination) }
        func upload(_ source: URL, as name: String) throws -> StoredFile {
            if name == "recipient.txt" { throw BackupError.failed("offline") }
            return try base.upload(source, as: name)
        }
        func delete(_ file: StoredFile) throws { try base.delete(file) }
    }

    @Test func aSetupThatFailsHalfwayLeavesNoKeyAndCanBeRetried() async throws {
        let keyed = LocalBackupStorage(directory: root.appending(path: "keyed"))
        await #expect(throws: BackupError.self) {
            try await Backup.createKey(passphrase: "correct horse battery", storage: FailingRecipient(base: keyed))
        }
        #expect(try keyed.list().isEmpty)

        // Even when the identity couldn't be taken back, it never had a recipient, so a retry replaces it.
        try Data("stale".utf8).write(to: keyed.directory.appending(path: "identity.age"))
        try await Backup.createKey(passphrase: "correct horse battery", storage: keyed)
        #expect(try Data(contentsOf: keyed.directory.appending(path: "identity.age")) != Data("stale".utf8))
        #expect(try await Backup.status(storage: keyed).stage == .ready)
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aShortPassphraseMakesNoKey() async throws {
        let keyed = root.appending(path: "keyed")
        await #expect(throws: BackupError.self) {
            try await Backup.createKey(passphrase: "short", storage: LocalBackupStorage(directory: keyed))
        }
        #expect(!FileManager.default.fileExists(atPath: path(keyed.appending(path: "identity.age"))))
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - SQLite

    private func open(_ url: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open(path(url), &db) == SQLITE_OK, let db else { throw BackupError.failed("open") }
        return db
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw BackupError.failed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func values(in url: URL) throws -> [Int] {
        let db = try open(url)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT x FROM t ORDER BY x", -1, &statement, nil) == SQLITE_OK else {
            throw BackupError.failed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var result: [Int] = []
        while sqlite3_step(statement) == SQLITE_ROW { result.append(Int(sqlite3_column_int64(statement, 0))) }
        return result
    }

    private func path(_ url: URL) -> String { url.path(percentEncoded: false) }
}
