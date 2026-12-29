import AVFoundation
import Foundation
import Observation
import UIKit

/// Every saved recording, wherever it lives: on this iPhone, or in a folder
/// you picked in iCloud Drive. A copy of each recording's details and texts is
/// kept on the phone so History opens instantly and works offline; audio is
/// read (and downloaded from iCloud if needed) only when you play it.
@MainActor
@Observable
final class RecordingLibrary {
    /// Newest first.
    private(set) var entries: [RecordingEntry] = []
    private(set) var isRefreshing = false
    private(set) var isMoving = false
    /// Set when the chosen folder can't be reached.
    private(set) var storageProblem: String?
    /// The step of a pearl being forged (or re-spoken) right now, per recording.
    private(set) var forging: [String: ForgeStep] = [:]
    private(set) var forgeErrors: [String: String] = [:]
    /// What's happening with a pearl's video being made right now, per pearl.
    private(set) var videoWork: [UUID: String] = [:]
    private(set) var videoErrors: [UUID: String] = [:]
    /// Goes up each time a pearl's video changes, so its still is redrawn.
    private(set) var videoRevisions: [UUID: Int] = [:]
    /// Pearls whose English version is being written right now.
    private(set) var translating: Set<UUID> = []
    private(set) var translationErrors: [UUID: String] = [:]
    /// Pearls whose video is getting English subtitles right now.
    private(set) var subtitling: Set<UUID> = []
    private(set) var subtitleErrors: [UUID: String] = [:]
    /// Recordings being sorted into topics right now.
    private(set) var sorting: Set<String> = []
    private(set) var sortErrors: [String: String] = [:]
    /// Recordings whose references are being searched for right now.
    private(set) var findingReferences: Set<String> = []
    private(set) var referenceErrors: [String: String] = [:]
    /// What the last reference search for a recording found.
    private(set) var referenceNotices: [String: String] = [:]
    /// The "Pearl Forge" folder recordings are saved in, when you chose one.
    private(set) var folderRoot: URL?

    /// The folder you picked, kept open for the life of the app.
    @ObservationIgnored private var pickedFolder: URL?
    /// Told about every change made here, so Google Drive sync can follow.
    @ObservationIgnored var onLocalChange: (() -> Void)?
    /// Syncs with Google Drive, when it's linked.
    @ObservationIgnored var syncNow: (() async -> Void)?

    private static let bookmarkKey = "recordingsFolderBookmark"
    private static let subfolderKey = "recordingsFolderUsesSubfolder"
    private static let folderName = "Pearl Forge"

    static var deviceRoot: URL {
        URL.documentsDirectory.appending(path: "Recordings", directoryHint: .isDirectory)
    }

    private static var indexURL: URL {
        URL.applicationSupportDirectory.appending(path: "RecordingIndex.json")
    }

    nonisolated private static var thumbnailFolder: URL {
        URL.cachesDirectory.appending(path: "VideoStills", directoryHint: .isDirectory)
    }

    init() {
        entries = Self.loadIndex()
        restoreFolder()
        Task { await refresh() }
    }

    var root: URL { folderRoot ?? Self.deviceRoot }
    var isUsingFolder: Bool { folderRoot != nil }
    var isInICloudDrive: Bool { folderRoot?.path.contains("com~apple~CloudDocs") ?? false }

    /// Where recordings are saved: "On this iPhone" or, for example,
    /// "iCloud Drive › Pearl Forge".
    var locationName: String {
        folderRoot.map(Self.displayName) ?? "On this iPhone"
    }

    func entry(_ id: String) -> RecordingEntry? {
        entries.first { $0.id == id }
    }

    // MARK: Reading

    /// Re-reads the recordings folder, picking up anything added or changed
    /// elsewhere (for example in the Files app).
    func refresh() async {
        guard !isRefreshing, !isMoving, storageProblem == nil else { return }
        let root = self.root
        if isUsingFolder && !CoordinatedFiles.exists(root) {
            storageProblem = "Pearl Forge can't find your recordings folder (\(locationName)). Choose it again in Settings."
            return
        }
        isRefreshing = true
        let cached = Dictionary(entries.map { ($0.folderName, $0) }, uniquingKeysWith: { first, _ in first })
        let scanned = await Task.detached { Self.scan(root, cached: cached) }.value
        entries = scanned.sorted { $0.meta.created > $1.meta.created }
        saveIndex()
        isRefreshing = false
    }

    /// Pulling down in History: syncs with Google Drive (if linked), then
    /// re-reads the folder.
    func syncAndRefresh() async {
        await syncNow?()
        await refresh()
    }

    /// Re-reads one recording after Google Drive sync changed its files (or
    /// deleted it), redrawing its video stills.
    func reload(_ entryID: String) async {
        let folder = root.appending(path: entryID, directoryHint: .isDirectory)
        let previous = entry(entryID)
        let fresh = await Task.detached { Self.scan(folder.deletingLastPathComponent(), cached: [:], only: entryID) }.value
        for pearl in previous?.meta.pearls ?? [] where pearl.videoFile != nil { forgetStill(of: pearl.id) }
        if let fresh {
            if let index = entries.firstIndex(where: { $0.id == entryID }) {
                entries[index] = fresh
            } else {
                entries.append(fresh)
            }
            entries.sort { $0.meta.created > $1.meta.created }
        } else {
            entries.removeAll { $0.id == entryID }
        }
        saveIndex()
    }

