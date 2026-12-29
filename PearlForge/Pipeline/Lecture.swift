import Foundation

/// The lecture lengths on offer, in seconds, and what each one means in
/// words, ElevenLabs credits and searches.
enum LectureLength {
    static let options = [30, 45, 60, 180, 300, 600, 900, 1200]
    static let standard = 600

    /// Spoken English runs at about 150 words a minute.
    static func words(seconds: Int) -> Int { max(40, seconds * 150 / 60) }

    /// The longest a lecture should run: 10% over.
    static func maxWords(seconds: Int) -> Int { words(seconds: seconds) * 11 / 10 }

    /// ElevenLabs credits for speaking it, one per character. Lectures run
    /// about six characters a word (counting spaces and punctuation), and in
    /// live tests Claude wrote up to its 10% allowance, so about 1,000 a
    /// minute.
    static func characters(seconds: Int) -> Int { seconds * 1_000 / 60 }

    /// How many web searches Claude may run. Longer lectures cover more
    /// ground; PubMed searches are free and come on top.
    static func webSearches(seconds: Int) -> Int {
        switch seconds {
        case ..<60: return 2
        case ..<180: return 3
        case ..<300: return 4
        case ..<600: return 5
        case ..<900: return 7
        case ..<1200: return 8
        default: return 10
        }
    }

    /// A short talk that gets straight to the point, rather than one with an
    /// introduction, a roadmap and a recap.
    static func isBrief(seconds: Int) -> Bool { seconds < 120 }

    /// The offered length closest to the one asked for; the longer one when
    /// it falls halfway ("two minutes" is as near to 1 as to 3).
    static func nearest(to seconds: Int) -> Int {
        options.min { (abs($0 - seconds), -$0) < (abs($1 - seconds), -$1) } ?? standard
    }

    /// "30 sec", "1 min", "10 min".
    static func label(seconds: Int) -> String {
        seconds < 60 ? "\(seconds) sec" : "\((Double(seconds) / 60).formatted(.number.precision(.fractionLength(0...1)))) min"
    }
}

/// "Give a lecture on the science of sleep", spotted in what you said or typed.
struct LectureRequest: Equatable {
    var topic: String
    /// The length you asked for ("a five-minute lecture"), in seconds, if you said one.
    var seconds: Int?
    /// The tone you asked for ("a funny lecture"), if you described one.
    var tone: SpeakingTone?

    /// The request in `text`, when the text starts by asking for a lecture:
    /// "Give a lecture on…", "Can you give me a 5-minute lecture about…",
    /// "Lecture me on…". A thought that merely mentions a lecture isn't one.
    static func parse(_ text: String) -> LectureRequest? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern.firstMatch(in: text, range: range) else { return nil }
        func group(_ name: String) -> String? {
            Range(match.range(withName: name), in: text).map { String(text[$0]) }
        }
        var topic = group("topic") ?? group("topic2") ?? ""
        // "a 30-second", "a five minute", "a short, funny": whatever describes the lecture.
        var seconds = group("describe").flatMap(lengthSeconds)
        let tone = group("describe").flatMap(SpeakingTone.described(in:))

