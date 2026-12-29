import SwiftUI

/// One recording: your original voice note and transcript, its topics, every
/// pearl forged from it, and reading found for it. For a lecture: what you
/// asked for, the lecture, its sources and what it cost.
struct RecordingDetailView: View {
    let entryID: String
    let library: RecordingLibrary
    let settings: SettingsModel
    let polishers: PolishersModel

    @State private var player = AudioPlayback()
    @State private var showingForgeSheet = false
    @State private var showingTranscript = false
    @State private var editingTopics = false
    @State private var opened: WebPage?

    var body: some View {
        if let entry = library.entry(entryID) {
            content(entry)
        } else {
            ContentUnavailableView("This recording was deleted", systemImage: "trash")
        }
    }

    private func content(_ entry: RecordingEntry) -> some View {
        Form {
            Section {
                Text(entry.displayTitle)
                    .font(.headline)
                Text(entry.meta.created.formatted(date: .complete, time: .shortened))
                    .foregroundStyle(.secondary)
                if let lecture = entry.meta.lecture {
                    Label("Lecture · about \(LectureLength.label(seconds: lecture.lengthSeconds))", systemImage: "graduationcap")
                        .foregroundStyle(.secondary)
                }
                if let gist = entry.meta.gist, !gist.isEmpty {
                    Text(gist)
                        .font(.subheadline)
                        .italic()
                        .foregroundStyle(.secondary)
                }
            }

            topicsSection(entry)

            if let playing = nowPlayingPearl(in: entry) {
                Section("Now playing · Pearl \(playing.number)") {
                    PlayerRow(player: player)
                }
            }

            Section(originalHeader(entry)) {
                if entry.meta.isTyped || entry.meta.lecture != nil {
                    Text(entry.transcript)
                        .textSelection(.enabled)
                }
                if !entry.meta.isTyped, let original = entry.meta.originalFile {
                    AudioItemRow(title: entry.meta.lecture == nil ? "Play what you said" : "Play your request", key: "original",
                                 fileExtension: (original as NSString).pathExtension, player: player) {
                        try await library.audioData(original, in: entry.id)
                    }
                }
                if !entry.meta.isTyped && entry.meta.lecture == nil {
                    DisclosureGroup("What you said", isExpanded: $showingTranscript) {
                        Text(entry.transcript)
                            .textSelection(.enabled)
                    }
                }
            }

            Section {
                if let step = library.forging[entry.id] {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(step.progressLabel)
                    }
                }
                ForEach(entry.pearlsNewestFirst) { pearl in
                    NavigationLink {
                        PearlView(entryID: entry.id, pearlID: pearl.id, library: library,
                                  settings: settings, polishers: polishers, player: player)
                    } label: {
                        PearlRow(entry: entry, pearl: pearl, library: library, polishers: polishers)
                    }
                }
                if entry.meta.lecture == nil {
                    Button {
                        showingForgeSheet = true
                    } label: {
                        Label("Forge a new pearl", systemImage: "sparkles")
                    }
                    .disabled(library.forging[entry.id] != nil || settings.selectedVoiceID.isEmpty
                              || polishers.readyProviders.isEmpty)
                }
            } header: {
                Text(entry.meta.lecture == nil ? "Pearls" : "The lecture")
            } footer: {
                if let error = library.forgeErrors[entry.id] {
                    Text(error).foregroundStyle(.red)
                } else if entry.meta.lecture != nil {
                    Text("Open it to read or edit the text and speak it again. For a different take, ask for another lecture on the Create screen.")
                } else {
                    Text(entry.meta.isTyped
                         ? "Each pearl is a fresh run of what you wrote through the forge. Your text itself is never changed."
                         : "Each pearl is a fresh run of your original words through the forge. Your recording itself is never changed.")
                }
            }

            readingSection(entry)

            if let lecture = entry.meta.lecture {
                lectureCostSection(lecture)
            }
        }
        .navigationTitle(entry.meta.lecture == nil ? "Recording" : "Lecture")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await library.setFavorite(!entry.meta.favorite, for: entry.id) }
                } label: {
                    Image(systemName: entry.meta.favorite ? "star.fill" : "star")
                }
                .accessibilityLabel(entry.meta.favorite ? "Remove from favorites" : "Add to favorites")
            }
        }
        .sheet(isPresented: $editingTopics) {
            TopicEditor(entryID: entry.id, current: entry.meta.categories ?? [], library: library)
        }
        .sheet(item: $opened) { page in
            SafariView(url: page.url).ignoresSafeArea()
        }
        .sheet(isPresented: $showingForgeSheet) {
            ForgeSheet(initialMode: entry.pearlsNewestFirst.first?.mode ?? .clean, polishers: polishers) { mode, notes, polisher in
                Task {
                    if let result = await library.forgeNewPearl(for: entry.id, mode: mode, notes: notes,
                                                                polisher: polisher, voiceID: settings.selectedVoiceID) {
                        player.load(result.1, key: result.0.id.uuidString)
                        player.play()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func topicsSection(_ entry: RecordingEntry) -> some View {
        Section {
            if library.sorting.contains(entry.id) {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Sorting into topics…")
                }
            } else if let topics = entry.meta.categories, !topics.isEmpty {
                TopicChips(topics: topics)
                    .padding(.vertical, 4)
            } else {
                Text(entry.meta.categories == nil ? "Not sorted into topics yet." : "No topics.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Edit topics") { editingTopics = true }
                if let choice = polishers.activeChoice {
                    Spacer()
                    Button(entry.meta.categories == nil ? "Sort automatically" : "Sort again") {
                        Task { await library.sortIntoTopics(entry.id, with: choice) }
                    }
                }
            }
            .buttonStyle(.borderless)
            .disabled(library.sorting.contains(entry.id))
        } header: {
            Text("Topics")
        } footer: {
            if let error = library.sortErrors[entry.id] {
                Text(error).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private func readingSection(_ entry: RecordingEntry) -> some View {
        let isSearching = library.findingReferences.contains(entry.id)
        Section {
            ForEach(entry.meta.references) { reference in
                Button {
                    if let url = URL(string: reference.url) { opened = WebPage(url: url) }
                } label: {
                    ReferenceRow(reference: reference)
                }
                .swipeActions {
                    Button(role: .destructive) {
                        Task { await library.deleteReference(reference.id, from: entry.id) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
            if isSearching {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Searching PubMed and the web… this can take a minute or two.")
                }
            } else {
                Button {
                    Task { await library.findReferences(for: entry.id, claudeModel: claudeModel) }
                } label: {
                    Label(entry.meta.references.isEmpty ? "Find reading" : "Find more reading", systemImage: "books.vertical")
                }
                .disabled(polishers.status[.anthropic] == .notSet)
            }
        } header: {
            Text(entry.meta.lecture == nil ? "Reading" : "Sources")
        } footer: {
            if let error = library.referenceErrors[entry.id] {
                Text(error).foregroundStyle(.red)
            } else if polishers.status[.anthropic] == .notSet {
                Text("Finding reading uses Claude's web search. Add your Claude key in the AI tab.")
            } else if let notice = library.referenceNotices[entry.id] {
                Text(notice)
            } else if entry.meta.lecture != nil {
                Text("What the lecture draws on, each checked against the actual search results. Also kept in the Reading tab.")
            } else if entry.meta.references.isEmpty {
                Text("Searches PubMed for peer-reviewed research and the web for essays, articles and blog posts related to this thought. Everything found is also kept in the Reading tab.")
            }
        }
    }

    private func originalHeader(_ entry: RecordingEntry) -> String {
        if entry.meta.lecture != nil { return "What you asked for" }
        return entry.meta.isTyped ? "What you wrote" : "Your original recording"
    }

    private func lectureCostSection(_ lecture: LectureInfo) -> some View {
        Section {
            CostRow(title: "Research & writing", value: lecture.claudeCost?.dollars ?? "not known",
                    detail: CreateModel.lectureModelName(lecture.model)
                        + (lecture.webSearches.map { " · \($0) web search\($0 == 1 ? "" : "es")" } ?? ""))
            if let characters = lecture.characters {
                CostRow(title: "Your voice", value: lecture.voiceCost.map { "about " + $0.dollars } ?? "free plan",
                        detail: "\(characters.formatted()) ElevenLabs credits")
            }
        } header: {
            Text("What it cost")
        } footer: {
            Text("When it was made. Speaking it again uses the ElevenLabs credits again.")
        }
    }

    /// The Claude model chosen for finding reading in the AI tab.
    private var claudeModel: String {
        polishers.readingModel
    }

    /// The pearl loaded in the player, if any (not the original recording).
    private func nowPlayingPearl(in entry: RecordingEntry) -> Pearl? {
        guard let key = player.loadedKey, let id = UUID(uuidString: key) else { return nil }
        return entry.pearl(id)
    }
}

/// A pearl in the list: a still from its video if it has one, its number,
/// mode and language, its AI, your request, and how it starts (in English
/// when it's in another language, with the original underneath).
private struct PearlRow: View {
    let entry: RecordingEntry
    let pearl: Pearl
    let library: RecordingLibrary
    let polishers: PolishersModel

    var body: some View {
        let text = entry.pearlTexts[pearl.id] ?? ""
        let language = entry.otherLanguage(of: pearl)
        HStack(alignment: .top, spacing: 12) {
            if pearl.videoFile != nil || pearl.videoGenerationID != nil {
                VideoStill(entryID: entry.id, pearl: pearl, library: library, width: 48, height: 64)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Pearl \(pearl.number) · \(pearl.mode.title)")
                    .font(.headline)
                if let by = polishedBy(pearl, polishers: polishers) {
                    Text(by)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let notes = pearl.notes, !notes.isEmpty, !Self.isLanguageRequest(notes) {
                    Text("“\(notes)”")
                        .font(.subheadline)
                        .italic()
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if language != nil, let english = pearl.english {
                    Text(english)
                        .font(.subheadline)
                        .lineLimit(2)
                    Text(text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(text)
                        .font(.subheadline)
                        .lineLimit(2)
                    if library.translating.contains(pearl.id) {
                        Text("Writing it in English…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if language != nil || pearl.videoFile != nil || pearl.videoGenerationID != nil
                    || library.videoWork[pearl.id] != nil {
                    FlowLayout(spacing: 6) {
                        if let language {
                            Badge(text: language, symbol: "globe", color: .blue)
                        }
                        if library.videoWork[pearl.id] != nil {
                            Badge(text: "Making video", symbol: "hourglass", color: .orange)
                        } else if pearl.videoGenerationID != nil {
                            Badge(text: "Video to collect", symbol: "arrow.down.circle", color: .orange)
                        } else if pearl.videoFile != nil {
                            Badge(text: "Video", symbol: "film", color: .purple)
                        }
                    }
                    .padding(.top, 2)
                }
                Text(pearl.created.formatted(date: .abbreviated, time: .shortened)
                     + (pearl.audioFile == nil ? " · no audio yet" : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    /// The request Pearl Forge adds for "Speak in"; the language badge says it.
    private static func isLanguageRequest(_ notes: String) -> Bool {
        SpeechLanguages.all.contains { SpeechLanguages.request(for: $0) == notes }
    }
}

/// "Claude · Claude Opus 5.5" for a pearl, when known.
@MainActor
func polishedBy(_ pearl: Pearl, polishers: PolishersModel) -> String? {
    guard let model = pearl.refinedBy else { return nil }
    guard let provider = pearl.polisher.flatMap(PolisherProvider.init(rawValue:)) else { return model }
    return "\(provider.name) · \(polishers.modelName(model, for: provider))"
}
