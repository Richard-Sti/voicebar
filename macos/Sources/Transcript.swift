import Foundation

/// Phrases Whisper produces from music, noise or silence (it was trained on
/// subtitled video). A transcript consisting only of one is dropped.
private let whisperStockPhrases: Set<String> = [
    "you", "thank you", "thanks", "thank you very much", "thank you so much",
    "thanks for watching", "thank you for watching", "thank you so much for watching",
    "please subscribe", "bye", "subtitles by the amaraorg community",
]

/// The subset nobody ends a real dictation with, so they are cut from its end too.
private let whisperOutroPhrases: Set<String> = [
    "thanks for watching", "thank you for watching", "thank you so much for watching",
    "thanks for watching and see you next time", "please subscribe", "like and subscribe",
    "please like and subscribe", "subtitles by the amaraorg community",
]

private func normalise(_ text: some StringProtocol) -> String {
    text.lowercased()
        .filter { $0.isLetter || $0 == " " }
        .split(separator: " ").joined(separator: " ")
}

func isLikelyHallucination(_ transcript: String) -> Bool {
    let normalised = normalise(transcript)
    return normalised.isEmpty || whisperStockPhrases.contains(normalised)
}

/// The transcript without the subtitle outros Whisper sometimes produces from a
/// quiet stretch ("… values. Thanks for watching!"), wherever they fall, and
/// whether any were cut.
func strippingOutros(_ transcript: String) -> (text: String, stripped: Bool) {
    // Sentences end at ".", "!" or "?" followed by a space or the end.
    var sentences: [Substring] = []
    var start = transcript.startIndex
    for i in transcript.indices where ".!?".contains(transcript[i]) {
        let next = transcript.index(after: i)
        if next == transcript.endIndex || transcript[next].isWhitespace {
            sentences.append(transcript[start..<next])
            start = next
        }
    }
    sentences.append(transcript[start...])
    let kept = sentences.filter { !whisperOutroPhrases.contains(normalise($0)) }
    let text = kept.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }.joined(separator: " ")
    return (text, kept.count < sentences.count)
}

/// `text` in place of the template's "..." (or "…"), or after the template if it has neither.
func wrap(_ text: String, in template: String) -> String {
    guard let r = template.range(of: "...") ?? template.range(of: "…") else { return template + text }
    return template.replacingCharacters(in: r, with: text)
}

/// Empty wrapper and the number of Left presses to reach its placeholder.
func emptyWrapper(_ template: String) -> (text: String, left: Int) {
    guard let r = template.range(of: "...") ?? template.range(of: "…") else {
        return (template, 0)
    }
    return (wrap("", in: template), template[r.upperBound...].count)
}

/// Dictations transcribed in the last 24 hours, per service, so the menu can
/// show how close Groq's daily limits (requests and audio seconds) are.
struct UsageLog {
    struct Entry: Codable, Equatable {
        let date: Date
        let groq: Bool
        let seconds: Double
    }
    private(set) var entries: [Entry] = []

    mutating func record(groq: Bool, seconds: Double, at date: Date = Date()) {
        entries.append(Entry(date: date, groq: groq, seconds: seconds))
        prune(now: date)
    }

    mutating func prune(now: Date = Date()) {
        entries.removeAll { now.timeIntervalSince($0.date) > 24 * 3600 }
    }

    /// e.g. "Last 24 h: 12 via Groq (4.1 min audio) · 3 on this Mac"
    func summary(now: Date = Date()) -> String {
        let recent = entries.filter { now.timeIntervalSince($0.date) <= 24 * 3600 }
        let groq = recent.filter(\.groq)
        let minutes = groq.reduce(0) { $0 + $1.seconds } / 60
        return String(format: "Last 24 h: %d via Groq (%.1f min audio) · %d on this Mac",
                      groq.count, minutes, recent.count - groq.count)
    }

    static func load(from defaults: UserDefaults = .standard) -> UsageLog {
        var log = UsageLog()
        if let data = defaults.data(forKey: "usageLog"),
           let entries = try? JSONDecoder().decode([Entry].self, from: data) {
            log.entries = entries
        }
        log.prune()
        return log
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(entries), forKey: "usageLog")
    }
}