    /// A recording's audio file, downloading it from iCloud first if needed.
    func audioData(_ file: String, in entryID: String) async throws -> Data {
        let url = root.appending(path: entryID).appending(path: file)
        return try await offMain { try CoordinatedFiles.read(url) }
    }

    // MARK: Saving

    /// Saves a new recording: the original audio (none for typed text), what
    /// you said or wrote, and its first pearl's text. The pearl's audio is
    /// added with setAudio. `refinement` is nil when typed text is spoken as
    /// written, with no AI involved.
    func createRecording(sourceAudio: URL?, transcript: String, refinement: Refinement?,
                         mode: RefinementMode, notes: String?, voiceID: String) async throws -> (RecordingEntry, Pearl) {
        let created = Date()
        let text = refinement?.text ?? transcript
        let pearl = Pearl(id: UUID(), number: 1, created: created, mode: mode, notes: notes,
                          refinedBy: refinement?.model, polisher: refinement?.provider.rawValue, voiceID: voiceID,
                          textFile: Pearl.baseName(number: 1, mode: mode) + ".txt", audioFile: nil)
        let meta = RecordingMeta(title: RecordingFiles.title(for: text), created: created,
                                 originalFile: sourceAudio.map(Self.originalName), favorite: false, pearls: [pearl],
                                 typed: sourceAudio == nil ? true : nil)
        return try await saveNew(meta, pearl: pearl, text: text, transcript: transcript, sourceAudio: sourceAudio)
    }

    /// Saves a new lecture: what you asked for (and the recording of you
    /// asking, if you said it), the lecture itself as pearl 1, and the
    /// sources it draws on, which also appear in the Reading tab.
    func createLecture(sourceAudio: URL?, request: String, lecture: WrittenLecture, info: LectureInfo,
                       voiceID: String) async throws -> (RecordingEntry, Pearl) {
        let created = Date()
        var pearl = Pearl(id: UUID(), number: 1, created: created, mode: .lecture, notes: nil,
                          refinedBy: lecture.model, polisher: PolisherProvider.anthropic.rawValue, voiceID: voiceID,
                          textFile: Pearl.baseName(number: 1, mode: .lecture) + ".txt", audioFile: nil)
        pearl.tone = info.tone
        let meta = RecordingMeta(title: lecture.title, created: created,
                                 originalFile: sourceAudio.map(Self.originalName), favorite: false, pearls: [pearl],
                                 gist: lecture.summary.isEmpty ? nil : lecture.summary,
                                 references: lecture.references, typed: sourceAudio == nil ? true : nil,
                                 lecture: info)
        return try await saveNew(meta, pearl: pearl, text: lecture.script, transcript: request, sourceAudio: sourceAudio)
    }

    /// "original.m4a", keeping the recording's own file type.
    private static func originalName(_ sourceAudio: URL) -> String {
        "original.\(sourceAudio.pathExtension.isEmpty ? "m4a" : sourceAudio.pathExtension)"
    }

    /// Writes a new recording's folder: its original audio (if any), what you
    /// said or wrote, its first pearl's text, and meta.json.
    private func saveNew(_ meta: RecordingMeta, pearl: Pearl, text: String, transcript: String,
                         sourceAudio: URL?) async throws -> (RecordingEntry, Pearl) {
        let folderName = RecordingFiles.folderName(created: meta.created, refined: meta.lecture == nil ? text : meta.title)
        let folder = root.appending(path: folderName, directoryHint: .isDirectory)
        let metaData = try RecordingFiles.encodeMeta(meta)
        try await offMain {
            try CoordinatedFiles.createDirectory(at: folder)
            if let sourceAudio, let originalName = meta.originalFile {
                try CoordinatedFiles.copyItem(at: sourceAudio, to: folder.appending(path: originalName))
            }
            try CoordinatedFiles.write(Data(transcript.utf8),
                                       to: folder.appending(path: RecordingFiles.originalTranscriptName))
            try CoordinatedFiles.write(Data(text.utf8), to: folder.appending(path: pearl.textFile))
            try CoordinatedFiles.write(metaData, to: folder.appending(path: RecordingFiles.metaName))
        }
        let entry = RecordingEntry(folderName: folderName, meta: meta, transcript: transcript,
                                   pearlTexts: [pearl.id: text])
        replace(entry)
        return (entry, pearl)
    }

    /// How far off past lecture estimates ran for a model (what Claude
    /// actually charged over the unadjusted estimate), newest first.
    func lectureEstimateRatios(model: String) -> [Double] {
        entries.compactMap { entry in
            guard let info = entry.meta.lecture, info.model == model, let actual = info.claudeCost,
                  let estimated = info.estimatedClaudeCost, estimated > 0 else { return nil }
            return actual / estimated
        }
    }

    /// Adds another pearl's text to a recording.
    func addPearl(to entryID: String, refinement: Refinement, mode: RefinementMode,
                  notes: String?, voiceID: String) async throws -> Pearl {
        guard var entry = entry(entryID) else { throw Self.missingRecording }
        let number = (entry.meta.pearls.map(\.number).max() ?? 0) + 1
        let pearl = Pearl(id: UUID(), number: number, created: Date(), mode: mode, notes: notes,
                          refinedBy: refinement.model, polisher: refinement.provider.rawValue, voiceID: voiceID,
                          textFile: Pearl.baseName(number: number, mode: mode) + ".txt", audioFile: nil)
        try await writeText(refinement.text, file: pearl.textFile, in: entryID)
        entry.meta.pearls.append(pearl)
        entry.pearlTexts[pearl.id] = refinement.text
        try await save(entry)
        return pearl
    }