        // "…on jazz for about ten minutes": the length said at the end.
        let topicRange = NSRange(topic.startIndex..., in: topic)
        if let tail = trailingLength.firstMatch(in: topic, range: topicRange),
           let whole = Range(tail.range, in: topic),
           let said = lengthSeconds(String(topic[whole])) {
            seconds = said
            topic.removeSubrange(whole)
        }
        topic = topic.replacingOccurrences(of: #"^(?:(?:uh|um|er|erm|like|so)\b[\s,]*)+"#, with: "",
                                           options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-–—.!?…\"“”").union(.whitespacesAndNewlines))
        // "Give a lecture on" with nothing after it isn't a request yet.
        let prepositions: Set = ["on", "about", "regarding", "covering", "concerning", "explaining", "into", "of", "for"]
        guard topic.count >= 2, !prepositions.contains(topic.lowercased()) else { return nil }
        return LectureRequest(topic: topic, seconds: seconds, tone: tone)
    }

    private static let lead = #"""
        ^\s*(?:(?:hey|hi|ok|okay|so|um|uh|er|erm|well|alright|all\s+right|right|now)[\s,]+)*
        (?:pearl(?:\s+forge)?[\s,:]+)?(?:please[\s,]+)?
        """#

    private static let lengthWords = "one|two|three|four|five|six|seven|eight|nine|ten|twelve|fifteen|twenty|thirty"

    private static let pattern = try! NSRegularExpression(pattern: lead + #"""
        (?:
          (?:
            (?:(?:can|could|would|will)\s+you\s+(?:please\s+)?)?
            (?:give|do|make|write|prepare|create|deliver|record|play|read)\s+(?:(?:me|us)\s+)?
            | i\s*(?:want|need|would\s+like|['’]?d\s+like)\s+(?:to\s+hear\s+)?
          )
          (?:a|an|the)?\s*
          (?<describe>(?:[^\s.!?]+[\s-]+){0,5}?)
          lecture\b
          (?:[\s,:;\-–—]+(?:on|about|regarding|covering|concerning|explaining|into|of|for)\b)?
          [\s,:;\-–—]*(?<topic>\S.*?)
        | lecture\s+(?:me|us)\s+(?:on|about)\s+(?<topic2>\S.*?)
        )
        [\s.!?…]*$
        """#, options: [.caseInsensitive, .dotMatchesLineSeparators, .allowCommentsAndWhitespace])

    private static let trailingLength = try! NSRegularExpression(pattern: #"""
        [\s,;\-–—]+(?:(?:for|lasting|taking|that['’]?s|that\s+is|of)\s+)?(?:(?:about|around|roughly|maybe)\s+)?
        \#(amounts)[\s-]*\#(units)(?:\s+long)?$
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])

    /// "5", "five", "two and a half", "an", "half an", "a half".
    private static let amounts = #"(?:(?:\d{1,3}|\#(lengthWords))(?:[\s-]+and[\s-]+a[\s-]+half)?|(?:an?[\s-]+)?half(?:[\s-]+an?)?|an?)"#

    private static let units = #"(?:sec(?:ond)?s?|min(?:ute)?s?|h(?:ou)?rs?)\b"#

    /// A length said in seconds, minutes or hours ("30-second", "five minute",
    /// "an hour"), in seconds; or a size word ("short", "in-depth").
    private static let spokenLength = try! NSRegularExpression(pattern: #"""
        (?<amount>\#(amounts))[\s-]*(?<unit>\#(units))
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])

    private static func lengthSeconds(_ text: String) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        if let match = spokenLength.firstMatch(in: text, range: range),
           let amountRange = Range(match.range(withName: "amount"), in: text),
           let unitRange = Range(match.range(withName: "unit"), in: text) {
            let amountText = text[amountRange].lowercased()
            let amount: Double
            let first = amountText.split { $0.isWhitespace || $0 == "-" }.first.map(String.init) ?? ""
            if amountText.contains("half") { amount = Double(number(first) ?? 0) + 0.5 }
            else if amountText == "a" || amountText == "an" { amount = 1 }
            else if let value = number(amountText) { amount = Double(value) }
            else { return nil }
            let unit = text[unitRange].lowercased()
            let seconds = unit.hasPrefix("s") ? amount : unit.hasPrefix("h") ? amount * 3600 : amount * 60
            return max(15, Int(seconds.rounded()))
        }
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
        if !words.isDisjoint(with: ["short", "quick", "brief", "little", "mini", "tiny"]) { return 300 }
        if !words.isDisjoint(with: ["long", "longer", "full", "detailed", "deep", "depth", "lengthy"]) { return 1200 }
        return nil
    }

    private static func number(_ text: String) -> Int? {
        let words = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
                     "nine": 9, "ten": 10, "twelve": 12, "fifteen": 15, "twenty": 20, "thirty": 30]
        let value = Int(text) ?? words[text.lowercased()]
        return value.flatMap { $0 > 0 ? $0 : nil }
    }

}

