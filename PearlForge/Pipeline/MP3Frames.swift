import Foundation

/// Reads MP3 audio frame by frame. Long pearls are spoken by ElevenLabs in
/// pieces, and each piece arrives as a whole MP3 file with its own tags and a
/// header frame giving its own length. Simply joined, players (and the video
/// models) believe the first header and think a three-minute lecture lasts
/// half a minute. `clean` keeps only the sound, so the joined file reads as
/// one file of the right length.
enum MP3Frames {
    /// The audio frames alone: no ID3 tags and no Xing/Info/VBRI header frames.
    /// Returns the data unchanged if it doesn't look like MP3.
    static func clean(_ data: Data) -> Data {
        guard looksLikeMP3(data) else { return data }
        var output = Data(capacity: data.count)
        var found = false
        walk(data) { frame, isHeader in
            found = true
            if !isHeader { output.append(frame) }
        }
        return found ? output : data
    }

    /// Joins pieces of speech into one clean MP3. A single piece is kept as is.
    static func join(_ pieces: [Data]) -> Data {
        guard pieces.count > 1 else { return pieces.first ?? Data() }
        return pieces.reduce(into: Data()) { $0.append(clean($1)) }
    }

    /// How long the audio plays, by counting its frames, or nil if it isn't MP3.
    static func seconds(of data: Data) -> Double? {
        guard looksLikeMP3(data) else { return nil }
        var total = 0.0
        walk(data) { frame, isHeader in
            guard !isHeader, let header = Header(frame) else { return }
            total += Double(header.samplesPerFrame) / Double(header.sampleRate)
        }
        return total > 0 ? total : nil
    }

    /// Whether this is several MP3 files run together (more than one header).
    static func isStitched(_ data: Data) -> Bool {
        guard looksLikeMP3(data) else { return false }
        var headers = 0
        walk(data) { _, isHeader in if isHeader { headers += 1 } }
        return headers > 1
    }

    /// Starts with an ID3 tag or an MP3 frame, so an M4A isn't misread.
    static func looksLikeMP3(_ data: Data) -> Bool {
        let start = [UInt8](data.prefix(4))
        return start.starts(with: [0x49, 0x44, 0x33]) || Header(start) != nil
    }

    // MARK: Parsing

    private struct Header {
        let length: Int
        let sampleRate: Int
        let samplesPerFrame: Int
        /// Where a Xing/Info header would sit, after the side information.
        let sideInfoEnd: Int

        init?<C: Collection>(_ bytes: C) where C.Element == UInt8, C.Index == Int {
            guard bytes.count >= 4 else { return nil }
            let start = bytes.startIndex
            let b1 = bytes[start + 1], b2 = bytes[start + 2], b3 = bytes[start + 3]
            guard bytes[start] == 0xFF, b1 & 0xE0 == 0xE0 else { return nil }
            let version = (b1 >> 3) & 0x03   // 3 = MPEG-1, 2 = MPEG-2, 0 = MPEG-2.5
            let layer = (b1 >> 1) & 0x03     // 1 = Layer III
            let bitrateIndex = Int(b2 >> 4)
            let rateIndex = Int((b2 >> 2) & 0x03)
            let padding = Int((b2 >> 1) & 0x01)
            let mono = (b3 >> 6) == 3
            guard version != 1, layer == 1, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return nil }

            let mpeg1 = version == 3
            let bitrates = mpeg1 ? [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
                                 : [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
            let rates = [44100, 48000, 32000]
            sampleRate = rates[rateIndex] >> (mpeg1 ? 0 : (version == 2 ? 1 : 2))
            samplesPerFrame = mpeg1 ? 1152 : 576
            length = (mpeg1 ? 144 : 72) * bitrates[bitrateIndex] * 1000 / sampleRate + padding
            sideInfoEnd = 4 + (mpeg1 ? (mono ? 17 : 32) : (mono ? 9 : 17))
        }
    }

    /// Calls `visit` with each audio frame, and whether it's a header frame
    /// (Xing, Info or VBRI) rather than sound. Skips ID3 tags and stray bytes.
    private static func walk(_ data: Data, _ visit: (Data, Bool) -> Void) {
        let bytes = [UInt8](data)
        var i = 0
        while i + 4 <= bytes.count {
            // An ID3v2 tag: "ID3", version, flags, then a 28-bit size.
            if bytes[i] == 0x49, bytes[i + 1] == 0x44, bytes[i + 2] == 0x33, i + 10 <= bytes.count {
                let size = bytes[(i + 6)...(i + 9)].reduce(0) { $0 << 7 | Int($1 & 0x7F) }
                let footer = bytes[i + 5] & 0x10 != 0 ? 10 : 0
                i += 10 + size + footer
                continue
            }
            // An ID3v1 tag: "TAG" and 125 more bytes.
            if bytes[i] == 0x54, bytes[i + 1] == 0x41, bytes[i + 2] == 0x47, i + 128 <= bytes.count {
                i += 128
                continue
            }
            guard let header = Header(bytes[i..<(i + 4)]), header.length > 4,
                  i + header.length <= bytes.count
            else {
                i += 1
                continue
            }
            let frame = bytes[i..<(i + header.length)]
            visit(Data(frame), isVBRHeader(frame, header))
            i += header.length
        }
    }

    private static func isVBRHeader(_ frame: ArraySlice<UInt8>, _ header: Header) -> Bool {
        func tag(at offset: Int) -> String? {
            let start = frame.startIndex + offset
            guard start + 4 <= frame.endIndex else { return nil }
            return String(decoding: frame[start..<(start + 4)], as: UTF8.self)
        }
        let xing = tag(at: header.sideInfoEnd)
        return xing == "Xing" || xing == "Info" || tag(at: 36) == "VBRI"
    }
}