    /// Saves your edits to a pearl's text.
    func updateText(_ text: String, of pearlID: UUID, in entryID: String) async throws {
        guard var entry = entry(entryID), let pearl = entry.pearl(pearlID) else { throw Self.missingRecording }
        try await writeText(text, file: pearl.textFile, in: entryID)
        entry.pearlTexts[pearlID] = text
        if let index = entry.meta.pearls.firstIndex(where: { $0.id == pearlID }) {
            entry.meta.pearls[index].english = nil
        }
        if pearl.number == entry.meta.pearls.map(\.number).min() {
            entry.meta.title = RecordingFiles.title(for: text)
        }
        try await save(entry)
    }

    /// Saves (or replaces) a pearl's audio.
    func setAudio(_ audio: Data, of pearlID: UUID, in entryID: String, voiceID: String) async throws {
        guard var entry = entry(entryID),
              let index = entry.meta.pearls.firstIndex(where: { $0.id == pearlID })
        else { throw Self.missingRecording }
        let pearl = entry.meta.pearls[index]
        let file = pearl.audioFile ?? Pearl.baseName(number: pearl.number, mode: pearl.mode) + ".mp3"
        let url = root.appending(path: entryID).appending(path: file)
        try await offMain { try CoordinatedFiles.write(audio, to: url) }
        entry.meta.pearls[index].audioFile = file
        entry.meta.pearls[index].voiceID = voiceID
        try await save(entry)
    }

    func setFavorite(_ favorite: Bool, for entryID: String) async {
        guard var entry = entry(entryID) else { return }
        entry.meta.favorite = favorite
        try? await save(entry)
    }

    func deletePearl(_ pearlID: UUID, from entryID: String) async throws {
        guard var entry = entry(entryID), let pearl = entry.pearl(pearlID) else { return }
        let folder = root.appending(path: entryID)
        let files = [pearl.textFile, pearl.audioFile, pearl.videoFile].compactMap { $0 }
        try await offMain {
            for file in files {
                try? CoordinatedFiles.removeItem(at: folder.appending(path: file))
            }
        }
        entry.meta.pearls.removeAll { $0.id == pearlID }
        entry.pearlTexts[pearlID] = nil
        try await save(entry)
    }

    /// Deletes a recording's whole folder: the original and every pearl.
    func deleteRecording(_ entryID: String) async throws {
        let folder = root.appending(path: entryID, directoryHint: .isDirectory)
        try await offMain { try CoordinatedFiles.removeItem(at: folder) }
        entries.removeAll { $0.id == entryID }
        saveIndex()
        onLocalChange?()
    }

    // MARK: Forging more pearls

    /// Runs the recording's original transcript through the forge again with
    /// the given mode and request, saves the result as a new pearl, and
    /// returns it with its audio. Progress and errors are in `forging` and
    /// `forgeErrors`.
    func forgeNewPearl(for entryID: String, mode: RefinementMode, notes: String?,
                       polisher: PolisherChoice, voiceID: String) async -> (Pearl, Data)? {
        guard forging[entryID] == nil, let entry = entry(entryID) else { return nil }
        forgeErrors[entryID] = nil
        let backgroundTask = BackgroundTime("Forge a pearl")
        defer {
            forging[entryID] = nil
            backgroundTask.end()
        }
        do {
            forging[entryID] = .refining
            let refinement = try await Forge.refine(entry.transcript, mode: mode, notes: notes, with: polisher)
            let pearl = try await addPearl(to: entryID, refinement: refinement, mode: mode,
                                           notes: notes, voiceID: voiceID)
            forging[entryID] = .speaking
            let audio = try await Forge.speak(refinement.text, voiceID: voiceID)
            try await setAudio(audio, of: pearl.id, in: entryID, voiceID: voiceID)
            // A pearl in another language gets its English version in the
            // background; it doesn't hold up playing it.
            Task { await addEnglishIfMissing(to: pearl.id, in: entryID, with: polisher) }
            return (self.entry(entryID)?.pearl(pearl.id) ?? pearl, audio)
        } catch {
            forgeErrors[entryID] = error.localizedDescription
            return nil
        }
    }

