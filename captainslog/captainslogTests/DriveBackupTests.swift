import Foundation
import Synchronization
import Testing
import CaptainsLogKit

/// Backups through `DriveBackupStorage`, against a stand-in for Drive, with an unencrypted key so age never
/// asks for a passphrase.
@Suite(.enabled(if: findExecutable("age") != nil && findExecutable("age-keygen") != nil))
struct DriveBackupTests {
    /// Folders and files in memory, answering the calls `GoogleDriveAPI` makes.
    private final class Drive: Sendable {
        struct Item {
            let id: String
            var name: String
            var parent: String?
            var tag: String?
            var data = Data()
            var trashed = false
        }

        private struct State {
            var items: [Item] = []
            var uploads: [String: (name: String, parent: String)] = [:]
            var next = 0
        }

        private let state = Mutex(State())
        /// Files per page of a listing.
        let pageSize: Int

        init(pageSize: Int = 100) {
            self.pageSize = pageSize
        }

        func add(_ name: String, in parent: String? = nil, tag: String? = nil, data: Data = Data()) -> String {
            state.withLock {
                $0.next += 1
                let id = "id\($0.next)"
                $0.items.append(Item(id: id, name: name, parent: parent, tag: tag, data: data))
                return id
            }
        }

        func items(in parent: String) -> [Item] { state.withLock { $0.items.filter { $0.parent == parent } } }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url!
            if url.host == "oauth2.googleapis.com" {
                return (Data(#"{"access_token":"token","expires_in":3600}"#.utf8), response(url, 200))
            }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer token")
            let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)!
                .queryItems ?? []).map { ($0.name, $0.value ?? "") })
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            return state.withLock { state in
                switch (request.httpMethod!, url.host!, url.path) {
                case ("GET", _, "/drive/v3/files"):
                    let q = query["q"]!
                    let found: [Item]
                    if let tag = q.firstMatch(of: /value='([^']+)'/)?.output.1 {
                        found = state.items.filter { $0.tag == String(tag) && !$0.trashed }
                    } else {
                        let parent = String(q.firstMatch(of: /'([^']+)' in parents/)!.output.1)
                        found = state.items.filter { $0.parent == parent && !$0.trashed }
                    }
                    let start = Int(query["pageToken"] ?? "0")!
                    var page: [String: Any] = ["files": found.dropFirst(start).prefix(pageSize).map(describe)]
                    if start + pageSize < found.count { page["nextPageToken"] = String(start + pageSize) }
                    return (json(page), response(url, 200))
                case ("POST", _, "/drive/v3/files"):
                    state.next += 1
                    let tag = (body["appProperties"] as? [String: String])?["captainslog"]
                    let item = Item(id: "id\(state.next)", name: body["name"] as! String, tag: tag)
                    state.items.append(item)
                    return (json(describe(item)), response(url, 200))
                case ("POST", _, "/upload/drive/v3/files"):
                    #expect(query["uploadType"] == "resumable")
                    state.next += 1
                    let session = "session\(state.next)"
                    state.uploads[session] = (body["name"] as! String, (body["parents"] as! [String])[0])
                    return (Data(), response(url, 200, headers: ["Location": "https://upload.test/\(session)"]))
                case ("PUT", "upload.test", let path):
                    let upload = state.uploads.removeValue(forKey: String(path.dropFirst()))!
                    state.next += 1
                    let item = Item(id: "id\(state.next)", name: upload.name, parent: upload.parent, data: request.httpBody!)
                    state.items.append(item)
                    return (json(describe(item)), response(url, 200))
                case ("GET", _, let path) where query["alt"] == "media":
                    let id = String(path.split(separator: "/").last!)
                    return (state.items.first { $0.id == id }!.data, response(url, 200))
                case ("PATCH", _, let path):
                    let id = String(path.split(separator: "/").last!)
                    #expect(body["trashed"] as? Bool == true)
                    let index = state.items.firstIndex { $0.id == id }!
                    state.items[index].trashed = true
                    return (json(["id": id]), response(url, 200))
                default:
                    Issue.record("Unexpected \(request.httpMethod!) \(url)")
                    return (Data(), response(url, 404))
                }
            }
        }

        private func describe(_ item: Item) -> [String: Any] {
            ["id": item.id, "name": item.name, "size": String(item.data.count)]
        }

        private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

        private func response(_ url: URL, _ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        }
    }

    private let root = FileManager.default.temporaryDirectory.appending(path: "DriveBackupTests-\(UUID().uuidString)")

    private func storage(_ drive: Drive, sandbox: Bool) -> DriveBackupStorage {
        let login = GoogleCredentials(clientID: "id", clientSecret: "secret", refreshToken: "refresh")
        let auth = GoogleAuth(store: GoogleCredentialStore(load: { login }, delete: { _ in }), send: drive.send)
        return DriveBackupStorage(api: GoogleDriveAPI(auth: auth, send: drive.send), sandbox: sandbox)
    }

    /// A folder tagged `tag` holding an unencrypted key.
    private func keyedFolder(in drive: Drive, tag: String) async throws -> String {
        let keygen = findExecutable("age-keygen")!
        let identity = try await runProcess(keygen, arguments: []).stdout
        let recipient = try await runProcess(keygen, arguments: ["-y"], stdinData: identity).stdout
        let folder = drive.add("Captain's Log backups", tag: tag)
        _ = drive.add("identity.age", in: folder, data: identity)
        _ = drive.add("recipient.txt", in: folder, data: recipient)
        return folder
    }

    @Test func backsUpPrunesToTheTrashAndRestoresInItsOwnFolder() async throws {
        let drive = Drive()
        let real = try await keyedFolder(in: drive, tag: "backups")
        let sandbox = try await keyedFolder(in: drive, tag: "backups-sandbox")
        let store = root.appending(path: "CaptainsLog")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        _ = try await runProcess("/usr/bin/sqlite3", arguments: [store.appending(path: "CaptainsLog.store").path(percentEncoded: false), "CREATE TABLE t(x); INSERT INTO t VALUES (5);"])
        defer { try? FileManager.default.removeItem(at: root) }

        let storage = storage(drive, sandbox: false)
        let first = try await Backup.create(storeDirectory: store, storage: storage, keep: 1, now: Date(timeIntervalSince1970: 1_800_000_000))
        let second = try await Backup.create(storeDirectory: store, storage: storage, keep: 1, now: Date(timeIntervalSince1970: 1_800_086_400))
        #expect(second.pruned == [first.file.name])
        #expect(try await Backup.backups(storage: storage).map(\.name) == [second.file.name])
        // Pruned to the trash, not deleted.
        #expect(drive.items(in: real).filter(\.trashed).map(\.name) == [first.file.name])
        #expect(drive.items(in: sandbox).map(\.name) == ["identity.age", "recipient.txt"])
        #expect(try await storage.folderURL() == URL(string: "https://drive.google.com/drive/folders/\(real)"))

        let aside = try await Backup.restore(second.file, storeDirectory: store, storage: storage) { _ in true }
        #expect(aside != nil)
        let restored = try await runProcess("/usr/bin/sqlite3", arguments: [store.appending(path: "CaptainsLog.store").path(percentEncoded: false), "SELECT x FROM t"])
        #expect(String(decoding: restored.stdout, as: UTF8.self) == "5\n")
    }

    /// A listing cut short would read as a missing key, and ask for a new one.
    @Test func readsEveryPageOfTheFolder() async throws {
        let drive = Drive(pageSize: 2)
        let real = try await keyedFolder(in: drive, tag: "backups")
        _ = drive.add("CaptainsLog-2026-10-01T090000.tar.xz.age", in: real)
        let storage = storage(drive, sandbox: false)
        #expect(try await storage.list().map(\.name) == ["identity.age", "recipient.txt", "CaptainsLog-2026-10-01T090000.tar.xz.age"])
    }

    /// A sandbox's own login reaches the real folder too; only the tag keeps it out.
    @Test func aSandboxListsAndUploadsOnlyInAFolderOfItsOwn() async throws {
        let drive = Drive()
        let real = try await keyedFolder(in: drive, tag: "backups")
        _ = drive.add("CaptainsLog-2026-10-01T090000.tar.xz.age", in: real)
        let file = root.appending(path: "recipient.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("age1x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try await storage(drive, sandbox: true).list().isEmpty)
        _ = try await storage(drive, sandbox: true).upload(file, as: "recipient.txt")
        #expect(drive.items(in: real).count == 3)
        #expect(try await storage(drive, sandbox: true).list().map(\.name) == ["recipient.txt"])
    }

    /// Each backup run makes a new storage, so the folder made on the first upload must be found by its tag.
    @Test func uploadingCreatesTheFolderOnlyWhenThereIsNone() async throws {
        let drive = Drive()
        let file = root.appending(path: "recipient.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("age1x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try await storage(drive, sandbox: false).folderURL() == nil)
        let uploaded = try await storage(drive, sandbox: false).upload(file, as: "recipient.txt")
        #expect(uploaded.size == 5)
        _ = try await storage(drive, sandbox: false).upload(file, as: "identity.age")
        let folder = try #require(try await storage(drive, sandbox: false).folderURL()).lastPathComponent
        #expect(drive.items(in: folder).map(\.name) == ["recipient.txt", "identity.age"])
    }
}
