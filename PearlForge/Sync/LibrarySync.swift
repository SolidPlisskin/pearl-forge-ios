import CryptoKit
import Foundation

/// What one sync did.
struct SyncReport: Equatable {
    var uploaded = 0
    var downloaded = 0
    /// Recordings deleted here because they were deleted on the other device.
    var removedHere = 0
    /// Recordings moved to Drive's trash because they were deleted here.
    var removedThere = 0
    /// Recordings whose files on this device changed.
    var changedHere: Set<String> = []
    /// Recordings that couldn't sync this time, with the first reason.
    var failed: [String: String] = [:]
}

/// Keeps this device's recordings folder and a "Pearl Forge" folder in your
/// Google Drive the same, so the iPhone and the tablet share one library.
///
/// Each device keeps its own copy and remembers what both sides had when
/// they last agreed (`SyncState.synced`). Comparing each file with that tells
/// which side changed it: a change on one side is copied to the other, a
/// deletion on one side is repeated on the other, and a recording changed
/// on both sides gets its meta.json combined by `MetaMerge`. Files are
/// compared by their MD5, which Drive reports for every file.
///
/// Safety rules: a side with no recordings at all never empties the other,
/// a deletion never removes a file the recording still uses, and anything
/// removed from Drive goes to Drive's trash (kept 30 days).
actor LibrarySync {
    static let folderName = "Pearl Forge"
    static let folderTag = ["pearlforge": "library"]

    let root: URL
    let stateFolder: URL
    let drive: DriveClient
    /// Called when a recording's files here changed, so the app re-reads it.
    let onChange: @Sendable (String) async -> Void
    /// "Syncing 3 of 40 recordings…"
    let progress: @Sendable (String) async -> Void

    private var state: SyncState
    private var report = SyncReport()

    init(root: URL, stateFolder: URL, drive: DriveClient,
         onChange: @escaping @Sendable (String) async -> Void = { _ in },
         progress: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.root = root
        self.stateFolder = stateFolder
        self.drive = drive
        self.onChange = onChange
        self.progress = progress
        state = Self.loadState(from: stateFolder)
    }

    // MARK: Running

    func run() async throws -> SyncReport {
        report = SyncReport()
        if state.rootPath != root.path {
            // A different recordings folder: start over without deleting anything.
            resetState()
        }
        await progress("Checking Google Drive…")
        let everything = try await drive.listAll()
        let folderID = try await libraryFolder(in: everything)
        if state.folderID != folderID {
            // The Drive folder is new (or was deleted in Drive): fill it again
            // from here rather than treating everything as deleted.
            resetState()
            state.folderID = folderID
        }
        let remote = Self.remoteRecordings(everything, in: folderID)
        let local = Set(localRecordings())
        if !state.synced.isEmpty && (local.isEmpty || remote.isEmpty) {
            // One side has nothing at all: far more likely an accident than
            // a wish to delete everything, so copy everything back instead.
            resetState()
            state.folderID = folderID
        }

        let syncedRecordings = Set(state.synced.keys.compactMap(Self.recording))
        let names = local.union(remote.keys).union(syncedRecordings).sorted()
        for (index, name) in names.enumerated() {
            try Task.checkCancellation()
            await progress("Syncing \(index + 1) of \(names.count) recordings…")
            do {
                try await sync(name, remote: remote[name], existsHere: local.contains(name), libraryFolder: folderID)
            } catch let error as DriveError where error.status == 401 {
                throw error
            } catch let error as URLError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                report.failed[name] = error.localizedDescription
            }
            saveState()
        }
        state.hashes = state.hashes.filter { key, _ in Self.recording(key).map(local.union(remote.keys).contains) ?? false }
        saveState()
        return report
    }

    /// Pearl Forge's folder in Drive, made the first time. If two devices
    /// ever made one at once, both use the older one.
    private func libraryFolder(in everything: [DriveFile]) async throws -> String {
        let tagged = everything.filter { $0.isFolder && $0.appProperties?["pearlforge"] == "library" }
            .sorted { ($0.createdTime ?? "", $0.id) < ($1.createdTime ?? "", $1.id) }
        if let folder = tagged.first { return folder.id }
        return try await drive.createFolder(Self.folderName, in: nil, appProperties: Self.folderTag).id
    }

    // MARK: One recording

    private func sync(_ name: String, remote: RemoteRecording?, existsHere: Bool, libraryFolder: String) async throws {
        var synced = syncedFiles(of: name)
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        if !existsHere && remote == nil {
            // Gone from both sides.
            forget(name)
            return
        }

        if !synced.isEmpty {
            if !existsHere, let remote {
                // Deleted here. Delete it there too, unless it changed there since.
                if Self.unchanged(remote.files.mapValues { $0.md5Checksum }, since: synced) {
                    try await drive.trash(remote.folderID)
                    forget(name)
                    report.removedThere += 1
                    return
                }
                forget(name)
                synced = [:]
            } else if existsHere && remote == nil {
                // Deleted on the other device. Delete it here too, unless it changed here since.
                if Self.unchanged(try scan(name).mapValues { Optional($0) }, since: synced) {
                    try CoordinatedFiles.removeItem(at: folder)
                    forget(name)
                    report.removedHere += 1
                    report.changedHere.insert(name)
                    await onChange(name)
                    return
                }
                forget(name)
                synced = [:]
            }
        }

        let remoteFolder: String
        if let remote {
            remoteFolder = remote.folderID
        } else {
            remoteFolder = try await drive.createFolder(name, in: libraryFolder).id
        }
        if !existsHere { try CoordinatedFiles.createDirectory(at: folder) }
        let remoteFiles = remote?.files ?? [:]
        var changedHere = false

        // meta.json first: combining two versions can renumber a pearl,
        // which renames its files before they're compared.
        let metaName = RecordingFiles.metaName
        var local = try scan(name)
        let localMeta = local[metaName], remoteMeta = remoteFiles[metaName], syncedMeta = synced[metaName]
        enum MetaStep { case none, upload, download(DriveFile, Data), uploadMerged(Data) }
        var metaStep = MetaStep.none
        if localMeta == remoteMeta?.md5Checksum {
            if let localMeta { record(metaName, in: name, md5: localMeta) }
        } else if let remoteMeta, localMeta == nil || localMeta == syncedMeta {
            metaStep = .download(remoteMeta, try await drive.download(remoteMeta.id))
        } else if remoteMeta == nil || remoteMeta?.md5Checksum == syncedMeta {
            metaStep = .upload
        } else if let remoteMeta, let localMeta {
            // Changed on both devices: combine them.
            let remoteData = try await drive.download(remoteMeta.id)
            let localData = try CoordinatedFiles.read(folder.appending(path: metaName))
            let base = syncedMeta.flatMap { loadBaseMeta(name, md5: $0) }
            let merged = try MetaMerge.merge(base: base, local: localData, remote: remoteData)
            guard Self.md5(localData) == localMeta else {
                throw DriveError(message: "It changed while syncing; it'll sync next time.")
            }
            for rename in merged.renames where CoordinatedFiles.exists(folder.appending(path: rename.from)) {
                try CoordinatedFiles.moveItem(at: folder.appending(path: rename.from), to: folder.appending(path: rename.to))
            }
            let mergedMD5 = Self.md5(merged.data)
            if mergedMD5 != localMeta {
                guard try writeIfUnchanged(merged.data, file: metaName, in: name, expected: localMeta) else {
                    throw DriveError(message: "It changed while syncing; it'll sync next time.")
                }
                changedHere = true
                // Re-read it in the app now, not after the files have moved
                // (which can take minutes for a video), so nothing saves the
                // old version over the combined one meanwhile.
                await onChange(name)
            }
            if mergedMD5 == remoteMeta.md5Checksum {
                record(metaName, in: name, md5: mergedMD5, base: merged.data)
            } else {
                metaStep = .uploadMerged(merged.data)
            }
            local = try scan(name)
        }

        // Everything else in the recording. Files the recording still uses
        // are never deleted.
        let stillUsed: Set<String>
        if case .download(_, let data) = metaStep {
            stillUsed = Self.filesUsed(by: data)
        } else {
            stillUsed = (try? CoordinatedFiles.read(folder.appending(path: metaName))).map(Self.filesUsed) ?? []
        }
        let files = Set(local.keys).union(remoteFiles.keys).union(synced.keys).subtracting([metaName]).sorted()
        for file in files {
            try Task.checkCancellation()
            let here = local[file], there = remoteFiles[file], before = synced[file]
            if here == there?.md5Checksum {
                if let here { record(file, in: name, md5: here) } else { forgetFile(file, in: name) }
            } else if there?.md5Checksum == before {
                // Changed (or deleted) only here.
                if let here {
                    try await upload(file, in: name, md5: here, replacing: there, folderID: remoteFolder)
                } else if let there {
                    if stillUsed.contains(file) {
                        try await download(there, as: file, in: name, expected: nil)
                        changedHere = true
                    } else {
                        try await drive.trash(there.id)
                        forgetFile(file, in: name)
                    }
                }
            } else if here == before {
                // Changed (or deleted) only on the other device.
                if let there {
                    try await download(there, as: file, in: name, expected: here)
                    changedHere = true
                } else if let here {
                    if stillUsed.contains(file) {
                        try await upload(file, in: name, md5: here, replacing: nil, folderID: remoteFolder)
                    } else {
                        try CoordinatedFiles.removeItem(at: folder.appending(path: file))
                        forgetFile(file, in: name)
                        changedHere = true
                    }
                }
            } else if let there, here == nil {
                // Deleted here, changed there: keep the change.
                try await download(there, as: file, in: name, expected: nil)
                changedHere = true
            } else if let here {
                // Changed on both, or new on both: this device's version wins.
                try await upload(file, in: name, md5: here, replacing: there, folderID: remoteFolder)
            }
        }

        // meta.json last, so the other device never sees a recording whose
        // files haven't arrived yet.
        switch metaStep {
        case .none:
            break
        case .upload:
            if let md5 = local[metaName] {
                try await upload(metaName, in: name, md5: md5, replacing: remoteMeta, folderID: remoteFolder)
            }
        case .uploadMerged(let data):
            let file: DriveFile
            if let remoteMeta {
                file = try await drive.update(remoteMeta.id, with: data)
            } else {
                file = try await drive.upload(data, named: metaName, in: remoteFolder)
            }
            record(metaName, in: name, md5: file.md5Checksum ?? Self.md5(data), base: data)
            report.uploaded += 1
        case .download(let file, let data):
            if try writeDownloaded(data, from: file, as: metaName, in: name, expected: localMeta) {
                changedHere = true
            }
        }
        // Keep the meta.json both sides now agree on, for combining later changes.
        if let md5 = state.synced[Self.key(name, metaName)], loadBaseMeta(name, md5: md5) == nil,
           let data = try? CoordinatedFiles.read(folder.appending(path: metaName)), Self.md5(data) == md5 {
            saveBaseMeta(name, data: data)
        }
        if changedHere {
            report.changedHere.insert(name)
            await onChange(name)
        }
    }

    // MARK: Moving files

    private func upload(_ file: String, in name: String, md5: String, replacing existing: DriveFile?,
                        folderID: String) async throws {
        let data = try CoordinatedFiles.read(root.appending(path: name).appending(path: file))
        let uploaded: DriveFile
        if let existing {
            uploaded = try await drive.update(existing.id, with: data)
        } else {
            uploaded = try await drive.upload(data, named: file, in: folderID)
        }
        let sent = Self.md5(data)
        record(file, in: name, md5: uploaded.md5Checksum ?? sent, base: file == RecordingFiles.metaName ? data : nil)
        report.uploaded += 1
    }

    /// Downloads a file, unless the copy here changed after this sync
    /// looked at it (then the next sync sorts it out).
    private func download(_ remote: DriveFile, as file: String, in name: String, expected: String?) async throws {
        try writeDownloaded(try await drive.download(remote.id), from: remote, as: file, in: name, expected: expected)
    }

    @discardableResult
    private func writeDownloaded(_ data: Data, from remote: DriveFile, as file: String, in name: String,
                                 expected: String?) throws -> Bool {
        let md5 = Self.md5(data)
        if let reported = remote.md5Checksum, reported != md5 {
            throw DriveError(message: "\(file) didn't download completely.")
        }
        guard try writeIfUnchanged(data, file: file, in: name, expected: expected) else { return false }
        record(file, in: name, md5: md5, base: file == RecordingFiles.metaName ? data : nil)
        report.downloaded += 1
        return true
    }

    @discardableResult
    private func writeIfUnchanged(_ data: Data, file: String, in name: String, expected: String?) throws -> Bool {
        let url = root.appending(path: name).appending(path: file)
        let current = CoordinatedFiles.exists(url) ? hash(url, key: Self.key(name, file)) : nil
        guard current == expected else { return false }
        try CoordinatedFiles.write(data, to: url)
        _ = hash(url, key: Self.key(name, file))
        return true
    }

    // MARK: This device's files

    private func localRecordings() -> [String] {
        CoordinatedFiles.contents(of: root).filter(CoordinatedFiles.isDirectory).map(\.lastPathComponent)
            .filter(Self.isSafeName)
    }

    /// The files in a recording's folder, with their MD5s. A file that
    /// can't be read stops the recording's sync, so it never looks deleted.
    private func scan(_ name: String) throws -> [String: String] {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        var files: [String: String] = [:]
        for url in CoordinatedFiles.contents(of: folder) where !CoordinatedFiles.isDirectory(url) {
            let file = url.lastPathComponent
            guard Self.isSafeName(file) else { continue }
            guard let md5 = hash(url, key: Self.key(name, file)) else {
                throw DriveError(message: "Couldn't read \(file) on this device.")
            }
            files[file] = md5
        }
        return files
    }

    /// A file's MD5, reusing the last one while its size and date are unchanged.
    private func hash(_ url: URL, key: String) -> String? {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? -1
        let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        if let cached = state.hashes[key], cached.size == size, cached.modified == modified, size >= 0 {
            return cached.md5
        }
        guard let data = try? CoordinatedFiles.read(url) else { return nil }
        let md5 = Self.md5(data)
        let after = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        state.hashes[key] = LocalHash(size: after?.fileSize ?? data.count,
                                      modified: after?.contentModificationDate?.timeIntervalSince1970 ?? modified,
                                      md5: md5)
        return md5
    }

    // MARK: Drive's side

    struct RemoteRecording {
        var folderID: String
        var files: [String: DriveFile]
    }

    /// The recordings in Pearl Forge's Drive folder: one folder each, holding
    /// its files. Anything else in there is left alone.
    static func remoteRecordings(_ everything: [DriveFile], in libraryFolder: String) -> [String: RemoteRecording] {
        var recordings: [String: RemoteRecording] = [:]
        var folderNames: [String: String] = [:]
        let folders = everything.filter { $0.isFolder && $0.parents?.contains(libraryFolder) == true && isSafeName($0.name) }
            .sorted { ($0.createdTime ?? "", $0.id) < ($1.createdTime ?? "", $1.id) }
        for folder in folders where recordings[folder.name] == nil {
            recordings[folder.name] = RemoteRecording(folderID: folder.id, files: [:])
            folderNames[folder.id] = folder.name
        }
        let files = everything.filter { !$0.isFolder && $0.md5Checksum != nil && isSafeName($0.name) }
            .sorted { ($0.modifiedTime ?? "", $0.id) < ($1.modifiedTime ?? "", $1.id) }
        for file in files {
            guard let parent = file.parents?.first(where: { folderNames[$0] != nil }),
                  let name = folderNames[parent] else { continue }
            recordings[name]?.files[file.name] = file // the newest of any same-named files
        }
        return recordings
    }

    // MARK: Remembering what both sides had

    private func syncedFiles(of name: String) -> [String: String] {
        var files: [String: String] = [:]
        for (key, md5) in state.synced where Self.recording(key) == name {
            files[String(key.dropFirst(name.count + 1))] = md5
        }
        return files
    }

    private func record(_ file: String, in name: String, md5: String, base: Data? = nil) {
        state.synced[Self.key(name, file)] = md5
        if let base { saveBaseMeta(name, data: base) }
    }

    private func forgetFile(_ file: String, in name: String) {
        state.synced[Self.key(name, file)] = nil
    }

    private func forget(_ name: String) {
        state.synced = state.synced.filter { Self.recording($0.key) != name }
        try? FileManager.default.removeItem(at: baseMetaURL(name))
    }

    private func resetState() {
        state = SyncState(rootPath: root.path)
        try? FileManager.default.removeItem(at: stateFolder.appending(path: "base"))
    }

    /// The last meta.json both sides agreed on, for combining later changes.
    private func baseMetaURL(_ name: String) -> URL {
        stateFolder.appending(path: "base").appending(path: name + ".json")
    }

    private func loadBaseMeta(_ name: String, md5: String) -> Data? {
        guard let data = try? Data(contentsOf: baseMetaURL(name)), Self.md5(data) == md5 else { return nil }
        return data
    }

    private func saveBaseMeta(_ name: String, data: Data) {
        let url = baseMetaURL(name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func saveState() {
        try? FileManager.default.createDirectory(at: stateFolder, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateFolder.appending(path: "state.json"), options: .atomic)
    }

    private static func loadState(from folder: URL) -> SyncState {
        guard let data = try? Data(contentsOf: folder.appending(path: "state.json")),
              let state = try? JSONDecoder().decode(SyncState.self, from: data)
        else { return SyncState(rootPath: "") }
        return state
    }

    // MARK: Helpers

    static func md5(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func key(_ name: String, _ file: String) -> String { name + "/" + file }

    private static func recording(_ key: String) -> String? {
        key.split(separator: "/", maxSplits: 1).first.map(String.init)
    }

    /// True when a side has exactly the files, unchanged, that both had last time.
    private static func unchanged(_ files: [String: String?], since synced: [String: String]) -> Bool {
        files.count == synced.count && synced.allSatisfy { file, md5 in files[file] == md5 }
    }

    /// Names that are safe to use as a file or folder name here.
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\") && name.count <= 255
    }

    /// The files a recording's meta.json refers to, which a deletion must never remove.
    static func filesUsed(by meta: Data) -> Set<String> {
        guard let json = try? MetaMerge.object(meta) else { return [] }
        var files: Set<String> = [RecordingFiles.originalTranscriptName]
        if let original = json["original_file"] as? String { files.insert(original) }
        for pearl in json["pearls"] as? [[String: Any]] ?? [] {
            for field in ["text_file", "audio_file", "video_file"] {
                if let file = pearl[field] as? String { files.insert(file) }
            }
        }
        return files
    }
}

struct SyncState: Codable {
    /// The recordings folder this belongs to.
    var rootPath: String
    /// Pearl Forge's folder in Drive.
    var folderID: String?
    /// "recording/file" → the MD5 both sides had when they last agreed.
    var synced: [String: String] = [:]
    /// "recording/file" → the size, date and MD5 of the file here, so
    /// unchanged files aren't read again.
    var hashes: [String: LocalHash] = [:]
}

struct LocalHash: Codable, Equatable {
    var size: Int
    var modified: Double
    var md5: String
}
