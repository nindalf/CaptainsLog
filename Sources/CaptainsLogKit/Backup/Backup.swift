import Foundation
import os

private let logger = Logger(subsystem: "com.nindalf.captainslog", category: "backup")

public enum BackupError: Error, LocalizedError {
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .failed(let message): message
        }
    }
}

/// Encrypted snapshots of the store in Google Drive, made by the app on a schedule and by `captains-log backup`,
/// and brought back by `captains-log restore`, under a key made by Settings → Backups or `captains-log backup-setup`.
public enum Backup {
    /// How far setup has got, in the order the steps happen.
    public enum Stage: Int, Comparable, Sendable {
        case needsLogin, needsAge, needsKey, ready

        public static func < (lhs: Stage, rhs: Stage) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct File: Equatable, Sendable {
        public let stored: StoredFile
        public let date: Date

        public var name: String { stored.name }
        public var size: Int64 { stored.size }
    }

    public struct Status: Equatable, Sendable {
        public let stage: Stage
        /// Newest first.
        public let backups: [File]
        /// The backup folder, once there is one.
        public let folderURL: URL?
    }

    public struct Created: Sendable {
        public let file: File
        /// Names of the old backups deleted to keep the newest `keep`.
        public let pruned: [String]
    }

    private static let identityName = "identity.age"
    private static let recipientName = "recipient.txt"

    /// A Drive folder, or the local folder `CAPTAINSLOG_BACKUP_DIR` names.
    public static var defaultStorage: any BackupStorage {
        if let dir = ProcessInfo.processInfo.environment["CAPTAINSLOG_BACKUP_DIR"] {
            return LocalBackupStorage(directory: URL(filePath: dir))
        }
        return DriveBackupStorage()
    }

    private static var notLoggedIn: BackupError {
        .failed("Not logged in to Google Drive. Log in in Captain's Log's Settings → Backups.")
    }

    /// The login and age are checked without the network; the key and the backups need it.
    public static func status(storage: any BackupStorage = defaultStorage) async throws -> Status {
        if try storage.needsLogin() { return Status(stage: .needsLogin, backups: [], folderURL: nil) }
        if findExecutable("age") == nil || findExecutable("age-keygen") == nil {
            return Status(stage: .needsAge, backups: [], folderURL: nil)
        }
        let files = try await storage.list()
        let folderURL = try await storage.folderURL()
        guard hasKey(files) else { return Status(stage: .needsKey, backups: [], folderURL: folderURL) }
        return Status(stage: .ready, backups: backups(in: files), folderURL: folderURL)
    }

    /// Newest first. Dates come from the names `create` writes, in local time.
    public static func backups(in files: [StoredFile]) -> [File] {
        let formatter = stampFormatter()
        return files.compactMap { file -> File? in
            let name = file.name
            guard name.hasPrefix("CaptainsLog-"), name.hasSuffix(".tar.xz.age"),
                let date = formatter.date(from: String(name.dropFirst(12).prefix(17)))
            else { return nil }
            return File(stored: file, date: date)
        }
        .sorted { $0.date > $1.date }
    }

    public static func backups(storage: any BackupStorage = defaultStorage) async throws -> [File] {
        backups(in: try await storage.list())
    }

    private static func hasKey(_ files: [StoredFile]) -> Bool {
        files.contains { $0.name == identityName } && files.contains { $0.name == recipientName }
    }

    /// Due when the last success is `interval` old, so sleep, a closed lid or a restart only delays it.
    public static func isDue(_ entry: SyncHistory.Entry?, interval: TimeInterval, now: Date = .now) -> Bool {
        guard let lastSuccess = entry?.lastSuccess else { return true }
        return now.timeIntervalSince(lastSuccess) >= interval
    }

    // MARK: - Backing up

    /// Backs up the store into Google Drive, then deletes all but the newest `keep`.
    public static func run(keep: Int) async throws -> Created {
        let storage = defaultStorage
        if try storage.needsLogin() { throw notLoggedIn }
        return try await create(storeDirectory: Store.directory, storage: storage, keep: keep)
    }

