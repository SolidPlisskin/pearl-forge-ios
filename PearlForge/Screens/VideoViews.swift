import AVKit
import SwiftUI

/// A still from a pearl's video, with a play mark, or a film placeholder
/// while there's no still (the video is still being made, or is in iCloud).
struct VideoStill: View {
    let entryID: String
    let pearl: Pearl
    let library: RecordingLibrary
    var width: CGFloat = 54
    var height: CGFloat = 72

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(.tint.opacity(0.15))
                Image(systemName: pearl.videoFile == nil ? "hourglass" : "film")
                    .font(.title3)
                    .foregroundStyle(.tint)
            }
            if pearl.videoFile != nil {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: min(width, height) * 0.38))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.45))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: "\(pearl.videoFile ?? "")#\(library.videoRevisions[pearl.id] ?? 0)") {
            image = await library.videoStill(of: pearl.id, in: entryID)
        }
        .accessibilityHidden(true)
    }
}

/// A pearl's video ready to play, with what it says in English when it's in
/// another language.
struct PlayingVideo: Identifiable {
    let url: URL
    /// The pearl's text, as spoken in the video.
    var text: String?
    /// The language it's spoken in when that isn't yours, and its English version.
    var language: String?
    var english: String?
    /// English subtitles timed to the speech, when they've been made.
    var subtitles: [Subtitle]?

    var id: URL { url }

    /// Copies the pearl's video out for playing (downloading it from iCloud
    /// if needed) and gathers its words.
    @MainActor
    static func load(_ pearlID: UUID, in entryID: String, library: RecordingLibrary) async throws -> PlayingVideo {
        let url = try await library.videoCopy(of: pearlID, in: entryID)
        guard let entry = library.entry(entryID), let pearl = entry.pearl(pearlID) else { return PlayingVideo(url: url) }
        return PlayingVideo(url: url, text: entry.pearlTexts[pearlID], language: entry.otherLanguage(of: pearl),
                            english: pearl.english, subtitles: pearl.subtitles)
    }
}

/// Plays a pearl's video full screen, with its words underneath: in English
/// for a pearl in another language (switchable to the original), so you can
/// follow what your avatar is saying. English subtitles, when made, show
/// along the bottom of the video.
struct VideoPlayerScreen: View {
    let video: PlayingVideo

    @State private var player: AVPlayer?
    @State private var showingOriginal = false
    /// The pearl's words under the video. Hidden at first when the video has
    /// subtitles, since those already show what's being said.
    @State private var showingWords: Bool?
    @State private var captions = CaptionState()
    @State private var timeObserver: Any?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let player {
                    SystemVideoPlayer(player: player, captions: captions)
                } else {
                    Color.black
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        AudioOutputButton()
                        Spacer()
                        if video.subtitles != nil {
                            Toggle(isOn: $captions.isOn) {
                                Label("English subtitles", systemImage: "captions.bubble")
                            }
                            .toggleStyle(.button)
                            .font(.callout)
                        }
                        if words != nil {
                            Toggle(isOn: wordsShown) {
                                Label("Text", systemImage: "text.alignleft")
                            }
                            .toggleStyle(.button)
                            .font(.callout)
                        }
                    }
                    .padding([.horizontal, .top])
                    .padding(.bottom, words == nil || !wordsShown.wrappedValue ? 16 : 0)
                    if let words, wordsShown.wrappedValue {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(wordsLabel)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if let language = video.language, video.english != nil {
                                        Button(showingOriginal ? "Show English" : "Show \(language)") {
                                            showingOriginal.toggle()
                                        }
                                        .font(.caption)
                                    }
                                }
                                Text(words)
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                        }
                        .frame(maxHeight: 240)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.11))
            }
            .background(.black)
            .environment(\.colorScheme, .dark)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            try? AudioSession.activateForPlayback()
            let player = AVPlayer(url: video.url)
            self.player = player
            captions.subtitles = video.subtitles
            if video.subtitles != nil {
                let captions = captions
                timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10),
                                                              queue: .main) { time in
                    MainActor.assumeIsolated { captions.seconds = time.seconds }
                }
            }
            player.play()
        }
        .onDisappear {
            player?.pause()
            if let timeObserver { player?.removeTimeObserver(timeObserver) }
            timeObserver = nil
        }
    }

    /// The English version unless you switched to the original; the text
    /// itself for a pearl in your language.
    private var wordsShown: Binding<Bool> {
        Binding(get: { showingWords ?? (video.subtitles == nil) }, set: { showingWords = $0 })
    }

    private var words: String? {
        if video.language != nil, !showingOriginal { return video.english ?? video.text }
        return video.text
    }

    private var wordsLabel: String {
        guard let language = video.language else { return "What you're saying" }
        if showingOriginal || video.english == nil { return "What you're saying, in \(language)" }
        return "What you're saying, in English"
    }
}

/// Where the video has got to and whether to show its English subtitles,
/// shared by the screen's switch and the subtitles drawn over the video.
@MainActor
@Observable
final class CaptionState {
    var subtitles: [Subtitle]?
    var seconds = 0.0
    var isOn = true

    var text: String? {
        guard isOn, let subtitles else { return nil }
        return Subtitle.showing(at: seconds, in: subtitles)?.text
    }
}

/// Apple's own video player, which has the full screen button that SwiftUI's
/// VideoPlayer lacks. Subtitles go in its overlay, so they stay on the video
/// in full screen too.
struct SystemVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let captions: CaptionState

    /// Keeps the subtitles' hosting controller alive. It isn't made a child
    /// of the player: the player moves its overlay into another controller
    /// for full screen, and UIKit stops the app if a child's view is moved
    /// out from under its parent.
    final class Coordinator {
        var captionHost: UIHostingController<CaptionOverlay>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.exitsFullScreenWhenPlaybackEnds = false
        if let overlay = controller.contentOverlayView {
            let host = UIHostingController(rootView: CaptionOverlay(captions: captions))
            host.view.backgroundColor = .clear
            host.view.isUserInteractionEnabled = false
            host.view.frame = overlay.bounds
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.addSubview(host.view)
            context.coordinator.captionHost = host
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}

/// The subtitle showing now, along the bottom of the video, clear of the
/// player's controls.
struct CaptionOverlay: View {
    let captions: CaptionState

    var body: some View {
        VStack {
            Spacer()
            if let text = captions.text {
                Text(text)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 64)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
