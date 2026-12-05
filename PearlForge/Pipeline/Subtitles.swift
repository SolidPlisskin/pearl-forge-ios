import AVFoundation
import CoreImage
import Foundation
import UIKit
import UniformTypeIdentifiers

/// English subtitles for a video in another language: Scribe hears when each
/// word is said, the words are grouped into subtitle lines, and the AI writes
/// each line in English, so the English stays in time with the speech.
enum Subtitles {
    /// The longest a subtitle runs before a new one starts, in words and seconds.
    static let maxWords = 14
    static let maxSeconds = 6.5
    /// A pause this long (in seconds) starts a new subtitle.
    static let pauseBreak = 0.9

    /// English subtitles for the speech in a video.
    static func english(forVideoAt video: URL, with choice: PolisherChoice) async throws -> [Subtitle] {
        let sound = try await audio(of: video)
        defer { try? FileManager.default.removeItem(at: sound) }
        let words = try await Forge.elevenLabs().transcribeWords(audioAt: sound)
        let spoken = lines(from: words)
        guard !spoken.isEmpty else {
            throw PipelineError(message: "No speech was heard in this video.")
        }
        let english = try await translate(spoken.map(\.text), with: choice)
        return zip(spoken, english).map { Subtitle(start: $0.start, end: $0.end, text: $1) }
    }

    /// Groups timed words into subtitle lines: a new line after the end of a
    /// sentence, a pause, or when a line gets long. Each line stays up a
    /// little after its last word, until the next one starts.
    static func lines(from words: [TimedWord]) -> [Subtitle] {
        var lines: [Subtitle] = []
        var current: Subtitle?
        var count = 0

        func finish() {
            if var line = current {
                line.text = line.text.trimmingCharacters(in: .whitespaces)
                if !line.text.isEmpty { lines.append(line) }
            }
            current = nil
            count = 0
        }

        for word in words where word.isWord {
            if let line = current,
               word.start - line.end > pauseBreak || count >= maxWords || word.end - line.start > maxSeconds {
                finish()
            }
            var line = current ?? Subtitle(start: word.start, end: word.end, text: "")
            line.text += (line.text.isEmpty ? "" : " ") + word.text
            line.end = word.end
            current = line
            count += 1
            let last = word.text.last
            if (count >= 4 && last.map(".!?…".contains) == true) || (count >= 9 && last.map(",;:".contains) == true) {
                finish()
            }
        }
        finish()

        for index in lines.indices {
            let next = index + 1 < lines.count ? lines[index + 1].start : lines[index].end + 1
            lines[index].end = min(max(lines[index].end + 0.5, lines[index].start + 1.2), next)
        }
        return lines
    }

    // MARK: Translating

    static let translationPrompt = """
        You translate subtitles into English. You'll get a numbered list of subtitle lines, in order, from one person speaking.

        Translate each line into natural, plain English, keeping it under its own number so it stays in time with the speech. Read the lines together so the meaning carries across them; when the word order needs it, you may move a word or two to a neighbouring line. Keep every line, even a short one.

        Reply with only the numbered lines, one per line, written as "3. The English line", the same number of lines you were given, and nothing else.
        """

    /// Each line in English, in the same order.
    static func translate(_ lines: [String], with choice: PolisherChoice) async throws -> [String] {
        let numbered = lines.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let reply = try await Forge.translate(numbered, system: translationPrompt, with: choice).text
        let english = parseNumbered(reply)
        let translated = (1...lines.count).compactMap { english[$0] }
        guard translated.count == lines.count, translated.allSatisfy({ !$0.isEmpty }) else {
            throw PipelineError(message: "The English subtitles didn't line up with the speech. Please try again.")
        }
        return translated
    }

