import AVFoundation
import Foundation
import UIKit

/// Video pearls: a picture of one of your avatars (see AvatarStore),
/// lip-synced to a pearl's audio by one of the models in VideoModel.
/// ElevenLabs' own Avatars page has no API yet, so the app works from a
/// picture of the avatar instead.
enum AvatarVideo {
    static let model = "creatify-aurora"
    static let resolution = "720p"
    /// ElevenLabs asks apps to check on a video no more than every 10 seconds.
    static let pollInterval: Duration = .seconds(10)
    static let chosenModelKey = "videoModel"
    /// Sent with every fal.ai video. Left to themselves the models invent
    /// gestures, such as a floating hand waving in from the bottom of a
    /// picture cut off at the chest, and Kling Pro once painted a green,
    /// bird-like pattern onto a plain black shirt (December 2026).
    static let directions = "A person speaking directly to the camera with a calm, natural expression and subtle head movement. Hands and arms stay still and out of view. Clothing stays exactly as in the photo: plain fabric, with no logos, prints, graphics, patterns or colour changes appearing on it. Steady framing, no camera movement."

    static let needsProMessage = "Making videos from the app needs ElevenLabs Pro or higher. On your plan, make the video in ElevenLabs Avatars instead, then use Add video."

    /// Whether your plan lets apps make videos: false below Pro, nil when the
    /// plan isn't known (the attempt then tells you).
    static func planAllowsApp(tier: String?) -> Bool? {
        guard let tier = tier?.lowercased(), !tier.isEmpty else { return nil }
        return !["free", "starter", "creator"].contains(where: tier.hasPrefix)
    }

    // MARK: Cost

    /// How long the pearl's audio plays for. MP3s are measured frame by
    /// frame: a lecture spoken in pieces before December 2026 carries the
    /// first piece's length in its header, which AVAudioPlayer believes.
    static func seconds(of audio: Data) -> Double? {
        MP3Frames.seconds(of: audio)
            ?? (try? AVAudioPlayer(data: audio)).map(\.duration).flatMap { $0 > 0 ? $0 : nil }
    }

    /// Credits per second of speech, from the videos Pearl Forge made before
    /// (the middle of the last five), or nil before the first one.
    static func creditsPerSecond(from pearls: [Pearl]) -> Double? {
        let rates = pearls
            .filter { $0.videoGenerationID == nil }
            .sorted { $0.created > $1.created }
            .compactMap { pearl -> Double? in
                guard let credits = pearl.videoCredits, let seconds = pearl.videoSeconds, seconds > 0 else { return nil }
                return Double(credits) / seconds
            }
            .prefix(5)
            .sorted()
        return rates.isEmpty ? nil : rates[rates.count / 2]
    }
}

/// What animates the avatar picture: ElevenLabs (Pro plans and up), or one
/// of the avatar models on fal.ai, paid per second of video with no
/// subscription.
struct VideoModel: Identifiable, Hashable {
    /// Saved as the choice in Settings.
    let id: String
    let name: String
    /// What it's good for, under its name in the picker.
    let strength: String
    /// fal.ai's model, or nil for ElevenLabs.
    let falEndpoint: String?
    /// Extra settings sent with the picture and audio.
    var falInput: [String: String] = [:]
    /// fal.ai's list price per second of video, as of November 2026.
    var dollarsPerSecond: Double?
    /// Creatify bills whole seconds: a 9.4-second video costs as much as 10.
    var billsWholeSeconds = false
    /// The longest pearl the model can take, in seconds.
    var maxSeconds: Double?

    var isFal: Bool { falEndpoint != nil }

    /// What a video of this many seconds of speech should cost, in dollars.
    func cost(seconds: Double) -> Double? {
        dollarsPerSecond.map { (billsWholeSeconds ? seconds.rounded(.up) : seconds) * $0 }
    }

    /// "$3.37 a minute", or what ElevenLabs needs.
    var priceLine: String {
        guard let perMinute = cost(seconds: 60) else { return "Needs ElevenLabs Pro or higher" }
        return "About \(perMinute.dollars) a minute"
    }

    static let elevenLabs = VideoModel(id: "elevenlabs", name: "ElevenLabs (Creatify Aurora)",
                                       strength: "Uses your ElevenLabs plan's credits", falEndpoint: nil)

    static let fal: [VideoModel] = [
        VideoModel(id: "kling-standard", name: "Kling Avatar v2 Standard",
                   strength: "Everyday pearls, the cheapest",
                   falEndpoint: "fal-ai/kling-video/ai-avatar/v2/standard", dollarsPerSecond: 0.0562),
        VideoModel(id: "kling-pro", name: "Kling Avatar v2 Pro",
                   strength: "Sharper Kling",
                   falEndpoint: "fal-ai/kling-video/ai-avatar/v2/pro", dollarsPerSecond: 0.115),
        VideoModel(id: "aurora-480p", name: "Creatify Aurora, 480p",
                   strength: "The model ElevenLabs uses, smaller picture",
                   falEndpoint: "fal-ai/creatify/aurora", falInput: ["resolution": "480p"],
                   dollarsPerSecond: 0.07, billsWholeSeconds: true),
        VideoModel(id: "aurora-720p", name: "Creatify Aurora, 720p",
                   strength: "The model ElevenLabs uses",
                   falEndpoint: "fal-ai/creatify/aurora", falInput: ["resolution": "720p"],
                   dollarsPerSecond: 0.14, billsWholeSeconds: true),
        VideoModel(id: "omnihuman", name: "OmniHuman 1.5",
                   strength: "Most lifelike gestures; pearls up to 1 minute",
                   falEndpoint: "fal-ai/bytedance/omnihuman/v1.5", falInput: ["resolution": "720p"],
                   dollarsPerSecond: 0.16, maxSeconds: 60),
    ]