/// Instructions for researching and writing a lecture.
enum LecturePrompt {
    static func system(seconds: Int, language: SpeechLanguage?, tone: SpeakingTone = .natural) -> String {
        let length = seconds < 60 ? "\(seconds) seconds" : seconds < 90 ? "one minute"
            : "\(LectureLength.label(seconds: seconds).replacingOccurrences(of: " min", with: "")) minutes"
        let shape = LectureLength.isBrief(seconds: seconds)
            ? "- Shaped like a short spoken piece: get straight to the point with the one or two most striking facts, and end on a crisp closing line. No introduction, roadmap or recap; there isn't time."
            : "- Shaped like a good talk: open with why the topic matters, say briefly where you're going, take the main ideas in a sensible order with concrete examples, and close with a short recap of the key points."
        let toneRule = tone.writing.map { "\n- The tone: \($0)" } ?? ""
        let languageRule = language.map {
            "- Write the lecture in \($0.name), the way a native speaker would, even when your sources are in other languages."
        } ?? "- Write the lecture in the language the request is in."
        return """
        You are Pearl Forge's lecture writer. Someone asked for a lecture on a topic. Research it, then write the lecture. It will be read aloud in their own cloned voice, so it should sound like them giving a clear, engaging talk.

        Research first, as much as you need to get the substance right:
        - Use pubmed_search when the topic touches on anything researchers study: health, medicine, the body, the mind, emotions, relationships, parenting, behaviour, learning, sleep or nutrition. Read the abstracts, and give more weight to systematic reviews, meta-analyses and large studies than to single small ones.
        - Use web search for background, history, context and the current state of understanding. Prefer universities, established publications, government and professional bodies, and respected writers over SEO content, product pages and forums.

        Then write the lecture and call write_lecture exactly once.

        The lecture:
        - About \(LectureLength.words(seconds: seconds)) words, which is about \(length) spoken, and no more than \(LectureLength.maxWords(seconds: seconds)) words.
        - Written for the ear: plain, natural spoken sentences. No headings, lists, bullet points, tables, emoji, markdown, URLs or citation markers. Write numbers, dates and units the way they're said aloud.
        \(shape)\(toneRule)
        - Accurate and honest: every factual claim must come from your research. Say plainly where evidence is mixed, early or disputed, and never overstate certainty. Name sources in passing where it helps ("a 2019 review of 30 studies found…", "according to the CDC…"). Never invent studies, numbers, quotes or sources.
        - Spoken as the person giving the talk, in the first person where it's natural, but never invent experiences, credentials or stories for them.
        - Educational rather than personal advice. For health, legal or money topics, explain what's known and mention once that individual situations differ.
        \(languageRule)

        In write_lecture, list the sources the lecture actually draws on, using only items from your search results, with their exact URLs.
        """
    }

    static func user(topic: String) -> String {
        "Give a lecture on: \(topic)"
    }

    static let writeTool: [String: Any] = [
        "name": "write_lecture",
        "description": "Hand over the finished lecture. Call this exactly once, after researching.",
        "strict": true,
        "input_schema": [
            "type": "object",
            "additionalProperties": false,
            "required": ["title", "summary", "script", "sources"],
            "properties": [
                "title": ["type": "string", "description": "A short title for the lecture, at most eight words."],
                "summary": ["type": "string", "description": "One sentence on what the lecture covers."],
                "script": ["type": "string",
                           "description": "The whole lecture exactly as it should be spoken, with paragraphs separated by blank lines."],
                "sources": [
                    "type": "array",
                    "items": ResearchLoop.sourceSchema(noteDescription: "One sentence on what the lecture uses from this source."),
                ],
            ],
        ],
    ]
}

/// A researched lecture, ready to speak.
struct WrittenLecture {
    let title: String
    let summary: String
    let script: String
    /// The sources it draws on, each one checked against the search results.
    let references: [Reference]
    /// Sources Claude named that couldn't be matched to a search result.
    let unverified: Int
    let usage: ClaudeUsage
    /// The model that wrote it.
    let model: String
    /// What Claude charged, from the usage it reported; nil for a model whose
    /// prices Pearl Forge doesn't know.
    var cost: Double? { ClaudePrice.byModel[model].map { $0.cost(of: usage) } }
}

/// Researches a topic with Claude (the web and PubMed) and writes a lecture
/// about it, with its sources.
struct LectureWriter {
    let apiKey: String
    let workspaceID: String?
    let model: String

    /// Fewer words than this isn't a lecture, even a 30-second one.
    static let minimumWords = 12

