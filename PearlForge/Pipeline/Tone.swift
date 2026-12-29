import Foundation

/// How a pearl is delivered: how a lecture is written, and how your voice
/// speaks it. Natural leaves your ElevenLabs voice exactly as you set it up;
/// the others nudge its expressiveness, emphasis and pace.
enum SpeakingTone: String, CaseIterable, Identifiable, Codable {
    case natural, warm, enthusiastic, calm, serious, funny, dramatic

    var id: String { rawValue }

    var name: String {
        switch self {
        case .natural: return "Natural"
        case .warm: return "Warm"
        case .enthusiastic: return "Enthusiastic"
        case .calm: return "Calm"
        case .serious: return "Serious"
        case .funny: return "Funny"
        case .dramatic: return "Dramatic"
        }
    }

    /// For the lecture writer: how the talk should sound on the page.
    var writing: String? {
        switch self {
        case .natural:
            return nil
        case .warm:
            return "Warm and personal, like talking to a friend: gentle, encouraging, with the odd aside to the listener."
        case .enthusiastic:
            return "Enthusiastic and energetic: let the excitement show, with lively phrasing, short punchy sentences and the occasional exclamation."
        case .calm:
            return "Calm and unhurried, like a soothing documentary narrator: measured sentences, gentle transitions, nothing breathless."
        case .serious:
            return "Serious and authoritative, like a careful news report: precise, restrained, no jokes or exclamations."
        case .funny:
            return "Light and funny: playful wording, wry asides and a joke or two where they fit, while every fact stays accurate."
        case .dramatic:
            return "Dramatic, like a storyteller building suspense: vivid language, rising tension, well-placed pauses (written as short sentences or an ellipsis) and a strong finish."
        }
    }

    /// How your voice changes, given its own saved settings: stability (lower
    /// is more expressive), style (how strongly it leans into the delivery)
    /// and speed (1 is normal). Nil keeps the voice as it is.
    var voice: (stability: Double, style: Double, speed: Double)? {
        switch self {
        case .natural: return nil
        case .warm: return (0.45, 0.25, 0.97)
        case .enthusiastic: return (0.30, 0.50, 1.07)
        case .calm: return (0.75, 0.00, 0.92)
        case .serious: return (0.70, 0.10, 0.97)
        case .funny: return (0.35, 0.45, 1.03)
        case .dramatic: return (0.25, 0.65, 0.95)
        }
    }

    /// The tone a request describes ("a funny lecture", "an exciting one").
    static func described(in text: String) -> SpeakingTone? {
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
        let cues: [(SpeakingTone, Set<String>)] = [
            (.funny, ["funny", "humorous", "hilarious", "comedic", "witty", "silly", "lighthearted"]),
            (.enthusiastic, ["enthusiastic", "excited", "exciting", "energetic", "upbeat", "hype", "hyped", "passionate"]),
            (.dramatic, ["dramatic", "epic", "suspenseful", "spooky", "theatrical"]),
            (.calm, ["calm", "soothing", "relaxing", "gentle", "peaceful", "quiet"]),
            (.serious, ["serious", "formal", "authoritative", "professional", "sober"]),
            (.warm, ["warm", "friendly", "cozy", "kind", "personal"]),
        ]
        return cues.first { !$0.1.isDisjoint(with: words) }?.0
    }

    init(saved: String?) {
        self = saved.flatMap(SpeakingTone.init(rawValue:)) ?? .natural
    }
}
