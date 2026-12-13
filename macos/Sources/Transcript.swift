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
    var stripped = false
    let kept = sentences.compactMap { sentence -> String? in
        if whisperOutroPhrases.contains(normalise(sentence)) { stripped = true; return nil }
        if let head = headBeforeAttachedOutro(sentence) { stripped = true; return head }
        return String(sentence)
    }
    let text = kept.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }.joined(separator: " ")
    return (text, stripped)
}

/// Closings Whisper also tacks onto real dictations from the quiet at their end.
private let whisperClosingPhrases: Set<String> = [
    "thank you", "thanks", "thank you very much", "thank you so much", "thanks a lot",
]

/// The transcript without a closing "Thank you." that follows other speech, or nil
/// when it has none. Whisper sometimes adds one ("… arithmetic intensity? Thank
/// you."), but people say it too, so the caller decides by transcribing again.
func withoutClosingThanks(_ transcript: String) -> String? {
    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    var end = trimmed.endIndex
    // Skip the closing's own punctuation, then find where the sentence before it ends.
    while end > trimmed.startIndex, ".!?".contains(trimmed[trimmed.index(before: end)]) {
        end = trimmed.index(before: end)
    }
    guard let stop = trimmed[..<end].lastIndex(where: { ".!?".contains($0) }) else { return nil }
    let head = trimmed[...stop], tail = trimmed[trimmed.index(after: stop)...]
    guard tail.first?.isWhitespace == true, whisperClosingPhrases.contains(normalise(tail)),
          !normalise(head).isEmpty else { return nil }
    return String(head)
}

/// For a sentence that ends in an outro Whisper tacked on ("… definitions, Thank
/// you for watching!"), the part before it, closed with a full stop. The outro must
/// follow a comma, semicolon, colon or dash, or start with a capital mid-sentence,
/// so ordinary phrasing ("we are thanks for watching closely") is left alone.
private func headBeforeAttachedOutro(_ sentence: Substring) -> String? {
    let words = sentence.split(whereSeparator: \.isWhitespace)
    guard words.count >= 2 else { return nil }
    let separators = ",;:-–—"
    for k in 1..<words.count {
        let tail = words[(words.count - k)...].joined(separator: " ")
        guard whisperOutroPhrases.contains(normalise(tail)) else { continue }
        var head = Array(words[..<(words.count - k)])
        let attached = head.last.map { separators.contains($0.last!) } == true
            || words[words.count - k].first?.isUppercase == true
        guard attached else { return nil }
        while let last = head.last, last.allSatisfy({ separators.contains($0) }) { head.removeLast() }
        guard !head.isEmpty else { return "" }
        var text = head.joined(separator: " ")
        while let c = text.last, separators.contains(c) { text.removeLast() }
        if let c = text.last, !".!?".contains(c) { text.append(".") }
        return text
    }
    return nil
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
