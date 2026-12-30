import PhotosUI
import SwiftUI
import UIKit

/// One pearl: listen to it, share it, turn it into a video of your avatar,
/// edit its text and regenerate the audio, or delete it.
struct PearlView: View {
    let entryID: String
    let pearlID: UUID
    let library: RecordingLibrary
    let settings: SettingsModel
    let polishers: PolishersModel
    let player: AudioPlayback

    @State private var text = ""
    @State private var didLoadText = false
    @State private var confirmingDelete = false
    @State private var actionError: String?
    /// A tone chosen for speaking the pearl again, until it has been spoken.
    @State private var pickedTone: SpeakingTone?
    @State private var videoQuote: String?
    /// The model and avatar the quote was worked out for.
    @State private var quotedModel: VideoModel?
    @State private var quotedAvatar: Avatar?
    /// The avatar picked for this pearl's next video, when it isn't the
    /// default (or the one its last video was made with).
    @State private var chosenAvatarID: UUID?
    @State private var pickedVideo: PhotosPickerItem?
    @State private var importingVideo = false
    @State private var playingVideo: PlayingVideo?
    @State private var videoActionError: String?
    @State private var confirmingStartOver = false
    @State private var choosingVideoShare = false
    @State private var preparingVideo: String?
    @FocusState private var editing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let entry = library.entry(entryID), let pearl = entry.pearl(pearlID) {
            content(entry, pearl, savedText: entry.pearlTexts[pearlID] ?? "")
        } else {
            ContentUnavailableView("This pearl was deleted", systemImage: "trash")
        }
    }

    private func content(_ entry: RecordingEntry, _ pearl: Pearl, savedText: String) -> some View {
        let isBusy = library.forging[entryID] != nil
        let isEdited = text.trimmingCharacters(in: .whitespacesAndNewlines)
            != savedText.trimmingCharacters(in: .whitespacesAndNewlines)

        return Form {
            Section {
                LabeledContent("Mode", value: pearl.mode.title)
                if let language = entry.otherLanguage(of: pearl) {
                    LabeledContent("Language", value: language)
                }
                if let notes = pearl.notes, !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Your request")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(notes)
                    }
                }
                LabeledContent("Forged", value: pearl.created.formatted(date: .abbreviated, time: .shortened))
                if let by = polishedBy(pearl, polishers: polishers) {
                    LabeledContent("Polished by", value: by)
                }
            }

            Section {
                if let step = library.forging[entryID] {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(step.progressLabel)
                    }
                } else if let audioFile = pearl.audioFile {
                    AudioItemRow(title: "Play pearl \(pearl.number)", key: pearl.id.uuidString,
                                 fileExtension: (audioFile as NSString).pathExtension, player: player) {
                        try await library.audioData(audioFile, in: entryID)
                    }
                    Button {
                        Task { await share(audioFile, entry: entry, pearl: pearl) }
                    } label: {
                        Label("Share audio", systemImage: "square.and.arrow.up")
                    }
                    Picker("Tone", selection: Binding(get: { pickedTone ?? SpeakingTone(saved: pearl.tone) },
                                                      set: { pickedTone = $0 })) {
                        ForEach(SpeakingTone.allCases) { tone in
                            Text(tone.name).tag(tone)
                        }
                    }
                    .disabled(isBusy)
                    if let pickedTone, pickedTone != SpeakingTone(saved: pearl.tone) {
                        Button("Speak it again, \(pickedTone.name.lowercased())") {
                            Task { await respeak(savedText, tone: pickedTone) }
                        }
                        .disabled(isBusy)
                    }
                } else {
                    Button("Speak it in your voice") {
                        Task { await respeak(savedText) }
                    }
                    if SpeakingTone(saved: pearl.tone) != .natural {
                        // A way on if the tone itself can't be used.
                        Button("Speak it in the Natural tone") {
                            Task { await respeak(savedText, tone: .natural) }
                        }
                    }
                }
            } header: {
                Text("In your voice")
            } footer: {
                if let error = library.forgeErrors[entryID] ?? actionError {
                    Text(error).foregroundStyle(.red)
                } else if pearl.audioFile != nil {
                    Text("Tone changes how your voice delivers the same words. Speaking it again uses ElevenLabs credits, about the same as the first time.")
                }
            }

            videoSection(entry, pearl, isBusy: isBusy)

            if let language = entry.otherLanguage(of: pearl) {
                englishSection(pearl, language: language, isEdited: isEdited)
            }

            Section {
                TextEditor(text: $text)
                    .frame(minHeight: 200)
                    .focused($editing)
                    .disabled(isBusy)
                if isEdited {
                    Button("Save edits & regenerate audio") {
                        editing = false
                        Task { await respeak(text) }
                    }
                    .disabled(isBusy)
                    Button("Undo edits") {
                        text = savedText
                    }
                } else {
                    ShareLink(item: savedText) {
                        Label("Share text", systemImage: "square.and.arrow.up")
                    }
                }
            } header: {
                Text(entry.otherLanguage(of: pearl).map { "Refined text · \($0)" } ?? "Refined text")
            } footer: {
                Text("If anything's off, fix it here, then regenerate the audio.")
            }

            Section {
                Button("Delete this pearl", role: .destructive) {
                    confirmingDelete = true
                }
                .disabled(isBusy)
            }
        }
        .navigationTitle("Pearl \(pearl.number)")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editing = false }
            }
        }
        .task {
            if settings.videoModel.isFal {
                if settings.falStatus == .saved { await settings.checkFalKey() }
            } else if settings.credits == nil {
                await settings.refreshCredits()
            }
        }
        .onChange(of: pickedVideo) { _, item in
            guard let item else { return }
            Task {
                do {
                    if let movie = try await item.loadTransferable(type: PickedMovie.self) {
                        try await library.addVideo(from: movie.url, to: pearlID, in: entryID)
                        try? FileManager.default.removeItem(at: movie.url)
                        videoActionError = nil
                    }
                } catch {
                    videoActionError = "Couldn't add that video: \(error.localizedDescription)"
                }
                pickedVideo = nil
            }
        }
        .fileImporter(isPresented: $importingVideo, allowedContentTypes: [.movie]) { result in
            guard case .success(let url) = result else { return }
            Task {
                do {
                    try await library.addVideo(from: url, to: pearlID, in: entryID)
                    videoActionError = nil
                } catch {
                    videoActionError = "Couldn't add that video: \(error.localizedDescription)"
                }
            }
        }
        .confirmationDialog("Make a video of pearl \(pearl.number)?",
                            isPresented: Binding(get: { videoQuote != nil }, set: { if !$0 { videoQuote = nil } }),
                            titleVisibility: .visible) {
            Button("Make video") {
                guard let avatar = quotedAvatar, let model = quotedModel else { return }
                guard let picture = settings.avatarPictures[avatar.id] else {
                    videoActionError = "The picture for your avatar \u{201C}\(avatar.name)\u{201D} couldn't be found. Choose it again in Settings › Video avatars."
                    return
                }
                Task { await library.makeVideo(of: pearlID, in: entryID, avatar: avatar, picture: picture, with: model) }
            }
        } message: {
            Text(videoQuote ?? "")
        }
        .confirmationDialog("Share pearl \(pearl.number)'s video", isPresented: $choosingVideoShare,
                            titleVisibility: .visible) {
            Button("With English subtitles") {
                Task { await shareVideo(withSubtitles: true) }
            }
            Button("Without subtitles") {
                Task { await shareVideo(withSubtitles: false) }
            }
        }
        .fullScreenCover(item: $playingVideo) { video in
            VideoPlayerScreen(video: video)
        }
        .onAppear {
            if !didLoadText {
                text = savedText
                didLoadText = true
            }
        }
        .confirmationDialog("Give up on this video?", isPresented: $confirmingStartOver,
                            titleVisibility: .visible) {
            Button("Give up on it", role: .destructive) {
                Task { await library.forgetPendingVideo(of: pearlID, in: entryID) }
            }
        } message: {
            Text("You may already have paid for it\(pearl.videoCost.map { " (\($0.dollars))" } ?? ""), and Pearl Forge won't be able to collect it after this. A new video is charged again.")
        }
        .confirmationDialog("Delete pearl \(pearl.number)?", isPresented: $confirmingDelete,
                            titleVisibility: .visible) {
            Button("Delete pearl", role: .destructive) {
                Task {
                    do {
                        if player.loadedKey == pearl.id.uuidString { player.unload() }
                        try await library.deletePearl(pearl.id, from: entryID)
                        dismiss()
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("Its text and audio will be deleted. Your original recording and other pearls stay.")
        }
    }

    // MARK: English

    /// What a pearl in another language says, in English.
    private func englishSection(_ pearl: Pearl, language: String, isEdited: Bool) -> some View {
        Section {
            if library.translating.contains(pearlID) {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Writing it in English…")
                }
            } else if let english = pearl.english {
                Text(english)
                    .textSelection(.enabled)
            } else if let choice = polishers.activeChoice {
                Button {
                    Task { await library.addEnglish(to: pearlID, in: entryID, with: choice) }
                } label: {
                    Label("Show it in English", systemImage: "character.bubble")
                }
                .disabled(isEdited)
            } else {
                Text("Choose an AI in the AI tab to see this pearl in English.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("In English")
        } footer: {
            if let error = library.translationErrors[pearlID] {
                Text(error).foregroundStyle(.red)
            } else if pearl.english != nil {
                Text("What this pearl says in \(language), translated back so you can follow it. Your pearl itself isn't changed.")
            } else if let choice = polishers.activeChoice {
                Text("\(polishers.label(for: choice)) translates this \(language) pearl back into English so you know what it says. It's saved with the pearl; a short pearl costs about a cent.")
            }
        }
    }

    // MARK: Video

    private func videoSection(_ entry: RecordingEntry, _ pearl: Pearl, isBusy: Bool) -> some View {
        let working = library.videoWork[pearlID]
        let model = settings.videoModel
        let planAllows = model.isFal ? settings.falStatus != .notSet
                                     : AvatarVideo.planAllowsApp(tier: settings.credits?.tier) != false
        return Section {
            if let working {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(working)
                }
            } else {
                if pearl.videoFile != nil {
                    Button {
                        Task { await playVideo() }
                    } label: {
                        HStack(spacing: 14) {
                            VideoStill(entryID: entryID, pearl: pearl, library: library, width: 72, height: 96)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Play video")
                                    .foregroundStyle(.primary)
                                if let seconds = pearl.videoSeconds {
                                    Text(Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if pearl.subtitles != nil {
                                    Text("With English subtitles")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else if entry.otherLanguage(of: pearl) != nil {
                                    Text(pearl.english == nil ? "Shows the \(entry.otherLanguage(of: pearl) ?? "") text as you watch"
                                                              : "Shows what you're saying in English as you watch")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let preparingVideo {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(preparingVideo)
                        }
                    } else {
                        Button {
                            if pearl.subtitles != nil {
                                choosingVideoShare = true
                            } else {
                                Task { await shareVideo(withSubtitles: false) }
                            }
                        } label: {
                            Label("Share video", systemImage: "square.and.arrow.up")
                        }
                    }
                    if entry.otherLanguage(of: pearl) != nil || pearl.subtitles != nil {
                        subtitlesButton(pearl)
                    }
                }
                if pearl.videoGenerationID != nil {
                    Button {
                        Task { await library.collectVideo(of: pearlID, in: entryID) }
                    } label: {
                        Label("Collect your video from \(pearl.videoModel == nil ? "ElevenLabs" : "fal.ai")",
                              systemImage: "arrow.down.circle")
                    }
                    if library.videoErrors[pearlID] != nil {
                        // A video that keeps failing to collect shouldn't
                        // keep the pearl from getting a new one.
                        Button("Start over and make a new video", systemImage: "arrow.counterclockwise") {
                            confirmingStartOver = true
                        }
                    }
                } else if pearl.audioFile != nil {
                    if settings.avatars.count > 1 {
                        avatarPicker(pearl)
                    }
                    Button {
                        Task { await quoteVideo(pearl) }
                    } label: {
                        Label(pearl.videoFile == nil ? "Make video" : "Make a new video",
                              systemImage: "person.crop.rectangle")
                    }
                    .disabled(isBusy || avatarForVideo(pearl) == nil || !planAllows)
                }
                PhotosPicker(selection: $pickedVideo, matching: .videos) {
                    Label(pearl.videoFile == nil ? "Add video from Photos" : "Replace with a video from Photos",
                          systemImage: "photo.on.rectangle")
                }
                Button {
                    importingVideo = true
                } label: {
                    Label(pearl.videoFile == nil ? "Add video from Files" : "Replace with a video from Files",
                          systemImage: "folder")
                }
                if pearl.videoFile != nil {
                    Button("Remove video", role: .destructive) {
                        Task {
                            do {
                                try await library.removeVideo(of: pearlID, in: entryID)
                            } catch {
                                videoActionError = error.localizedDescription
                            }
                        }
                    }
                }
            }
        } header: {
            Text("As a video")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let error = library.videoErrors[pearlID] ?? library.subtitleErrors[pearlID] ?? videoActionError {
                    Text(error).foregroundStyle(.red)
                }
                if working == nil && pearl.videoFile != nil {
                    if pearl.subtitles != nil {
                        Text("English subtitles show along the bottom as you watch. Share video can draw them onto the video, so they show wherever you send it.")
                    } else if entry.otherLanguage(of: pearl) != nil {
                        if let choice = polishers.activeChoice {
                            Text("Add English subtitles listens to the video and has \(polishers.label(for: choice)) write what you're saying in English, timed to your speech. A one-minute video costs a cent or two.")
                        } else {
                            Text("To add English subtitles, choose an AI in the AI tab.")
                        }
                    }
                }
                if working == nil && pearl.videoFile == nil {
                    if settings.avatars.isEmpty {
                        Text("To make videos here, choose a picture of your avatar in Settings › Video avatars. Or make the video in ElevenLabs Avatars (Share audio sends it this pearl's speech), save it, and add it here.")
                    } else if !planAllows && model.isFal {
                        Text("To make videos with \(model.name), add your fal.ai key in Settings › API keys.")
                    } else if !planAllows {
                        Text(AvatarVideo.needsProMessage + " Or choose a fal.ai model in Settings › Video avatars. Share audio sends ElevenLabs this pearl's speech.")
                    } else {
                        Text("Make video sends \(settings.avatars.count > 1 ? "the picture of the avatar you pick" : "your avatar picture") and this pearl's audio to \(model.isFal ? "fal.ai (\(model.name))" : "ElevenLabs"), which makes a video of your avatar speaking it. You'll see what it should cost first. To add avatars or use a different model, go to Settings › Video avatars.")
                    }
                }
                if let avatar = pearl.videoAvatar, pearl.videoFile != nil || pearl.videoGenerationID != nil {
                    Text("Made with your avatar \u{201C}\(avatar)\u{201D}.")
                }
                if pearl.videoGenerationID == nil {
                    if let credits = pearl.videoCredits {
                        Text("Making this video used \(credits.formatted()) ElevenLabs credits.")
                    } else if let endpoint = pearl.videoModel, let cost = pearl.videoCost {
                        Text("Made by \(VideoModel.name(ofEndpoint: endpoint)) on fal.ai for about \(cost.dollars).")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func subtitlesButton(_ pearl: Pearl) -> some View {
        if library.subtitling.contains(pearlID) {
            HStack(spacing: 12) {
                ProgressView()
                Text("Writing English subtitles…")
            }
        } else {
            Button {
                guard let choice = polishers.activeChoice else { return }
                Task { await library.addSubtitles(to: pearlID, in: entryID, with: choice) }
            } label: {
                Label(pearl.subtitles == nil ? "Add English subtitles" : "Redo the English subtitles",
                      systemImage: pearl.subtitles == nil ? "captions.bubble" : "arrow.clockwise")
            }
            .disabled(polishers.activeChoice == nil)
        }
    }

    /// The avatar the next video of this pearl is made with: the one picked
    /// here, else the one its last video used, else the default.
    private func avatarForVideo(_ pearl: Pearl) -> Avatar? {
        settings.avatar(chosenAvatarID) ?? settings.avatar(pearl.videoAvatarID) ?? settings.defaultAvatar
    }

    private func avatarPicker(_ pearl: Pearl) -> some View {
        Picker("Avatar", selection: Binding(get: { avatarForVideo(pearl)?.id }, set: { chosenAvatarID = $0 })) {
            ForEach(settings.avatars) { avatar in
                Label {
                    Text(avatar.name)
                } icon: {
                    AvatarThumbnail(picture: settings.avatarPictures[avatar.id], size: 28)
                }
                .tag(Optional(avatar.id))
            }
        }
        .pickerStyle(.navigationLink)
    }

    /// Works out what a video of this pearl should cost, then asks.
    private func quoteVideo(_ pearl: Pearl) async {
        videoActionError = nil
        guard let avatar = avatarForVideo(pearl) else {
            videoActionError = "Choose a picture of your avatar in Settings › Video avatars first."
            return
        }
        quotedAvatar = avatar
        guard let audioFile = pearl.audioFile,
              let audio = try? await library.audioData(audioFile, in: entryID),
              let seconds = AvatarVideo.seconds(of: audio)
        else {
            videoActionError = "This pearl's audio couldn't be loaded."
            return
        }
        let length = Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))
        let model = settings.videoModel
        if model.isFal {
            await settings.refreshFalBalance()
            quoteFalVideo(model, seconds: seconds, length: length)
            return
        }
        var lines: [String] = []
        if let rate = AvatarVideo.creditsPerSecond(from: library.entries.flatMap(\.meta.pearls)) {
            let credits = Int((rate * seconds).rounded())
            var line = "This pearl runs \(length). Judging by your last videos, it should use about \(credits.formatted()) credits"
            if let dollars = settings.credits?.dollarsPerThousand {
                line += " (about \((Double(credits) / 1000 * dollars).dollars) of your plan)"
            }
            lines.append(line + ".")
        } else {
            lines.append("This pearl runs \(length). ElevenLabs doesn't publish what these videos cost, so Pearl Forge will measure this one and estimate the next ones from it. A short pearl is a good first try.")
        }
        if let credits = settings.credits {
            lines.append("You have \(credits.remaining.formatted()) credits left this month.")
        }
        if settings.avatars.count > 1, let avatar = quotedAvatar {
            lines.insert("Your avatar \u{201C}\(avatar.name)\u{201D} will speak it.", at: 0)
        }
        lines.append("A short pearl takes a few minutes; a long one can take much longer. If you leave, come back to this pearl and tap Collect. That checks on this same video and doesn't pay for another.")
        quotedModel = model
        videoQuote = lines.joined(separator: "\n\n")
    }

    private func quoteFalVideo(_ chosen: VideoModel, seconds: Double, length: String) {
        var model = chosen
        var lines: [String] = []
        // fal.ai wants the audio under the limit, so a pearl right at it is
        // too long too. This one pearl goes to a model without a limit; the
        // choice in Settings stays as it is.
        if let longest = chosen.maxSeconds, seconds >= longest - 1 {
            let limit = Duration.seconds(longest).formatted(.time(pattern: .minuteSecond))
            guard let instead = VideoModel.fal.first(where: { $0.maxSeconds == nil }) else {
                videoActionError = "\(chosen.name) takes pearls up to \(limit), and this one runs \(length). Choose another model in Settings › Video avatars."
                return
            }
            model = instead
            lines.append("\(chosen.name) only takes pearls under \(limit), and this one runs \(length), so this video will be made with \(instead.name). Your choice in Settings stays as it is.")
        }
        if let cost = model.cost(seconds: seconds), let rate = model.dollarsPerSecond {
            lines.append("This pearl runs \(length). With \(model.name) it should cost about \(cost.dollars) (fal.ai charges \(rate.formatted(.currency(code: "USD").precision(.fractionLength(2...4)))) a second).")
        }
        if let balance = settings.falBalance {
            lines.append("Your fal.ai balance is \(balance.dollars).")
        }
        if settings.avatars.count > 1, let avatar = quotedAvatar {
            lines.insert("Your avatar \u{201C}\(avatar.name)\u{201D} will speak it.", at: 0)
        }
        lines.append("A short pearl takes a few minutes; a long one can take much longer. If you leave, come back to this pearl and tap Collect. That checks on this same video and doesn't pay for another.")
        quotedModel = model
        videoQuote = lines.joined(separator: "\n\n")
    }

    private func playVideo() async {
        videoActionError = nil
        do {
            player.pause()
            playingVideo = try await PlayingVideo.load(pearlID, in: entryID, library: library)
        } catch {
            videoActionError = "Couldn't open the video: \(error.localizedDescription)"
        }
    }

    private func shareVideo(withSubtitles: Bool) async {
        videoActionError = nil
        preparingVideo = withSubtitles ? "Adding the subtitles to the video…" : "Preparing the video…"
        defer { preparingVideo = nil }
        do {
            let video = withSubtitles ? try await library.subtitledVideoCopy(of: pearlID, in: entryID)
                                      : try await library.videoCopy(of: pearlID, in: entryID)
            presentShareSheet(for: video)
        } catch {
            videoActionError = "Couldn't prepare the video: \(error.localizedDescription)"
        }
    }

    private func respeak(_ newText: String, tone: SpeakingTone? = nil) async {
        if let audio = await library.respeak(pearlID, in: entryID, text: newText,
                                             voiceID: settings.selectedVoiceID, tone: tone) {
            pickedTone = nil
            text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
            player.load(audio, key: pearlID.uuidString)
            player.play()
            // Edited text loses its English version; write a fresh one.
            if let choice = polishers.activeChoice {
                await library.addEnglishIfMissing(to: pearlID, in: entryID, with: choice)
            }
        }
    }

    private func share(_ audioFile: String, entry: RecordingEntry, pearl: Pearl) async {
        actionError = nil
        do {
            let audio = try await library.audioData(audioFile, in: entryID)
            let url = try RecordingFiles.shareCopy(of: audio, title: entry.meta.title, pearlNumber: pearl.number)
            presentShareSheet(for: url)
        } catch {
            actionError = "Couldn't prepare the audio: \(error.localizedDescription)"
        }
    }

    /// Shows the system share sheet for a file.
    private func presentShareSheet(for url: URL) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              var top = scene.keyWindow?.rootViewController
        else { return }
        while let presented = top.presentedViewController { top = presented }
        top.present(UIActivityViewController(activityItems: [url], applicationActivities: nil), animated: true)
    }
}

/// A video picked from Photos, copied somewhere Pearl Forge can read it.
private struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = URL.temporaryDirectory.appending(path: UUID().uuidString)
                .appendingPathExtension(received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}
