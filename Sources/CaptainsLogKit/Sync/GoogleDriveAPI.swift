import Foundation

// The Google Drive API calls backups make. Under the `drive.file` scope the app sees only the files its
// OAuth client created, so nothing else in the user's Drive is readable or writable through the login.

public struct GoogleDriveFile: Decodable, Sendable, Equatable {
    public let id: String
    public let name: String
    /// Bytes, as a decimal string; folders have none.
    public let size: String?
}

private struct GoogleDrivePage: Decodable {
    let files: [GoogleDriveFile]?
    let nextPageToken: String?
}

public struct GoogleDriveAPI: Sendable {
    public static let shared = GoogleDriveAPI(auth: .shared, send: urlSessionSend)

    static let folderType = "application/vnd.google-apps.folder"
    private static let fileFields = "id,name,size"

    private let auth: GoogleAuth
    private let send: HTTPSend

    public init(auth: GoogleAuth, send: @escaping HTTPSend) {
        self.auth = auth
        self.send = send
    }

    /// Folders, wherever the user moved them, tagged `captainslog=<tag>` when created; oldest first.
    public func folders(tagged tag: String) async throws -> [GoogleDriveFile] {
        try await list(
            query: "mimeType = '\(Self.folderType)' and appProperties has { key='captainslog' and value='\(tag)' } and trashed = false",
            orderBy: "createdTime")
    }

    /// In My Drive's top level.
    public func createFolder(name: String, tag: String) async throws -> GoogleDriveFile {
        let metadata: [String: Any] = ["name": name, "mimeType": Self.folderType, "appProperties": ["captainslog": tag]]
        let data = try await request("POST", "drive/v3/files", query: ["fields": Self.fileFields]) {
            $0.httpBody = try JSONSerialization.data(withJSONObject: metadata)
            $0.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }.0
        return try JSONDecoder().decode(GoogleDriveFile.self, from: data)
    }

    /// Every file in the folder, not in the trash.
    public func files(in folderID: String) async throws -> [GoogleDriveFile] {
        try await list(query: "'\(folderID)' in parents and trashed = false", orderBy: "name")
    }

    /// A resumable upload in one piece: Drive shows the file only once all of it has arrived.
    public func upload(_ data: Data, name: String, to folderID: String) async throws -> GoogleDriveFile {
        let metadata: [String: Any] = ["name": name, "parents": [folderID]]
        let (_, started) = try await request(
            "POST", "upload/drive/v3/files", query: ["uploadType": "resumable", "fields": Self.fileFields]
        ) {
            $0.httpBody = try JSONSerialization.data(withJSONObject: metadata)
            $0.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            $0.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
            $0.setValue(String(data.count), forHTTPHeaderField: "X-Upload-Content-Length")
        }
        guard let location = started.value(forHTTPHeaderField: "Location"), let session = URL(string: location) else {
            throw GoogleAPIError.http(service: "Google Drive", status: started.statusCode, message: "No upload URL", reason: nil)
        }
        let body = try await auth.send("Google Drive", via: send) { token in
            var request = URLRequest(url: session, timeoutInterval: 600)
            request.httpMethod = "PUT"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
            return request
        }.0
        return try JSONDecoder().decode(GoogleDriveFile.self, from: body)
    }

    public func download(id: String) async throws -> Data {
        try await request("GET", "drive/v3/files/\(id)", query: ["alt": "media"], timeout: 600) { _ in }.0
    }

    /// To the trash rather than deleted, so a mistaken prune can be undone in Drive for 30 days.
    public func trash(id: String) async throws {
        _ = try await request("PATCH", "drive/v3/files/\(id)", query: ["fields": "id"]) {
            $0.httpBody = Data(#"{"trashed":true}"#.utf8)
            $0.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
    }

    /// Every page, to the last: a partial list would look like a missing key.
    private func list(query: String, orderBy: String) async throws -> [GoogleDriveFile] {
        var files: [GoogleDriveFile] = []
        var token: String?
        repeat {
            var parameters = [
                "q": query, "orderBy": orderBy, "pageSize": "1000", "spaces": "drive",
                "fields": "nextPageToken,files(\(Self.fileFields))",
            ]
            parameters["pageToken"] = token
            let data = try await request("GET", "drive/v3/files", query: parameters) { _ in }.0
            let page = try JSONDecoder().decode(GoogleDrivePage.self, from: data)
            files += page.files ?? []
            if let next = page.nextPageToken, next == token { throw GoogleAPIError.repeatedPage }
            token = page.nextPageToken
        } while token != nil
        return files
    }

    private func request(
        _ method: String, _ path: String, query: [String: String], timeout: TimeInterval = 60,
        _ configure: (inout URLRequest) throws -> Void
    ) async throws -> (Data, HTTPURLResponse) {
        let url = Self.url(path, query: query)
        return try await auth.send("Google Drive", via: send) { token in
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            try configure(&request)
            return request
        }
    }

    static func url(_ path: String, query: [String: String]) -> URL {
        var components = URLComponents(string: "https://www.googleapis.com/\(path)")!
        components.percentEncodedQuery = GoogleOAuth.formEncoded(query)
        return components.url!
    }
}
