import Foundation

/// Whisper transcription on Groq, used first when a key is set; VoiceBar falls
/// back to the local model when Groq refuses (rate limit) or cannot be reached.
struct Groq {
    let apiKey: String
    let model: String
    let language: String
    let prompt: String

    struct Failure: LocalizedError {
        let status: Int
        let body: String
        /// For a rate limit: how long Groq asked to wait before the next request.
        let retryAfter: TimeInterval?
        var errorDescription: String? { "Groq HTTP \(status): \(body.prefix(200))" }
    }

    func transcribe(wav: Data) async throws -> String {
        let boundary = "voicebar-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        field("response_format", "text")
        field("temperature", "0")
        if !language.isEmpty { field("language", language) }
        if !prompt.isEmpty { field("prompt", prompt) }
        body.append(Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n"
            + "Content-Type: audio/wav\r\n\r\n").utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.upload(for: request, from: body)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure(status: http.statusCode, body: String(decoding: data, as: UTF8.self),
                          retryAfter: Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After")))
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whisper models Groq currently serves, for the Settings picker.
    static func whisperModels(key: String) async throws -> [String] {
        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/models")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Catalogue.self, from: data).whisperIDs
    }

    struct Catalogue: Decodable {
        struct Model: Decodable {
            let id: String
            let active: Bool?
        }
        let data: [Model]

        var whisperIDs: [String] {
            data.filter {
                $0.active != false && $0.id.split(separator: "/").last?.hasPrefix("whisper-") == true
            }.map(\.id).sorted()
        }
    }

    /// Seconds from a Retry-After header (Groq sends seconds, possibly fractional).
    static func retryAfter(_ header: String?) -> TimeInterval? {
        guard let header, let seconds = TimeInterval(header.trimmingCharacters(in: .whitespaces)),
              seconds >= 0 else { return nil }
        return seconds
    }
}
