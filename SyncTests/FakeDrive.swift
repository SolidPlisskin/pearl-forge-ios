import Foundation

/// A pretend Google Drive in memory, answering the same requests the real
/// one does, for testing the sync on the Mac.
final class FakeDrive: URLProtocol, @unchecked Sendable {
    struct Item {
        var id: String
        var name: String
        var mimeType: String
        var parents: [String]
        var data = Data()
        var trashed = false
        var created: String
        var modified: String
        var appProperties: [String: String]?
    }

    nonisolated(unsafe) static var items: [String: Item] = [:]
    nonisolated(unsafe) static var sessions: [String: (fileID: String?, metadata: [String: Any])] = [:]
    nonisolated(unsafe) static var clock = 0
    nonisolated(unsafe) static var requests = 0
    static let lock = NSLock()

    static func reset() {
        lock.withLock { items = [:]; sessions = [:]; requests = 0 }
    }

    static func tick() -> String {
        clock += 1
        return String(format: "2026-11-12T10:%02d:%02d.000Z", (clock / 60) % 60, clock % 60) + "#\(clock)"
    }

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeDrive.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "drive.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let (status, body, headers) = Self.lock.withLock { Self.handle(request, body: bodyData()) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: headers.merging(["Content-Type": "application/json"]) { a, _ in a })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func bodyData() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static func json(_ item: Item) -> [String: Any] {
        var json: [String: Any] = ["id": item.id, "name": item.name, "mimeType": item.mimeType,
                                   "parents": item.parents, "createdTime": item.created, "modifiedTime": item.modified]
        if item.mimeType != "application/vnd.google-apps.folder" { json["md5Checksum"] = md5(item.data) }
        if let properties = item.appProperties { json["appProperties"] = properties }
        return json
    }

    private static func md5(_ data: Data) -> String { LibrarySync.md5(data) }

    private static func encode(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private static func handle(_ request: URLRequest, body: Data) -> (Int, Data, [String: String]) {
        requests += 1
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer good-token" else {
            return (401, encode(["error": ["message": "Invalid Credentials"]]), [:])
        }
        let url = request.url!
        let path = url.path
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
        let method = request.httpMethod ?? "GET"
        let parts = path.split(separator: "/").map(String.init)

        let route = method + " " + parts.prefix(4).joined(separator: "/")
        let lastID = parts.count >= 4 ? parts[parts.count - 1] : ""
        if route == "GET drive/v3/files" {
            let visible = items.values.filter { !isTrashed($0) }.sorted { $0.id < $1.id }
            return (200, encode(["files": visible.map(json)]), [:])
        }
        if route == "POST drive/v3/files" {
            let metadata = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let item = make(metadata)
            items[item.id] = item
            return (200, encode(json(item)), [:])
        }
        if route == "POST upload/drive/v3/files" || (method == "PATCH" && parts.count == 5 && parts[0] == "upload") {
            guard query["uploadType"] == "resumable" else { return (400, Data(), [:]) }
            let session = UUID().uuidString
            let metadata = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            sessions[session] = (parts.count == 5 ? parts[4] : nil, metadata)
            return (200, Data(), ["Location": "https://drive.test/upload/session/\(session)"])
        }
        if method == "PUT" && parts.count == 3 && parts[0] == "upload" {
            guard let pending = sessions.removeValue(forKey: parts[2]) else { return (404, Data(), [:]) }
            if let fileID = pending.fileID {
                guard var item = items[fileID], !isTrashed(item) else { return (404, encode(["error": ["message": "File not found"]]), [:]) }
                item.data = body
                item.modified = tick()
                items[fileID] = item
                return (200, encode(json(item)), [:])
            }
            var item = make(pending.metadata)
            item.data = body
            items[item.id] = item
            return (200, encode(json(item)), [:])
        }
        if method == "GET" && parts.count == 4 && parts[2] == "files" && query["alt"] == "media" {
            guard let item = items[lastID], !isTrashed(item) else { return (404, encode(["error": ["message": "File not found"]]), [:]) }
            return (200, item.data, [:])
        }
        if method == "PATCH" && parts.count == 4 && parts[2] == "files" {
            guard var item = items[lastID] else { return (404, Data(), [:]) }
            let metadata = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            if metadata["trashed"] as? Bool == true { item.trashed = true }
            items[lastID] = item
            return (200, encode(json(item)), [:])
        }
        if route == "GET drive/v3/about" {
            return (200, encode(["user": ["displayName": "Test", "emailAddress": "test@example.com"]]), [:])
        }
        return (404, encode(["error": ["message": "No route \(method) \(path)"]]), [:])
    }

    private static func make(_ metadata: [String: Any]) -> Item {
        let now = tick()
        return Item(id: "f\(clock)-\(UUID().uuidString.prefix(4))", name: metadata["name"] as? String ?? "Untitled",
                    mimeType: metadata["mimeType"] as? String ?? "application/octet-stream",
                    parents: metadata["parents"] as? [String] ?? ["root"], created: now, modified: now,
                    appProperties: metadata["appProperties"] as? [String: String])
    }

    /// Trashing a folder trashes everything in it, as in Drive.
    static func isTrashed(_ item: Item) -> Bool {
        if item.trashed { return true }
        return item.parents.contains { parent in items[parent].map(isTrashed) ?? false }
    }

    static func trashFolder(named name: String) {
        lock.withLock {
            for (id, item) in items where item.name == name && !isTrashed(item) { items[id]?.trashed = true }
        }
    }

    /// "recording/file" → contents, for everything visible in Pearl Forge's folder.
    static func snapshot() -> [String: Data] {
        lock.withLock {
            guard let library = items.values.first(where: { $0.appProperties?["pearlforge"] == "library" && !isTrashed($0) })
            else { return [:] }
            var files: [String: Data] = [:]
            for folder in items.values where folder.parents == [library.id] && !isTrashed(folder) {
                for file in items.values where file.parents == [folder.id] && !isTrashed(file) {
                    files[folder.name + "/" + file.name] = file.data
                }
            }
            return files
        }
    }
}
