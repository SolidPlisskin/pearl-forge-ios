import Foundation

/// A file or folder in Google Drive, as Pearl Forge sees it. With the access
/// Pearl Forge asks for, Drive only shows it what Pearl Forge itself made.
struct DriveFile: Decodable, Equatable {
    var id: String
    var name: String
    var mimeType: String
    var parents: [String]?
    var md5Checksum: String?
    var createdTime: String?
    var modifiedTime: String?
    var appProperties: [String: String]?

    var isFolder: Bool { mimeType == DriveClient.folderType }
}

/// The Google Drive calls the sync needs: list everything, make folders,
/// upload, download, and move things to Drive's trash (kept 30 days there).
struct DriveClient: Sendable {
    static let folderType = "application/vnd.google-apps.folder"

    /// "https://www.googleapis.com", or a stand-in for tests.
    var baseURL: URL
    var session: URLSession
    /// An access token; `true` asks for a fresh one after Google turned the
    /// last one down.
    var token: @Sendable (_ refresh: Bool) async throws -> String

    init(baseURL: URL = URL(string: "https://www.googleapis.com")!, session: URLSession = .shared,
         token: @escaping @Sendable (Bool) async throws -> String) {
        self.baseURL = baseURL
        self.session = session
        self.token = token
    }

    private static let fileFields = "id,name,mimeType,parents,md5Checksum,createdTime,modifiedTime,appProperties"

    /// Everything Pearl Forge has in Drive that isn't in the trash.
    func listAll() async throws -> [DriveFile] {
        struct Page: Decodable {
            var files: [DriveFile]
            var nextPageToken: String?
        }
        var files: [DriveFile] = []
        var pageToken: String?
        repeat {
            var query = [URLQueryItem(name: "q", value: "trashed = false"),
                         URLQueryItem(name: "spaces", value: "drive"),
                         URLQueryItem(name: "pageSize", value: "1000"),
                         URLQueryItem(name: "fields", value: "nextPageToken,files(\(Self.fileFields))")]
            if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let page: Page = try decode(try await send("GET", "drive/v3/files", query: query))
            files += page.files
            pageToken = page.nextPageToken
        } while pageToken != nil
        return files
    }

    func createFolder(_ name: String, in parent: String?, appProperties: [String: String]? = nil) async throws -> DriveFile {
        var metadata: [String: Any] = ["name": name, "mimeType": Self.folderType]
        if let parent { metadata["parents"] = [parent] }
        if let appProperties { metadata["appProperties"] = appProperties }
        return try decode(try await send("POST", "drive/v3/files", query: fieldsQuery,
                                         json: metadata))
    }

    /// Uploads a new file into a folder.
    func upload(_ data: Data, named name: String, in parent: String) async throws -> DriveFile {
        try await resumableUpload(data, method: "POST", path: "upload/drive/v3/files",
                                  metadata: ["name": name, "parents": [parent]])
    }

    /// Replaces an existing file's contents.
    func update(_ id: String, with data: Data) async throws -> DriveFile {
        try await resumableUpload(data, method: "PATCH", path: "upload/drive/v3/files/\(id)", metadata: [:])
    }

    func download(_ id: String) async throws -> Data {
        try await send("GET", "drive/v3/files/\(id)", query: [URLQueryItem(name: "alt", value: "media")])
    }

    /// Moves a file or folder (with everything in it) to Drive's trash.
    func trash(_ id: String) async throws {
        _ = try await send("PATCH", "drive/v3/files/\(id)", query: fieldsQuery, json: ["trashed": true])
    }

    /// The name of the Google account, to show which one is linked.
    func accountName() async throws -> String? {
        struct About: Decodable {
            struct User: Decodable {
                var displayName: String?
                var emailAddress: String?
            }
            var user: User
        }
        let about: About = try decode(try await send("GET", "drive/v3/about",
                                                      query: [URLQueryItem(name: "fields", value: "user(displayName,emailAddress)")]))
        return about.user.emailAddress ?? about.user.displayName
    }

