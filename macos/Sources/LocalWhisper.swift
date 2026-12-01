import CryptoKit
import Foundation

/// A failure to show the user as is.
struct WhisperError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The one model VoiceBar uses: Whisper Large V3 in whisper.cpp's ggml format,
/// kept in Application Support so rebuilding the app does not need a new download.
enum LocalModel {
    static let name = "Whisper Large V3"
    static let fileName = "ggml-large-v3.bin"
    static let source = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin"
    /// SHA-256 and size published by Hugging Face for that file.
    static let sha256 = "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2"
    static let size = 3_095_033_483

    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VoiceBar/Models/\(fileName)")

    /// A file of the right size; the checksum is verified when one is imported.
    static func isInstalled(at file: URL = url) -> Bool {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Copies a user-chosen file into place (an APFS clone on the same volume, so
    /// no extra space) once the copy matches the published checksum.
    static func importFile(_ source: URL) throws {
        guard isInstalled(at: source) else {
            throw WhisperError("\(source.lastPathComponent) is not \(fileName) (wrong size)")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The copy itself is verified and then swapped in, so the installed bytes are the
        // checked ones and a failed copy never leaves a partial model.
        let partial = url.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).part")
        defer { try? fm.removeItem(at: partial) }
        try fm.copyItem(at: source, to: partial)
        guard try sha256(of: partial) == sha256 else {
            throw WhisperError("\(source.lastPathComponent) does not match the published checksum")
        }
        if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: partial) }
        else { try fm.moveItem(at: partial, to: url) }
    }
}

/// Transcribes 16 kHz mono audio with whisper.cpp on the Mac (Metal GPU).
/// The model (about 3.5 GB of memory) is loaded by the first transcription and
/// kept for later ones until `release()`.
final class LocalWhisper: @unchecked Sendable {
    static let shared = LocalWhisper()

    /// whisper.cpp is not thread-safe per context; every call runs here, in order.
    private let queue = DispatchQueue(label: "com.rstiskalek.voicebar.whisper", qos: .userInitiated)
    private var context: OpaquePointer?
    private var shutDown = false

    init() {
        // Silences whisper.cpp's console logging; errors surface as return values.
        whisper_log_set({ _, _, _ in }, nil)
    }

    /// Loads the weights if they are not loaded yet; returns the seconds it took (0 when reused).
    func load() async throws -> Double {
        try await run { [self] in try loadLocked() }
    }

    /// Frees the model's memory; the next transcription loads it again.
    func release() async {
        _ = try? await run { [self] in freeLocked() }
    }

    /// Frees the model for good. Must run before the process exits: ggml aborts
    /// if the Metal device is torn down while a context still holds its buffers.
    func shutdown() {
        queue.sync {
            freeLocked()
            shutDown = true  // work queued after this must not load the model again
        }
    }

    private func freeLocked() {
        if let context { whisper_free(context) }
        context = nil
    }

    func transcribe(pcm16: Data, language: String, prompt: String) async throws -> String {
        // whisper.cpp decodes the previous clip's spectrogram again when given no samples.
        guard pcm16.count >= 2 * 1600 else { throw WhisperError("recording too short") }
        let samples = pcm16.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32768 }
        }
        return try await run { [self] in
            _ = try loadLocked()
            return try decode(samples, language: language, prompt: prompt)
        }
    }

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private func loadLocked() throws -> Double {
        if context != nil { return 0 }
        if shutDown { throw WhisperError("VoiceBar is quitting") }
        guard LocalModel.isInstalled() else { throw WhisperError("\(LocalModel.name) weights missing") }
        let start = Date()
        var params = whisper_context_default_params()
        params.use_gpu = true
        params.flash_attn = true
        guard let ctx = whisper_init_from_file_with_params(LocalModel.url.path, params) else {
            throw WhisperError("Could not load \(LocalModel.fileName)")
        }
        context = ctx
        return Date().timeIntervalSince(start)
    }

    private func decode(_ samples: [Float], language: String, prompt: String) throws -> String {
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        params.no_context = true  // each dictation stands alone
        // Timestamps let whisper.cpp resume each 30 s window where the speech it decoded
        // ended; without them it jumps a whole window, so words after a hallucinated
        // "Thanks for watching!" are lost. Only the segment text is read either way.
        params.no_timestamps = false
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.suppress_nst = true
        params.temperature = 0
        params.detect_language = false  // an empty language means "detect", via language = nil
        // One decoder for the temperature fallback too. With more, whisper.cpp grows its
        // KV cache mid-decode, and if that allocation fails it frees the state but keeps
        // a dangling pointer to it (v1.9.6, whisper.cpp:7343); it also needs 7x the memory.
        params.greedy.best_of = 1

        if !language.isEmpty, whisper_lang_id(language) < 0 {
            throw WhisperError("Whisper does not know the language “\(language)”")
        }
        let status = language.withCString { lang in
            prompt.withCString { hint in
                params.language = language.isEmpty ? nil : lang
                params.initial_prompt = prompt.isEmpty ? nil : hint
                return samples.withUnsafeBufferPointer {
                    whisper_full(context, params, $0.baseAddress, Int32($0.count))
                }
            }
        }
        guard status == 0 else { throw WhisperError("whisper.cpp failed (\(status))") }
        return (0..<whisper_full_n_segments(context))
            .compactMap { whisper_full_get_segment_text(context, $0).map { String(cString: $0) } }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
