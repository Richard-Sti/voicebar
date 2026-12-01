import Foundation

/// Phrases Whisper produces from music, noise or silence (it was trained on
/// subtitled video). A transcript consisting only of one is dropped.
private let whisperStockPhrases: Set<String> = [
    "you", "thank you", "thanks", "thank you very much", "thank you so much",
    "thanks for watching", "thank you for watching", "thank you so much for watching",
    "please subscribe", "bye", "subtitles by the amaraorg community",
]

func isLikelyHallucination(_ transcript: String) -> Bool {
    let normalised = transcript.lowercased()
        .filter { $0.isLetter || $0 == " " }
        .split(separator: " ").joined(separator: " ")
    return normalised.isEmpty || whisperStockPhrases.contains(normalised)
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