    static let all = fal + [elevenLabs]
    static let standard = fal[0]

    static func withID(_ id: String?) -> VideoModel {
        all.first { $0.id == id } ?? standard
    }

    /// The name of the fal.ai model a video was made with.
    static func name(ofEndpoint endpoint: String) -> String {
        let name = fal.first { $0.falEndpoint == endpoint }?.name ?? endpoint
        // Both Aurora sizes share one model.
        return name.components(separatedBy: ",").first ?? name
    }
}

extension AvatarVideo {
    /// How many checks in a row may go wrong before waiting stops.
    static let missesAllowed = 6

    /// Checks on a video until it's finished, then downloads it. A dropped
    /// connection doesn't stop the wait: iOS cuts them whenever you leave the
    /// app, and the next check picks up where this one left off.
    static func wait(goneMessage: String, progress: @MainActor (VideoGeneration) -> Void,
                     check: () async throws -> VideoGeneration) async throws -> Data {
        var misses = 0
        while true {
            do {
                let state = try await check()
                if case .finished(let url) = state {
                    return try await download(url, goneMessage: goneMessage)
                }
                misses = 0
                await progress(state)
            } catch let error where mayPass(error) && misses < missesAllowed {
                misses += 1
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    private static func download(_ url: URL, goneMessage: String) async throws -> Data {
        let request = URLRequest(url: url, timeoutInterval: PipelineConfig.requestTimeout)
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: return data
        case 403, 404, 410: throw PipelineError(message: goneMessage)
        case let status: throw VideoCheckMissed(message: "Couldn't download the video (\(status)). Try Collect again in a few minutes.")
        }
    }

    private static func mayPass(_ error: Error) -> Bool {
        if error is VideoCheckMissed { return true }
        switch (error as? URLError)?.code {
        case .networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .dataNotAllowed:
            return true
        default:
            return false
        }
    }
}

/// A check on a video that went wrong in a way that may well pass, such as
/// the service being busy. The video stays on record.
struct VideoCheckMissed: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

/// ElevenLabs or fal.ai gave up on a video. Unlike a lost connection, there's
/// nothing left to collect.
struct VideoFailed: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

/// A video ElevenLabs or fal.ai is making: waiting its turn (with how many
/// are ahead of it, when the service says), being made, or finished with a
/// download link.
enum VideoGeneration {
    case queued(position: Int?)
    case working
    case finished(URL)
}

extension ElevenLabsClient {
    /// Starts a lip-synced video of the picture speaking the audio, and
    /// returns its id for checkVideo.
    func startLipSyncVideo(picture: Data, audio: Data) async throws -> String {
        let body: [String: Any] = [
            "model_id": AvatarVideo.model,
            "resolution": AvatarVideo.resolution,
            "image": ["type": "inline_base64", "content_base64": picture.base64EncodedString(),
                      "mime_type": "image/jpeg"],
            "audio": ["type": "inline_base64", "content_base64": audio.base64EncodedString(),
                      "mime_type": "audio/mpeg"],
        ]
        var request = URLRequest(url: PipelineConfig.elevenLabsBase.appending(path: "flows/video"),
                                 timeoutInterval: PipelineConfig.requestTimeout)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await PipelineHTTP.send(request, failure: "ElevenLabs couldn't start the video",
                                               explanations: [402: AvatarVideo.needsProMessage])

        struct Response: Decodable { let id: String? }
        guard let id = try JSONDecoder().decode(Response.self, from: data).id, !id.isEmpty else {
            throw PipelineError(message: "ElevenLabs didn't say which video it started.")
        }
        return id
    }

    /// Where a video ElevenLabs is making has got to. Its download link
    /// expires after about an hour, so ask again rather than keeping it.
    func checkVideo(_ id: String) async throws -> VideoGeneration {
        var request = URLRequest(url: PipelineConfig.elevenLabsBase.appending(path: "flows/video")
                                    .appending(path: id),
                                 timeoutInterval: 60)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        let data = try await PipelineHTTP.send(request, failure: "Couldn't check on the video")

        struct Response: Decodable {
            let status: String?
            let contentURL: String?
            let errorMessage: String?

            enum CodingKeys: String, CodingKey {
                case status
                case contentURL = "content_url"
                case errorMessage = "error_message"
            }
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        switch response.status {
        case "completed":
            guard let link = response.contentURL, let url = URL(string: link) else {
                throw PipelineError(message: "ElevenLabs finished the video but didn't say where it is.")
            }
            return .finished(url)
        case "failed":
            throw VideoFailed(message: "ElevenLabs couldn't make the video: "
                                + (response.errorMessage ?? "it didn't say why.") + " Failed videos aren't charged.")
        default:
            return .working
        }
    }

    /// Checks on a video until it's finished, then downloads it. `progress`
    /// hears where it has got to after each check.
    func waitForVideo(_ id: String, progress: @MainActor (VideoGeneration) -> Void = { _ in }) async throws -> Data {
        try await AvatarVideo.wait(goneMessage: "ElevenLabs no longer has this video's file. To make it again, choose Start over.",
                                   progress: progress) {
            try await checkVideo(id)
        }
    }
}