    // MARK: Requests

    private var fieldsQuery: [URLQueryItem] { [URLQueryItem(name: "fields", value: Self.fileFields)] }

    /// Starts an upload session, then sends the whole file in one go.
    private func resumableUpload(_ data: Data, method: String, path: String,
                                 metadata: [String: Any]) async throws -> DriveFile {
        let (_, response) = try await perform(method, path,
                                              query: [URLQueryItem(name: "uploadType", value: "resumable")] + fieldsQuery,
                                              json: metadata,
                                              headers: ["X-Upload-Content-Type": "application/octet-stream",
                                                        "X-Upload-Content-Length": String(data.count)])
        guard let location = response.value(forHTTPHeaderField: "Location"), let sessionURL = URL(string: location) else {
            throw DriveError(message: "Google Drive didn't start the upload.")
        }
        let (body, _) = try await perform("PUT", url: sessionURL, body: data,
                                          headers: ["Content-Type": "application/octet-stream"])
        return try decode(body)
    }

    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [],
                      json: [String: Any]? = nil) async throws -> Data {
        try await perform(method, path, query: query, json: json).0
    }

    private func perform(_ method: String, _ path: String, query: [URLQueryItem], json: [String: Any]?,
                         headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var allHeaders = headers
        var body: Data?
        if let json {
            body = try JSONSerialization.data(withJSONObject: json)
            allHeaders["Content-Type"] = "application/json; charset=UTF-8"
        }
        return try await perform(method, url: components.url!, body: body, headers: allHeaders)
    }

    /// Sends a request with a valid token, trying again once with a fresh
    /// token when Google says the old one ran out, and a few times when
    /// Google is busy.
    private func perform(_ method: String, url: URL, body: Data?, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        var refreshToken = false
        var attempt = 0
        while true {
            attempt += 1
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            request.timeoutInterval = 120
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            request.setValue("Bearer \(try await token(refreshToken))", forHTTPHeaderField: "Authorization")
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as URLError where error.code != .cancelled && attempt < 3 {
                try await Task.sleep(for: .seconds(attempt * 2))
                continue
            }
            guard let http = response as? HTTPURLResponse else { throw DriveError(message: "Google Drive didn't answer.") }
            switch http.statusCode {
            case 200..<300:
                return (data, http)
            case 401 where !refreshToken:
                refreshToken = true
            case 403 where attempt < 4 && Self.isRateLimit(data), 429 where attempt < 4, 500..<600 where attempt < 4:
                try await Task.sleep(for: .seconds(attempt * 2))
            default:
                throw DriveError(status: http.statusCode, body: data)
            }
        }
    }

    private static func isRateLimit(_ body: Data) -> Bool {
        let text = String(decoding: body, as: UTF8.self)
        return text.contains("rateLimitExceeded") || text.contains("userRateLimitExceeded")
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw DriveError(message: "Google Drive sent back something unexpected.")
        }
    }
}

struct DriveError: LocalizedError {
    var message: String
    var status: Int?

    init(message: String, status: Int? = nil) {
        self.message = message
        self.status = status
    }

    init(status: Int, body: Data) {
        struct Envelope: Decodable {
            struct Inner: Decodable { var message: String? }
            var error: Inner?
        }
        let detail = (try? JSONDecoder().decode(Envelope.self, from: body))?.error?.message
        switch status {
        case 401: message = "Google Drive signed Pearl Forge out. Link Google Drive again in Settings."
        case 403 where detail?.localizedCaseInsensitiveContains("storage") == true,
             403 where detail?.localizedCaseInsensitiveContains("quota") == true:
            message = "Your Google Drive is full."
        case 404: message = "Something Pearl Forge saved in Google Drive is gone."
        default: message = "Google Drive said: \(detail ?? "error \(status)")"
        }
        self.status = status
    }

    var errorDescription: String? { message }
}