    /// "1. Hello\n2. Goodbye" → [1: "Hello", 2: "Goodbye"].
    static func parseNumbered(_ reply: String) -> [Int: String] {
        var lines: [Int: String] = [:]
        for line in reply.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard let mark = line.firstIndex(where: { $0 == "." || $0 == ")" }),
                  let number = Int(line[..<mark])
            else { continue }
            lines[number] = line[line.index(after: mark)...].trimmingCharacters(in: .whitespaces)
        }
        return lines
    }

    // MARK: Audio and video files

    /// The video's sound as an M4A file, much smaller to send than the video.
    static func audio(of video: URL) async throws -> URL {
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: video), presetName: AVAssetExportPresetAppleM4A)
        else { throw PipelineError(message: "The sound couldn't be taken from this video.") }
        let output = URL.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
        try await export(session, to: output, as: .m4a, failure: "The sound couldn't be taken from this video.")
        return output
    }

    /// Makes a copy of the video with the subtitles drawn along the bottom,
    /// so they show wherever it's shared.
    static func burn(_ subtitles: [Subtitle], into video: URL, to output: URL) async throws {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw PipelineError(message: "This video's picture couldn't be read.")
        }
        let (naturalSize, transform) = try await track.load(.naturalSize, .preferredTransform)
        let turned = naturalSize.applying(transform)
        let size = CGSize(width: abs(turned.width), height: abs(turned.height))
        guard size.width > 0, size.height > 0 else {
            throw PipelineError(message: "This video's picture couldn't be read.")
        }
        let pictures = subtitles.filter { $0.end > $0.start }.compactMap { subtitle in
            picture(for: subtitle, in: size).map { (subtitle: subtitle, picture: $0) }
        }
        // Each frame gets the subtitle being said at that moment laid over it.
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            let seconds = request.compositionTime.seconds
            if let showing = pictures.last(where: { $0.subtitle.start <= seconds && seconds < $0.subtitle.end }) {
                request.finish(with: showing.picture.composited(over: request.sourceImage), context: nil)
            } else {
                request.finish(with: request.sourceImage, context: nil)
            }
        }

        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw PipelineError(message: "The subtitles couldn't be added to this video.")
        }
        session.videoComposition = composition
        try? FileManager.default.removeItem(at: output)
        try await export(session, to: output, as: .mp4, failure: "The subtitles couldn't be added to this video.")
    }

    /// One subtitle as a picture: white text on a dark band, placed near the
    /// bottom of a frame this size.
    private static func picture(for subtitle: Subtitle, in size: CGSize) -> CIImage? {
        let fontSize = (min(size.width, size.height) * 0.045).rounded()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let text = NSAttributedString(string: subtitle.text, attributes: [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph,
        ])
        let textSize = text.boundingRect(with: CGSize(width: size.width * 0.86, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).integral.size
        let padding = CGSize(width: fontSize * 0.5, height: fontSize * 0.25)
        let bandSize = CGSize(width: textSize.width + padding.width * 2, height: textSize.height + padding.height * 2)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let band = UIGraphicsImageRenderer(size: bandSize, format: format).image { _ in
            UIColor.black.withAlphaComponent(0.6).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: bandSize), cornerRadius: fontSize * 0.3).fill()
            text.draw(with: CGRect(origin: CGPoint(x: padding.width, y: padding.height), size: textSize),
                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
        guard let cgImage = band.cgImage else { return nil }
        // Core Image measures from the bottom-left corner.
        return CIImage(cgImage: cgImage).transformed(by: CGAffineTransform(
            translationX: ((size.width - bandSize.width) / 2).rounded(), y: (size.height * 0.06).rounded()))
    }

    private static func export(_ session: AVAssetExportSession, to output: URL, as type: AVFileType,
                               failure: String) async throws {
        if #available(iOS 18, *) {
            do {
                try await session.export(to: output, as: type)
            } catch {
                throw PipelineError(message: "\(failure) \(error.localizedDescription)")
            }
        } else {
            session.outputURL = output
            session.outputFileType = type
            await session.export()
            guard session.status == .completed else {
                throw PipelineError(message: "\(failure) \(session.error?.localizedDescription ?? "")")
            }
        }
    }
}

/// A word Scribe heard, with when it was said, in seconds.
struct TimedWord {
    let text: String
    let start: Double
    let end: Double
    /// "word", "spacing" or "audio_event".
    var type = "word"

    var isWord: Bool { type == "word" && !text.trimmingCharacters(in: .whitespaces).isEmpty }
}

extension ElevenLabsClient {
    /// Every word in the recording at `fileURL`, with when it was said.
    func transcribeWords(audioAt fileURL: URL) async throws -> [TimedWord] {
        let mimeType = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        var form = MultipartForm()
        form.addField("model_id", PipelineConfig.transcriptionModel)
        form.addField("tag_audio_events", "false")
        form.addField("diarize", "false")
        form.addField("timestamps_granularity", "word")
        form.addFile("file", filename: fileURL.lastPathComponent, mimeType: mimeType,
                     data: try Data(contentsOf: fileURL))

        var request = URLRequest(url: PipelineConfig.elevenLabsBase.appendingPathComponent("speech-to-text"),
                                 timeoutInterval: PipelineConfig.requestTimeout)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.body
        let data = try await PipelineHTTP.send(request, failure: "Listening to the video failed")

        struct Response: Decodable {
            struct Word: Decodable {
                let text: String?
                let start: Double?
                let end: Double?
                let type: String?
            }
            let words: [Word]?
        }
        return (try JSONDecoder().decode(Response.self, from: data).words ?? []).compactMap { word in
            guard let text = word.text, let start = word.start, let end = word.end else { return nil }
            return TimedWord(text: text, start: start, end: end, type: word.type ?? "word")
        }
    }
}

extension Subtitle {
    /// The subtitle on screen at a moment in the video, if any.
    static func showing(at seconds: Double, in subtitles: [Subtitle]) -> Subtitle? {
        subtitles.last { $0.start <= seconds && seconds < $0.end }
    }
}
