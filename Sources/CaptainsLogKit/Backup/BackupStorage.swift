import Foundation

/// A file in the backup folder. `id` is Drive's file id, or a local file's path.
public struct StoredFile: Equatable, Sendable {
    public let id: String
    public let name: String
    public let size: Int64
}

/// The folder backups and their key live in: a Drive folder, or a local one for tests and `CAPTAINSLOG_BACKUP_DIR`.
public protocol BackupStorage: Sendable {
    /// Where, for messages.
    var location: String { get }
    /// Whether it needs a Google login with the Drive scope first. No network, no prompt.
    func needsLogin() throws -> Bool
    /// Every file in the folder; empty when there's no folder yet.
    func list() async throws -> [StoredFile]
    /// The folder, to open in a browser or Finder. Nil when there's none yet.
    func folderURL() async throws -> URL?
    func download(_ file: StoredFile, to destination: URL) async throws
    /// Appears whole or not at all. Creates the folder if needed.
    func upload(_ source: URL, as name: String) async throws -> StoredFile
    func delete(_ file: StoredFile) async throws
}

public struct LocalBackupStorage: BackupStorage {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var location: String { directory.path(percentEncoded: false) }

    public func needsLogin() -> Bool { false }

    public func list() throws -> [StoredFile] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return urls.map { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return StoredFile(id: url.path(percentEncoded: false), name: url.lastPathComponent, size: Int64(size))
        }
    }

    public func folderURL() -> URL? {
        FileManager.default.fileExists(atPath: location) ? directory : nil
    }

    public func download(_ file: StoredFile, to destination: URL) throws {
        try FileManager.default.copyItem(at: URL(filePath: file.id), to: destination)
    }

    /// Copied under a `.partial` name and renamed.
    public func upload(_ source: URL, as name: String) throws -> StoredFile {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let final = directory.appending(path: name)
        let partial = directory.appending(path: name + ".partial")
        try? fm.removeItem(at: partial)
        try fm.copyItem(at: source, to: partial)
        try fm.moveItem(at: partial, to: final)
        let size = (try? final.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return StoredFile(id: final.path(percentEncoded: false), name: name, size: Int64(size))
    }

    public func delete(_ file: StoredFile) throws {
        try FileManager.default.removeItem(at: URL(filePath: file.id))
    }
}

/// A folder the app creates in the top of My Drive and finds again by its tag, wherever the user moves it.
/// A sandbox has a folder and tag of its own, so it never lists, prunes or restores the real backups,
/// though its own login reaches them.
public actor DriveBackupStorage: BackupStorage {
    private let api: GoogleDriveAPI
    private let folderName: String
    private let tag: String
    private var folderID: String?

    public init(api: GoogleDriveAPI = .shared, sandbox: Bool = Store.isScratch) {
        self.api = api
        folderName = sandbox ? "Captain's Log backups (sandbox)" : "Captain's Log backups"
        tag = sandbox ? "backups-sandbox" : "backups"
    }

    public nonisolated var location: String { "Google Drive › \(folderName)" }

    public nonisolated func needsLogin() throws -> Bool {
        try GoogleKeychain.grantedScopes()?.contains(GoogleLogin.driveScope) != true
    }

    public func list() async throws -> [StoredFile] {
        guard let folder = try await folder(create: false) else { return [] }
        return try await api.files(in: folder).map { StoredFile(id: $0.id, name: $0.name, size: Int64($0.size ?? "") ?? 0) }
    }

    public func folderURL() async throws -> URL? {
        try await folder(create: false).map { URL(string: "https://drive.google.com/drive/folders/\($0)")! }
    }

    public func download(_ file: StoredFile, to destination: URL) async throws {
        try await api.download(id: file.id).write(to: destination)
    }

    public func upload(_ source: URL, as name: String) async throws -> StoredFile {
        let folder = try await folder(create: true)!
        let data = try Data(contentsOf: source)
        let file = try await api.upload(data, name: name, to: folder)
        return StoredFile(id: file.id, name: file.name, size: Int64(file.size ?? "") ?? Int64(data.count))
    }

    public func delete(_ file: StoredFile) async throws {
        try await api.trash(id: file.id)
    }

    /// The oldest, should two ever exist.
    private func folder(create: Bool) async throws -> String? {
        if let folderID { return folderID }
        if let found = try await api.folders(tagged: tag).first {
            folderID = found.id
        } else if create {
            folderID = try await api.createFolder(name: folderName, tag: tag).id
        }
        return folderID
    }
}