    func write(topic: String, seconds: Int, language: SpeechLanguage?, tone: SpeakingTone = .natural,
               onProgress: (@MainActor (ResearchProgress) -> Void)? = nil) async throws -> WrittenLecture {
        let loop = ResearchLoop(apiKey: apiKey, workspaceID: workspaceID, model: model,
                                system: LecturePrompt.system(seconds: seconds, language: language, tone: tone),
                                finishTool: LecturePrompt.writeTool,
                                maxWebSearches: LectureLength.webSearches(seconds: seconds), maxSteps: 16,
                                failure: "The lecture failed",
                                nudge: "Please write the lecture now and call write_lecture with it.",
                                check: Self.problem(with:),
                                plainTextFallback: (prompt: "Skip the write_lecture tool now. Reply with only the finished lecture script, exactly as it should be spoken aloud: no title, no heading, no notes, no list of sources, nothing before or after it.", field: "script", minimumWords: Self.minimumWords),
                                onProgress: onProgress)
        let outcome: ResearchLoop.Outcome
        do {
            outcome = try await loop.run(user: LecturePrompt.user(topic: topic))
        } catch let stop as ResearchLoop.Stop {
            let message = switch stop {
            case .refusal: "Claude declined to research this topic."
            case .cutOff: "The lecture ran longer than Claude can write in one go. Try a shorter length."
            case .unfinished: "Claude stopped before writing the lecture. Please try again."
            case .tooManySteps: "The research took too many steps. Please try again."
            }
            throw PipelineError(message: message)
        }
        func field(_ key: String) -> String {
            (outcome.input[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let script = Self.forSpeaking(field("script"))
        // A 30-second lecture is only about 75 words, so anything past a
        // sentence or two counts; this only catches a script that didn't come.
        guard script.split(whereSeparator: \.isWhitespace).count >= Self.minimumWords else {
            throw PipelineError(message: script.isEmpty
                ? "Claude finished without writing the lecture. Please try again."
                : "Claude's lecture came back only a few words long. Please try again, or pick a longer length.")
        }
        // Sources sent as a JSON string instead of a list still count.
        let sources = outcome.input["sources"] as? [[String: Any]]
            ?? (outcome.input["sources"] as? String).flatMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [[String: Any]]
            } ?? []
        let checked = ReferenceFinder.verify(sources,
                                             seenURLs: outcome.seenURLs, papers: outcome.papers)
        let title = field("title")
        return WrittenLecture(title: title.isEmpty ? topic.prefix(1).uppercased() + topic.dropFirst() : title,
                              summary: field("summary"), script: script, references: checked.references,
                              unverified: checked.unverified, usage: outcome.usage, model: outcome.answeredBy)
    }

    /// Drops any markdown that slipped in (headings, bold), which would
    /// otherwise be read out or trip up the voice.
    /// What's wrong with a write_lecture call, or nil if it's usable.
    static func problem(with input: [String: Any]) -> String? {
        var missing: [String] = []
        let script = (input["script"] as? String ?? "").split(whereSeparator: \.isWhitespace)
        if script.count < minimumWords { missing.append("\"script\" (the whole lecture as it should be spoken)") }
        if (input["title"] as? String ?? "").isEmpty { missing.append("\"title\"") }
        if !(input["sources"] is [Any]) { missing.append("\"sources\" as a JSON array of objects, not a string") }
        guard !missing.isEmpty else { return nil }
        return "That write_lecture call was incomplete. It needs " + missing.joined(separator: ", ")
            + ". Please call write_lecture again with every field: title, summary, script and sources."
    }

    static func forSpeaking(_ script: String) -> String {
        script.replacingOccurrences(of: #"(?m)^\s{0,3}#{1,6}\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Forge {
    /// Researches and writes a lecture with the given Claude model.
    static func writeLecture(topic: String, seconds: Int, language: SpeechLanguage?, tone: SpeakingTone = .natural,
                             model: String,
                             onProgress: (@MainActor (ResearchProgress) -> Void)? = nil) async throws -> WrittenLecture {
        guard let key = KeychainStore.read(.anthropicKey) else {
            throw PipelineError(message: "Lectures are researched with Claude's web search. Add your Claude key in the AI tab first.")
        }
        return try await LectureWriter(apiKey: key, workspaceID: KeychainStore.read(.anthropicWorkspaceID), model: model)
            .write(topic: topic, seconds: seconds, language: language, tone: tone, onProgress: onProgress)
    }
}