    /// Encrypts a consistent snapshot of the store and `sync-history.json` to the backup key's recipient, then prunes.
    public static func create(
        storeDirectory: URL, storage: any BackupStorage, keep: Int, now: Date = .now
    ) async throws -> Created {
        guard keep > 0 else { throw BackupError.failed("Keep at least one backup, not \(keep)") }
        let files = try await storage.list()
        // Never encrypt to a key nobody can decrypt with.
        guard hasKey(files), let recipientFile = files.first(where: { $0.name == recipientName }) else {
            throw BackupError.failed(
                "No backup key in \(storage.location). Set up backups in Captain's Log's Settings → Backups.")
        }
        let age = try ageExecutable()
        let store = storeDirectory.appending(path: "CaptainsLog.store")
        guard exists(store) else {
            throw BackupError.failed("No store at \(storeDirectory.path(percentEncoded: false))")
        }

        let fm = FileManager.default
        let tmp = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: tmp) }
        let recipient = tmp.appending(path: recipientName)
        try await storage.download(recipientFile, to: recipient)
        let folder = tmp.appending(path: "CaptainsLog")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)

        let snapshot = folder.appending(path: "CaptainsLog.store")
        try SQLiteFile.snapshot(store, to: snapshot)
        let check = try SQLiteFile.integrityCheck(snapshot)
        guard check == "ok" else { throw BackupError.failed("Snapshot failed integrity_check: \(check)") }
        let history = storeDirectory.appending(path: "sync-history.json")
        if exists(history) { try fm.copyItem(at: history, to: folder.appending(path: "sync-history.json")) }

        let archive = tmp.appending(path: "CaptainsLog.tar.xz")
        try await run("/usr/bin/tar", ["-cJf", path(archive), "-C", path(tmp), "CaptainsLog"], timeout: .seconds(300))

        let name = "CaptainsLog-\(stampFormatter().string(from: now)).tar.xz.age"
        let encrypted = tmp.appending(path: name)
        try await run(age, ["-R", path(recipient), "-o", path(encrypted), path(archive)], timeout: .seconds(300))
        let uploaded = try await storage.upload(encrypted, as: name)
        logger.info("Backed up to \(name)")

        let pruned = try await prune(storage, keep: keep)
        return Created(file: File(stored: uploaded, date: now), pruned: pruned)
    }

    /// Deletes all but the newest `keep` backups, by the date in their names. Returns the deleted backups' names.
    public static func prune(_ storage: any BackupStorage, keep: Int) async throws -> [String] {
        var pruned: [String] = []
        for file in backups(in: try await storage.list()).dropFirst(keep) {
            do {
                try await storage.delete(file.stored)
                pruned.append(file.name)
            } catch {
                logger.error("Couldn't prune \(file.name): \(error)")
            }
        }
        return pruned
    }

    // MARK: - Restoring

    /// Throws why a restore can't start, if it can't.
    public static func checkCanRestore(storage: any BackupStorage = defaultStorage) async throws {
        if try storage.needsLogin() { throw notLoggedIn }
        _ = try ageExecutable()
        guard try await storage.list().contains(where: { $0.name == identityName }) else {
            throw BackupError.failed("No backup key in \(storage.location), so there's nothing to restore from.")
        }
    }

    /// Replaces the store with `backup`. Downloads, decrypts, unpacks and checks it in a temporary folder first;
    /// age asks for the passphrase on the terminal. Then `confirm` is told where the current data folder will
    /// move, if there is one, and nothing changes unless it returns true. Returns where the previous data went.
    public static func restore(
        _ backup: File, storeDirectory: URL = Store.directory, storage: any BackupStorage = defaultStorage, now: Date = .now,
        confirm: (_ aside: URL?) -> Bool
    ) async throws -> URL? {
        let age = try ageExecutable()
        let fm = FileManager.default
        let tmp = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: tmp) }

        guard let identityFile = try await storage.list().first(where: { $0.name == identityName }) else {
            throw BackupError.failed("No backup key in \(storage.location), so nothing changed.")
        }
        let identity = tmp.appending(path: identityName)
        try await storage.download(identityFile, to: identity)
        let encrypted = tmp.appending(path: backup.name)
        try await storage.download(backup.stored, to: encrypted)

        // The private key is decrypted inside age, so it never touches the disk.
        let archive = tmp.appending(path: "backup.tar.xz")
        do {
            try await runInteractiveProcess(age, arguments: ["-d", "-i", path(identity), "-o", path(archive), path(encrypted)])
        } catch ProcessError.nonZeroExit {
            throw BackupError.failed("Couldn't decrypt the backup, so nothing changed.")
        }
        let unpacked = tmp.appending(path: "unpacked")
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: false)
        try await run("/usr/bin/tar", ["-xJf", path(archive), "-C", path(unpacked)], timeout: .seconds(300))

        let restored = unpacked.appending(path: "CaptainsLog")
        let store = restored.appending(path: "CaptainsLog.store")
        guard exists(store) else { throw BackupError.failed("The backup has no CaptainsLog.store; nothing changed.") }
        let check = try SQLiteFile.integrityCheck(store)
        guard check == "ok" else { throw BackupError.failed("The backup failed integrity_check, so nothing changed: \(check)") }

        let hadStore = exists(storeDirectory)
        let aside = storeDirectory.deletingLastPathComponent().appending(
            path: "\(storeDirectory.lastPathComponent)-before-restore-\(stampFormatter().string(from: now))")
        guard confirm(hadStore ? aside : nil) else { throw BackupError.failed("Cancelled; nothing changed.") }

        if hadStore { try fm.moveItem(at: storeDirectory, to: aside) }
        do {
            try fm.createDirectory(at: storeDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: restored, to: storeDirectory)
        } catch {
            if hadStore { try? fm.moveItem(at: aside, to: storeDirectory) }
            throw error
        }
        logger.info("Restored \(backup.name)")
        return hadStore ? aside : nil
    }

    // MARK: - Key

    public static let minimumPassphraseLength = 8

    /// Creates the key backups encrypt to: `identity.age`, the private key encrypted with `passphrase`, and
    /// `recipient.txt`, its public key. Refuses if a key exists, since replacing it would make every existing
    /// backup unreadable.
    public static func createKey(passphrase: String, storage: any BackupStorage = defaultStorage) async throws {
        guard passphrase.count >= minimumPassphraseLength else {
            throw BackupError.failed("The passphrase needs at least \(minimumPassphraseLength) characters.")
        }
        // age reads a passphrase line by line, so a newline would end it early.
        guard !passphrase.contains(where: \.isNewline) else {
            throw BackupError.failed("The passphrase can't contain a line break.")
        }
        if try storage.needsLogin() { throw notLoggedIn }
        guard let age = findExecutable("age"), let keygen = findExecutable("age-keygen") else {
            throw BackupError.failed("age not found. Run: brew install age")
        }
        // An identity alone is left from a setup that failed halfway: nothing can have been encrypted to it.
        let files = try await storage.list()
        let strays = files.filter { $0.name == identityName }
        guard strays.isEmpty || (!files.contains { $0.name == recipientName } && backups(in: files).isEmpty) else {
            throw BackupError.failed("\(storage.location) already has a backup key. Backups are set up; not replacing it.")
        }

        // The private key only ever exists unencrypted in memory, and in a fifo nobody else can open.
        let identity = try await runProcess(keygen, arguments: []).stdout
        let recipient = try await runProcess(keygen, arguments: ["-y"], stdinData: identity).stdout
        let recipientLine = String(decoding: recipient, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        let fm = FileManager.default
        let tmp = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: tmp) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path(tmp))
        let fifo = tmp.appending(path: "identity")
        guard mkfifo(path(fifo), 0o600) == 0 else {
            throw BackupError.failed("Couldn't create a fifo: \(String(cString: strerror(errno)))")
        }
        let identityFile = tmp.appending(path: identityName)
        try await encrypt(identity, through: fifo, to: identityFile, passphrase: passphrase, age: age)

        // Decrypt it straight back, so a key that doesn't open with this passphrase is never saved.
        let check = try? await runProcess(
            "/usr/bin/script",
            arguments: ["-q", "/dev/null", "/bin/sh", "-c", "\"$0\" -d \"$1\" | \"$2\" -y", age, path(identityFile), keygen],
            stdinData: Data((passphrase + "\n").utf8))
        let decrypted = check.map { String(decoding: $0.stdout, as: UTF8.self) } ?? ""
        guard decrypted.firstMatch(of: /age1[0-9a-z]+/).map({ String($0.output) }) == recipientLine else {
            throw BackupError.failed("The new key didn't decrypt with the passphrase. Nothing was saved; try again.")
        }

        let recipientFile = tmp.appending(path: recipientName)
        try recipient.write(to: recipientFile)
        for stray in strays { try await storage.delete(stray) }
        // The identity first, and taken back if the recipient fails, so a recipient never exists without it.
        let uploadedIdentity = try await storage.upload(identityFile, as: identityName)
        do {
            _ = try await storage.upload(recipientFile, as: recipientName)
        } catch {
            try? await storage.delete(uploadedIdentity)
            throw error
        }
        logger.info("Created the backup key")
    }

    /// `age -p` reads the passphrase only from a terminal, so script(1) gives it one, and its stdin with it. The
    /// key goes in through `fifo` instead.
    private static func encrypt(
        _ identity: Data, through fifo: URL, to output: URL, passphrase: String, age: String
    ) async throws {
        let fifoPath = path(fifo)
        // Opening a fifo to write blocks until something opens it to read: age, or the unblocking below.
        let writer = Task.detached(priority: .utility) {
            let fd = open(fifoPath, O_WRONLY)
            guard fd >= 0 else { return }
            // A reader gone mid-write gives EPIPE, not a SIGPIPE that would kill the app.
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try? handle.write(contentsOf: identity)
        }
        var failed = false
        do {
            _ = try await runProcess(
                "/usr/bin/script", arguments: ["-q", "/dev/null", age, "-p", "-o", path(output), fifoPath],
                stdinData: Data("\(passphrase)\n\(passphrase)\n".utf8), timeout: .seconds(60))
        } catch {
            failed = true
        }
        // If age never opened the fifo, the writer is still waiting. Hold a reader open until it has finished.
        let unblock = open(fifoPath, O_RDONLY | O_NONBLOCK)
        await writer.value
        if unblock >= 0 { close(unblock) }
        if failed { throw BackupError.failed("age failed to encrypt the key.") }
    }

    // MARK: - Helpers

    private static func stampFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HHmmss"
        return formatter
    }

    private static func ageExecutable() throws -> String {
        guard let age = findExecutable("age") else { throw BackupError.failed("age not found. Run: brew install age") }
        return age
    }

    private static func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "CaptainsLog-backup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func run(_ executable: String, _ arguments: [String], timeout: Duration) async throws {
        do {
            _ = try await runProcess(executable, arguments: arguments, timeout: timeout)
        } catch ProcessError.nonZeroExit(_, let stderr) {
            let name = URL(filePath: executable).lastPathComponent
            throw BackupError.failed("\(name) failed: \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: path(url))
    }

    private static func path(_ url: URL) -> String { url.path(percentEncoded: false) }
}