    /// Saves edited text for a pearl and speaks it again, replacing its audio:
    /// in `tone` when given (and kept for next time), else in its own tone.
    func respeak(_ pearlID: UUID, in entryID: String, text: String, voiceID: String,
                 tone: SpeakingTone? = nil) async -> Data? {
        guard forging[entryID] == nil else { return nil }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            forgeErrors[entryID] = "There's no text to turn into speech."
            return nil
        }
        forgeErrors[entryID] = nil
        let backgroundTask = BackgroundTime("Speak a pearl")
        defer {
            forging[entryID] = nil
            backgroundTask.end()
        }
        do {
            forging[entryID] = .speaking
            if entry(entryID)?.pearlTexts[pearlID] != text {
                try await updateText(text, of: pearlID, in: entryID)
            }
            let spokenTone = tone ?? SpeakingTone(saved: entry(entryID)?.pearl(pearlID)?.tone)
            let audio = try await Forge.speak(text, voiceID: voiceID, tone: spokenTone)
            try await setAudio(audio, of: pearlID, in: entryID, voiceID: voiceID)
            if let tone {
                try await updatePearl(pearlID, in: entryID) { $0.tone = tone == .natural ? nil : tone.rawValue }
            }
            return audio
        } catch {
            forgeErrors[entryID] = error.localizedDescription
            return nil
        }
    }

    // MARK: Videos

    /// Copies a video you picked (from Photos or Files) into the recording's
    /// folder as the pearl's video, replacing any it had.
    func addVideo(from source: URL, to pearlID: UUID, in entryID: String) async throws {
        guard let pearl = entry(entryID)?.pearl(pearlID) else { throw Self.missingRecording }
        let fileExtension = source.pathExtension.isEmpty ? "mp4" : source.pathExtension.lowercased()
        let file = Pearl.baseName(number: pearl.number, mode: pearl.mode) + "." + fileExtension
        let folder = root.appending(path: entryID)
        let oldFile = pearl.videoFile
        try await offMain {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            try CoordinatedFiles.copyItem(at: source, to: folder.appending(path: file))
            if let oldFile, oldFile != file {
                try? CoordinatedFiles.removeItem(at: folder.appending(path: oldFile))
            }
        }
        try await updatePearl(pearlID, in: entryID) {
            $0.videoFile = file
            $0.videoGenerationID = nil
            $0.videoModel = nil
            $0.videoAvatarID = nil
            $0.videoAvatar = nil
            $0.videoCredits = nil
            $0.videoCost = nil
            $0.videoSeconds = nil
            $0.subtitles = nil
        }
        forgetStill(of: pearlID)
    }

    func removeVideo(of pearlID: UUID, in entryID: String) async throws {
        guard let file = entry(entryID)?.pearl(pearlID)?.videoFile else { return }
        let url = root.appending(path: entryID).appending(path: file)
        try await offMain { try? CoordinatedFiles.removeItem(at: url) }
        try await updatePearl(pearlID, in: entryID) {
            $0.videoFile = nil
            $0.videoModel = nil
            $0.videoAvatarID = nil
            $0.videoAvatar = nil
            $0.videoCredits = nil
            $0.videoCost = nil
            $0.videoSeconds = nil
            $0.subtitles = nil
        }
        forgetStill(of: pearlID)
    }

    /// A temporary copy of a pearl's video named after the recording, for
    /// playing and sharing. Downloads it from iCloud first if needed.
    func videoCopy(of pearlID: UUID, in entryID: String) async throws -> URL {
        guard let entry = entry(entryID), let pearl = entry.pearl(pearlID), let file = pearl.videoFile else {
            throw Self.missingRecording
        }
        let source = root.appending(path: entryID).appending(path: file)
        let copy = RecordingFiles.shareURL(title: entry.meta.title, pearlNumber: pearl.number,
                                           fileExtension: (file as NSString).pathExtension)
        try await offMain { try CoordinatedFiles.copyOut(source, to: copy) }
        return copy
    }

    /// Has ElevenLabs or a fal.ai model make a video of your avatar speaking
    /// the pearl's audio, and saves it with the pearl. Progress and errors are
    /// in `videoWork` and `videoErrors`.
    func makeVideo(of pearlID: UUID, in entryID: String, avatar: Avatar, picture: Data,
                   with model: VideoModel) async {
        guard videoWork[pearlID] == nil, let audioFile = entry(entryID)?.pearl(pearlID)?.audioFile else { return }
        await runVideoWork(pearlID, in: entryID) {
            let maker = model.isFal ? "fal.ai" : "ElevenLabs"
            self.videoWork[pearlID] = "Sending your pearl to \(maker)…"
            var audio = try await self.audioData(audioFile, in: entryID)
            // Older long pearls are several MP3s run together; send one clean
            // file so the model hears (and charges for) the right length.
            if MP3Frames.isStitched(audio) { audio = MP3Frames.clean(audio) }
            let seconds = AvatarVideo.seconds(of: audio)
            if let endpoint = model.falEndpoint {
                let client = try Forge.fal()
                let id = try await client.startVideo(model, picture: picture, audio: audio,
                                                     audioExtension: (audioFile as NSString).pathExtension)
                try await self.updatePearl(pearlID, in: entryID) {
                    $0.videoGenerationID = id
                    $0.videoModel = endpoint
                    $0.videoAvatarID = avatar.id
                    $0.videoAvatar = avatar.name
                    $0.videoSeconds = seconds
                    $0.videoCost = seconds.flatMap { model.cost(seconds: $0) }
                    $0.videoCredits = nil
                    $0.videoStarted = .now
                }
                try await self.saveFinishedVideo(of: pearlID, in: entryID, maker: maker) { progress in
                    try await client.waitForVideo(id, endpoint: endpoint, progress: progress)
                }
            } else {
                let client = try Forge.elevenLabs()
                let before = try? await client.credits()
                let id = try await client.startLipSyncVideo(picture: picture, audio: audio)
                try await self.updatePearl(pearlID, in: entryID) {
                    $0.videoGenerationID = id
                    $0.videoModel = nil
                    $0.videoAvatarID = avatar.id
                    $0.videoAvatar = avatar.name
                    $0.videoSeconds = seconds
                    $0.videoCost = nil
                    $0.videoCredits = nil
                    $0.videoStarted = .now
                }
                try await self.saveFinishedVideo(of: pearlID, in: entryID, maker: maker) { progress in
                    try await client.waitForVideo(id, progress: progress)
                }
                // What it cost: the change in credits used, when nothing else
                // (such as a monthly reset) got in the way of measuring it.
                if let before, let after = try? await client.credits(), after.used > before.used {
                    try await self.updatePearl(pearlID, in: entryID) { $0.videoCredits = after.used - before.used }
                }
            }
        }
    }

    /// Picks up a video ElevenLabs or fal.ai was still making when Pearl
    /// Forge was last closed or lost its connection.
    func collectVideo(of pearlID: UUID, in entryID: String) async {
        guard videoWork[pearlID] == nil, let pearl = entry(entryID)?.pearl(pearlID),
              let id = pearl.videoGenerationID
        else { return }
        await runVideoWork(pearlID, in: entryID) {
            // This checks on the video already started; it doesn't start or
            // pay for another.
            if let endpoint = pearl.videoModel {
                let client = try Forge.fal()
                self.videoWork[pearlID] = "Checking on your video at fal.ai…"
                try await self.saveFinishedVideo(of: pearlID, in: entryID, maker: "fal.ai") { progress in
                    try await client.waitForVideo(id, endpoint: endpoint, progress: progress)
                }
            } else {
                let client = try Forge.elevenLabs()
                self.videoWork[pearlID] = "Checking on your video at ElevenLabs…"
                try await self.saveFinishedVideo(of: pearlID, in: entryID, maker: "ElevenLabs") { progress in
                    try await client.waitForVideo(id, progress: progress)
                }
            }
        }
    }

    /// Goes back to waiting for every video still being made, when Pearl Forge
    /// opens or comes back: long ones take an hour or more. Skips any too old
    /// for fal.ai to still have; Collect on the pearl still tries those.
    func collectWaitingVideos() {
        guard storageProblem == nil else { return }
        let oldest = Date.now.addingTimeInterval(-Double(FalClient.videoLifetime))
        for entry in entries {
            for pearl in entry.meta.pearls where pearl.videoGenerationID != nil {
                guard let started = pearl.videoStarted, started > oldest else { continue }
                Task { await collectVideo(of: pearl.id, in: entry.id) }
            }
        }
    }

    /// Lets go of a video that was started but can't be collected, so Make
    /// video comes back. Whatever the service made (or didn't) stays there.
    func forgetPendingVideo(of pearlID: UUID, in entryID: String) async {
        guard videoWork[pearlID] == nil else { return }
        videoErrors[pearlID] = nil
        try? await updatePearl(pearlID, in: entryID) {
            $0.videoGenerationID = nil
            $0.videoCost = nil
        }
    }

    private func runVideoWork(_ pearlID: UUID, in entryID: String, _ work: () async throws -> Void) async {
        videoErrors[pearlID] = nil
        let backgroundTask = BackgroundTime("Make a video")
        defer {
            videoWork[pearlID] = nil
            backgroundTask.end()
        }
        do {
            try await work()
        } catch let failure as VideoFailed {
            videoErrors[pearlID] = failure.localizedDescription
            try? await updatePearl(pearlID, in: entryID) {
                $0.videoGenerationID = nil
                $0.videoCost = nil
            }
        } catch {
            // Anything else leaves a started video on record, for Collect
            // video to pick up once it's finished.
            videoErrors[pearlID] = error.localizedDescription
        }
    }

    /// Waits for the video being made, then saves it as the pearl's video.
    /// `download` waits and fetches it, reporting where it has got to.
    private func saveFinishedVideo(of pearlID: UUID, in entryID: String, maker: String,
                                   download: (@escaping @MainActor (VideoGeneration) -> Void) async throws -> Data)
        async throws {
        let started = entry(entryID)?.pearl(pearlID)?.videoStarted
        let video = try await download { [weak self] state in
            self?.videoWork[pearlID] = Self.waitingMessage(state, maker: maker, started: started)
        }
        videoWork[pearlID] = "Saving the video…"
        guard let pearl = entry(entryID)?.pearl(pearlID) else { throw Self.missingRecording }
        let file = Pearl.baseName(number: pearl.number, mode: pearl.mode) + ".mp4"
        let folder = root.appending(path: entryID)
        let oldFile = pearl.videoFile
        try await offMain {
            try CoordinatedFiles.write(video, to: folder.appending(path: file))
            if let oldFile, oldFile != file {
                try? CoordinatedFiles.removeItem(at: folder.appending(path: oldFile))
            }
        }
        // The video's own length: pearls measured before December 2026 could
        // be far off (see MP3Frames), and fal.ai charges by the video's length.
        let actual = try? await AVURLAsset(url: folder.appending(path: file)).load(.duration).seconds
        try await updatePearl(pearlID, in: entryID) {
            $0.videoFile = file
            $0.videoGenerationID = nil
            $0.subtitles = nil
            if let actual, actual.isFinite, actual > 0 {
                if let cost = $0.videoCost, let seconds = $0.videoSeconds, seconds > 0 {
                    $0.videoCost = cost / seconds * actual
                }
                $0.videoSeconds = actual
            }
        }
        forgetStill(of: pearlID)
    }

    /// What to show while a video is being made.
    private static func waitingMessage(_ state: VideoGeneration, maker: String, started: Date?) -> String {
        var since = ""
        if let started {
            let minutes = Int(Date.now.timeIntervalSince(started) / 60)
            since = minutes < 1 ? " Started just now." : " Started \(minutes) min ago."
        }
        switch state {
        case .queued(let position?) where position > 0:
            return "Waiting in line at \(maker), \(position) ahead of yours.\(since)"
        case .queued:
            return "Waiting in line at \(maker).\(since)"
        case .working, .finished:
            return "\(maker) is making your video.\(since) Longer pearls take longer. You can leave and collect it later; that won't pay for another."
        }
    }

    /// A still from a pearl's video for the library, made once and kept in
    /// the app's caches. Nil while the video is only in iCloud, so browsing
    /// doesn't download every video.
    func videoStill(of pearlID: UUID, in entryID: String) async -> UIImage? {
        guard let file = entry(entryID)?.pearl(pearlID)?.videoFile else { return nil }
        let video = root.appending(path: entryID).appending(path: file)
        let still = Self.thumbnailFolder.appending(path: pearlID.uuidString + ".jpg")
        return await Task.detached {
            if let saved = UIImage(contentsOfFile: still.path) { return saved }
            guard CoordinatedFiles.isDownloaded(video) else { return nil }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 300, height: 300)
            // A moment in, past any fade from black.
            guard let frame = try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
            else { return nil }
            let image = UIImage(cgImage: frame)
            try? FileManager.default.createDirectory(at: Self.thumbnailFolder, withIntermediateDirectories: true)
            try? image.jpegData(compressionQuality: 0.8)?.write(to: still, options: .atomic)
            return image
        }.value
    }

    private func forgetStill(of pearlID: UUID) {
        try? FileManager.default.removeItem(at: Self.thumbnailFolder.appending(path: pearlID.uuidString + ".jpg"))
        videoRevisions[pearlID, default: 0] += 1
    }

    // MARK: English versions

    /// Every pearl in another language that has no English version yet.
    var pearlsMissingEnglish: [(entryID: String, pearlID: UUID)] {
        entries.flatMap { entry in entry.pearlsMissingEnglish.map { (entryID: entry.id, pearlID: $0.id) } }
    }

    /// Has the AI write a pearl's English version and saves it with the
    /// pearl. Failures are kept in `translationErrors`.
    func addEnglish(to pearlID: UUID, in entryID: String, with choice: PolisherChoice) async {
        guard !translating.contains(pearlID), let text = entry(entryID)?.pearlTexts[pearlID], !text.isEmpty
        else { return }
        translating.insert(pearlID)
        translationErrors[pearlID] = nil
        defer { translating.remove(pearlID) }
        do {
            let english = try await Forge.english(of: text, with: choice)
            // Only if the text wasn't edited in the meantime.
            guard entry(entryID)?.pearlTexts[pearlID] == text else { return }
            try await updatePearl(pearlID, in: entryID) { $0.english = english }
        } catch {
            translationErrors[pearlID] = error.localizedDescription
        }
    }

    /// Adds an English version to a new pearl when it's in another language.
    func addEnglishIfMissing(to pearlID: UUID, in entryID: String, with choice: PolisherChoice) async {
        guard let entry = entry(entryID), entry.pearlsMissingEnglish.contains(where: { $0.id == pearlID })
        else { return }
        await addEnglish(to: pearlID, in: entryID, with: choice)
    }

    /// Adds English versions to every pearl missing one, one at a time.
    func addEnglishToAll(with choice: PolisherChoice) async {
        for item in pearlsMissingEnglish {
            await addEnglish(to: item.pearlID, in: item.entryID, with: choice)
        }
    }

    // MARK: Subtitles

    /// Listens to a pearl's video, times what's said, and has the AI write
    /// each line in English, saved with the pearl as subtitles. Failures are
    /// kept in `subtitleErrors`.
    func addSubtitles(to pearlID: UUID, in entryID: String, with choice: PolisherChoice) async {
        guard !subtitling.contains(pearlID), entry(entryID)?.pearl(pearlID)?.videoFile != nil else { return }
        subtitling.insert(pearlID)
        subtitleErrors[pearlID] = nil
        let revision = videoRevisions[pearlID]
        let backgroundTask = BackgroundTime("Write subtitles")
        defer {
            subtitling.remove(pearlID)
            backgroundTask.end()
        }
        do {
            let video = try await videoCopy(of: pearlID, in: entryID)
            let subtitles = try await Subtitles.english(forVideoAt: video, with: choice)
            // Only if the video wasn't replaced in the meantime.
            guard videoRevisions[pearlID] == revision else { return }
            try await updatePearl(pearlID, in: entryID) { $0.subtitles = subtitles }
        } catch {
            subtitleErrors[pearlID] = error.localizedDescription
        }
    }

    /// A copy of a pearl's video with its English subtitles drawn on, for
    /// sharing.
    func subtitledVideoCopy(of pearlID: UUID, in entryID: String) async throws -> URL {
        guard let subtitles = entry(entryID)?.pearl(pearlID)?.subtitles else { throw Self.missingRecording }
        let video = try await videoCopy(of: pearlID, in: entryID)
        let output = video.deletingLastPathComponent()
            .appending(path: video.deletingPathExtension().lastPathComponent + " (English subtitles).mp4")
        try await Subtitles.burn(subtitles, into: video, to: output)
        return output
    }

    private func updatePearl(_ pearlID: UUID, in entryID: String, _ change: (inout Pearl) -> Void) async throws {
        guard var entry = entry(entryID),
              let index = entry.meta.pearls.firstIndex(where: { $0.id == pearlID })
        else { throw Self.missingRecording }
        change(&entry.meta.pearls[index])
        try await save(entry)
    }

    // MARK: Topics

    /// Every topic with how many recordings are in it, biggest first.
    var topics: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for entry in entries {
            for name in entry.meta.categories ?? [] { counts[name, default: 0] += 1 }
        }
        return counts.map { (name: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    var topicNames: [String] { topics.map(\.name) }

    /// Recordings in a topic, oldest first, so they read as a thread.
    func entries(inTopic topic: String) -> [RecordingEntry] {
        entries.filter { $0.meta.categories?.contains(topic) == true }
            .sorted { $0.meta.created < $1.meta.created }
    }

    /// Recordings that haven't been sorted into topics yet. Typed text, which
    /// is usually a phrase to say rather than a thought, isn't sorted, but a
    /// lecture you typed the request for is.
    var unsorted: [RecordingEntry] {
        entries.filter { $0.meta.categories == nil && (!$0.meta.isTyped || $0.meta.lecture != nil) }
    }

    /// Asks the AI which topics a recording belongs to. Failures are kept in
    /// `sortErrors`; the recording simply stays unsorted.
    func sortIntoTopics(_ entryID: String, with choice: PolisherChoice) async {
        guard !sorting.contains(entryID), let entry = entry(entryID) else { return }
        sorting.insert(entryID)
        sortErrors[entryID] = nil
        defer { sorting.remove(entryID) }
        // A lecture is sorted by what it covers, not by the request for it,
        // and keeps its own summary as its gist.
        let text = entry.meta.lecture.map { "A lecture titled “\(entry.meta.title)”. \($0.summary ?? $0.topic)" }
            ?? entry.transcript
        do {
            let insights = try await Forge.sortIntoTopics(text, existing: topicNames, with: choice)
            guard var current = self.entry(entryID) else { return }
            current.meta.categories = insights.categories
            if !insights.gist.isEmpty && current.meta.lecture == nil { current.meta.gist = insights.gist }
            try await save(current)
        } catch {
            sortErrors[entryID] = error.localizedDescription
        }
    }

    /// Sorts every unsorted recording, one at a time.
    func sortAllUnsorted(with choice: PolisherChoice) async {
        for entry in unsorted {
            await sortIntoTopics(entry.id, with: choice)
        }
    }

    /// Sets a recording's topics by hand.
    func setCategories(_ categories: [String], for entryID: String) async throws {
        guard var entry = entry(entryID) else { throw Self.missingRecording }
        entry.meta.categories = categories
        try await save(entry)
    }

    // MARK: References

    /// Every saved reference with the recording it was found for, newest first.
    var allReferences: [(reference: Reference, entry: RecordingEntry)] {
        entries.flatMap { entry in entry.meta.references.map { (reference: $0, entry: entry) } }
            .sorted { $0.reference.found > $1.reference.found }
    }

    /// Searches for reading related to a recording and adds what's found to
    /// its references (skipping ones it already has).
    func findReferences(for entryID: String, claudeModel: String) async {
        guard !findingReferences.contains(entryID), let entry = entry(entryID) else { return }
        findingReferences.insert(entryID)
        referenceErrors[entryID] = nil
        referenceNotices[entryID] = nil
        let backgroundTask = BackgroundTime("Find references")
        defer {
            findingReferences.remove(entryID)
            backgroundTask.end()
        }
        do {
            let result = try await Forge.findReferences(for: entry, claudeModel: claudeModel)
            guard var current = self.entry(entryID) else { return }
            let known = Set(current.meta.references.compactMap { ReferenceFinder.normalize($0.url) })
            let new = result.references.filter { reference in
                ReferenceFinder.normalize(reference.url).map { !known.contains($0) } ?? false
            }
            current.meta.references.append(contentsOf: new)
            try await save(current)
            referenceNotices[entryID] = switch (new.count, result.references.count) {
            case (0, 0) where result.unverified > 0:
                "Some possible sources came up, but their links couldn't be confirmed, so nothing was saved. Try again."
            case (0, 0): "No good matches came up this time."
            case (0, _): "Nothing new: everything found was already saved."
            case (1, _): "Found 1 new reference."
            default: "Found \(new.count) new references."
            }
        } catch {
            referenceErrors[entryID] = error.localizedDescription
        }
    }

    func deleteReference(_ referenceID: UUID, from entryID: String) async {
        guard var entry = entry(entryID) else { return }
        entry.meta.references.removeAll { $0.id == referenceID }
        try? await save(entry)
    }

    // MARK: Where recordings live

    /// Saves recordings in a "Pearl Forge" folder inside the folder you picked
    /// (or in the picked folder itself if it's already called Pearl Forge),
    /// moving the recordings you already have there. Returns the names of any
    /// recordings that couldn't be moved.
    func useFolder(_ picked: URL) async throws -> [String] {
        // The app's own folder (On My iPhone › Pearl Forge) is where
        // recordings already are when no folder is chosen.
        let ownContainer = URL.documentsDirectory.deletingLastPathComponent().standardizedFileURL.path
        if picked.standardizedFileURL.path.hasPrefix(ownContainer) {
            throw PipelineError(message: "That folder is Pearl Forge's own space on this iPhone. Choose a folder in iCloud Drive instead.")
        }
        guard picked.startAccessingSecurityScopedResource() else {
            throw PipelineError(message: "Pearl Forge wasn't given access to that folder. Try choosing it again.")
        }
        let usesSubfolder = picked.lastPathComponent != Self.folderName
        let newRoot = usesSubfolder ? picked.appending(path: Self.folderName, directoryHint: .isDirectory) : picked
        let bookmark: Data
        do {
            bookmark = try picked.bookmarkData(options: .minimalBookmark,
                                               includingResourceValuesForKeys: nil, relativeTo: nil)
            try await offMain { try CoordinatedFiles.createDirectory(at: newRoot) }
        } catch {
            picked.stopAccessingSecurityScopedResource()
            throw error
        }

        isMoving = true
        let oldRoot = root
        let names = storageProblem == nil ? entries.map(\.folderName) : []
        let unmoved: [String] = await Task.detached {
            names.filter { name in
                let from = oldRoot.appending(path: name)
                let to = newRoot.appending(path: name)
                guard from.standardizedFileURL != to.standardizedFileURL,
                      CoordinatedFiles.exists(from) else { return false }
                // Never overwrite a recording already in the new folder.
                guard !CoordinatedFiles.exists(to) else { return true }
                return (try? CoordinatedFiles.moveItem(at: from, to: to)) == nil
            }
        }.value

        UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        UserDefaults.standard.set(usesSubfolder, forKey: Self.subfolderKey)
        if pickedFolder != picked {
            pickedFolder?.stopAccessingSecurityScopedResource()
        }
        pickedFolder = picked
        folderRoot = newRoot
        storageProblem = nil
        isMoving = false
        await refresh()
        return unmoved
    }

    /// Re-opens the folder you picked last time.
    private func restoreFolder() {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var isStale = false
        guard let picked = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                                    bookmarkDataIsStale: &isStale),
              picked.startAccessingSecurityScopedResource()
        else {
            storageProblem = "Pearl Forge can't reach your recordings folder. Choose it again in Settings."
            return
        }
        if isStale, let fresh = try? picked.bookmarkData(options: .minimalBookmark,
                                                          includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
        }
        pickedFolder = picked
        folderRoot = UserDefaults.standard.bool(forKey: Self.subfolderKey)
            ? picked.appending(path: Self.folderName, directoryHint: .isDirectory)
            : picked
    }

    // MARK: Helpers

    private static let missingRecording = PipelineError(message: "That recording is no longer there.")

    private func writeText(_ text: String, file: String, in entryID: String) async throws {
        let url = root.appending(path: entryID).appending(path: file)
        try await offMain { try CoordinatedFiles.write(Data(text.utf8), to: url) }
    }

    /// Writes a recording's meta.json and updates the in-memory copy.
    private func save(_ entry: RecordingEntry) async throws {
        let url = root.appending(path: entry.folderName).appending(path: RecordingFiles.metaName)
        let data = try RecordingFiles.encodeMeta(entry.meta)
        try await offMain { try CoordinatedFiles.write(data, to: url) }
        replace(entry)
    }

    private func replace(_ entry: RecordingEntry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            entries.insert(entry, at: 0)
        }
        saveIndex()
        onLocalChange?()
    }

    /// File work blocks while iCloud syncs, so it runs off the main thread.
    private func offMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await Task.detached { try work() }.value
    }

    /// Reads every recording folder, reusing the cached copy when nothing
    /// changed or when iCloud hasn't downloaded a recording's details yet.
    nonisolated private static func scan(_ root: URL, cached: [String: RecordingEntry]) -> [RecordingEntry] {
        CoordinatedFiles.contents(of: root).filter(CoordinatedFiles.isDirectory).compactMap { folder in
            scan(root, cached: cached, only: folder.lastPathComponent)
        }
    }

    /// Reads one recording's folder; nil when it's gone or has no details yet.
    nonisolated private static func scan(_ root: URL, cached: [String: RecordingEntry], only name: String) -> RecordingEntry? {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        guard CoordinatedFiles.isDirectory(folder) else { return nil }
        let previous = cached[name]
        let metaURL = folder.appending(path: RecordingFiles.metaName)
        if let previous, !CoordinatedFiles.isDownloaded(metaURL) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: metaURL)
            return previous
        }
        guard let data = try? CoordinatedFiles.read(metaURL),
              let meta = try? RecordingFiles.decodeMeta(data)
        else { return previous }
        if let previous, previous.meta == meta { return previous }

        func text(_ file: String) -> String? {
            (try? CoordinatedFiles.read(folder.appending(path: file))).map { String(decoding: $0, as: UTF8.self) }
        }
        var texts: [UUID: String] = [:]
        for pearl in meta.pearls {
            texts[pearl.id] = text(pearl.textFile) ?? previous?.pearlTexts[pearl.id] ?? ""
        }
        return RecordingEntry(folderName: name, meta: meta,
                              transcript: text(RecordingFiles.originalTranscriptName) ?? previous?.transcript ?? "",
                              pearlTexts: texts)
    }

    /// "iCloud Drive › Pearl Forge" or "On My iPhone › Pearl Forge".
    private static func displayName(_ folder: URL) -> String {
        let parts = folder.standardizedFileURL.pathComponents
        if let index = parts.firstIndex(of: "com~apple~CloudDocs") {
            return (["iCloud Drive"] + parts[(index + 1)...]).joined(separator: " › ")
        }
        if let index = parts.firstIndex(of: "File Provider Storage") {
            return (["On My iPhone"] + parts[(index + 1)...]).joined(separator: " › ")
        }
        return parts.suffix(2).joined(separator: " › ")
    }

    private static func loadIndex() -> [RecordingEntry] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RecordingEntry].self, from: data)) ?? []
    }

    private func saveIndex() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        try? data.write(to: Self.indexURL, options: .atomic)
    }
}
