// Self-check for the parts of VoiceBar that run without a GUI.
// Run: ./check.sh [--indicator] [--mic] [--model] [--groq]
//   --indicator checks the floating dot in a logged-in graphical session
//   --mic      records 1.5 s through the Recorder and checks the pre-roll
//   --model    transcribes speech from `say` with the local Large V3 weights, twice
//   --groq     transcribes speech from `say` on Groq, with the key in config.toml
import AVFoundation
import Cocoa

let known: Set = ["--indicator", "--mic", "--model", "--groq"]
if let unknown = CommandLine.arguments.dropFirst().first(where: { !known.contains($0) }) {
    fatalError("unknown option \(unknown)")
}

// Config parsing on a sample with every construct the reader supports.
let sample = """
    # comment
    [transcription]
    backend = "groq"   # trailing comment
    api_key = "k#ey"
    prompt = 'raw \\n string'

    [hotkey]
    key = "j"
    modifiers = ["cmd", "shift"]
    """
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("voicebar-check.toml")
try sample.write(to: tmp, atomically: true, encoding: .utf8)
let cfg = Config.load(from: tmp)
assert(cfg.string("transcription", "backend") == "groq")
assert(cfg.string("transcription", "api_key") == "k#ey", "# inside a string is not a comment")
assert(cfg.string("transcription", "prompt") == "raw \\n string", "literal strings keep backslashes")
assert(cfg.strings("hotkey", "modifiers") == ["cmd", "shift"])

// Hotkeys built from the config map to the right key code and label.
let hk = Hotkey(key: "j", modifiers: ["cmd", "shift"])!
assert(hk.keyCode == 38 && hk.label == "⇧⌘J")
assert(Hotkey(key: "space", modifiers: ["ctrl", "cmd", "shift"])!.label == "⌃⇧⌘Space")
assert(Hotkey(key: "nonsense", modifiers: ["cmd"]) == nil)

// WAV header for 1 s of 16 kHz mono 16-bit audio.
let pcm = Data(count: 2 * Recorder.sampleRate)
let wav = wavData(pcm)
assert(wav.count == 44 + pcm.count)
assert(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
assert(wav[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == 16000)
assert(peakLevel(pcm) == 0)
var loud = pcm
loud.replaceSubrange(100..<102, with: withUnsafeBytes(of: Int16(-1200).littleEndian) { Data($0) })
assert(peakLevel(loud) == 1200)
// Whisper's stock phrases are dropped only when they are the whole transcript.
assert(isLikelyHallucination("Thank you."))
assert(isLikelyHallucination("  Thanks for watching!  "))
assert(isLikelyHallucination(""))
assert(!isLikelyHallucination("Thank you for the referee report."))
assert(!isLikelyHallucination("The UKIDSS deficit is shallower."))
// Subtitle outros are cut wherever they fall; a closing "Thanks." is kept.
assert(strippingOutros("Increase the spacing. Thanks for watching!") == ("Increase the spacing.", true))
assert(strippingOutros("What are these values? Thank you for watching. Please subscribe.")
    == ("What are these values?", true))
assert(strippingOutros("Fix slide 3. Thanks for watching! Then slide 4.") == ("Fix slide 3. Then slide 4.", true))
assert(strippingOutros("Send it on Friday. Thanks.") == ("Send it on Friday. Thanks.", false))
assert(strippingOutros("Thanks for watching!") == ("", true))
assert(strippingOutros("We are thanks for watching closely") == ("We are thanks for watching closely", false))
assert(strippingOutros("Version 2.5 is out.") == ("Version 2.5 is out.", false))
// An outro glued onto the last sentence by a comma, dash or capital is cut too.
assert(strippingOutros("Symbols should have definitions, Thank you for watching!")
    == ("Symbols should have definitions.", true))
assert(strippingOutros("Check the plots — thanks for watching.") == ("Check the plots.", true))
assert(strippingOutros("Fix the DPI Thank you for watching!") == ("Fix the DPI.", true))
assert(strippingOutros("First point, thanks for watching! Second point.")
    == ("First point. Second point.", true))
assert(strippingOutros("I kept thanks for watching in the script") ==
    ("I kept thanks for watching in the script", false))
assert(strippingOutros("Okay, thank you.") == ("Okay, thank you.", false))
// A closing thanks after other speech is flagged for a second transcription.
assert(withoutClosingThanks("Why would I care about it? Thank you.") == "Why would I care about it?")
assert(withoutClosingThanks("Send it on Friday. Thanks!") == "Send it on Friday.")
assert(withoutClosingThanks("Version 2.5 is out. Thank you very much.") == "Version 2.5 is out.")
assert(withoutClosingThanks("Thank you.") == nil)
assert(withoutClosingThanks("Okay, thank you.") == nil)
assert(withoutClosingThanks("Say thank you. Then go.") == nil)
assert(withoutClosingThanks("Thank you for the referee report.") == nil)

// Silence trimming keeps the speech plus padding and leaves all-quiet audio alone.
func tone(_ seconds: Double, _ level: Int16) -> Data {
    Data(repeating: 0, count: 0) + (0..<Int(seconds * 16000)).flatMap { i in
        withUnsafeBytes(of: (i % 2 == 0 ? level : -level).littleEndian) { Array($0) }
    }
}
let padded = tone(2, 10) + tone(1, 3000) + tone(3, 10)
let trimmed = trimmingSilence(padded, threshold: 500)
assert(abs(Double(trimmed.count) / 32000 - 1.6) < 0.05, "trimmed to \(Double(trimmed.count) / 32000) s")
assert(trimmingSilence(tone(1, 10), threshold: 500) == tone(1, 10))
// A 10 s break to think mid-dictation shrinks to 0.8 s: 0.3 + 1 + 0.8 + 1 + 0.3 s.
let paused = tone(2, 10) + tone(1, 3000) + tone(10, 10) + tone(1, 3000) + tone(3, 10)
let tightened = trimmingSilence(paused, threshold: 500)
assert(abs(Double(tightened.count) / 32000 - 3.4) < 0.05, "tightened to \(Double(tightened.count) / 32000) s")
// A short pause between words is left as it is.
let shortPause = tone(1, 3000) + tone(0.5, 10) + tone(1, 3000)
assert(trimmingSilence(shortPause, threshold: 500) == shortPause)
assert(trimmingSilence((Data([0, 0]) + padded).dropFirst(2), threshold: 500) == trimmed)

// Empty insertion lands where typing should begin, including Unicode suffixes.
assert(emptyWrapper("\\rs{...}") == ("\\rs{}", 1))
assert(emptyWrapper("\\rs{…}") == ("\\rs{}", 1))
assert(emptyWrapper("[...] and ...") == ("[] and ...", 9))
assert(emptyWrapper("...👩‍💻") == ("👩‍💻", 1))
assert(emptyWrapper("> ") == ("> ", 0))
assert(emptyWrapper("") == ("", 0))

// The wrap template puts the dictation in place of its placeholder.
assert(wrap("fix this", in: "\\rs{...}") == "\\rs{fix this}")
assert(wrap("fix this", in: "\\rs{…}") == "\\rs{fix this}")
assert(wrap("a", in: "[...] and ...") == "[a] and ...")
assert(wrap("a", in: "> ") == "> a")
assert(wrap("a", in: "") == "a")

print("offline checks passed")

if CommandLine.arguments.contains("--indicator") {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let indicator = RecordingIndicator()
        indicator.show(.systemRed, reposition: true)
        guard let panel = app.windows.first(where: { $0 is NSPanel }) else {
            fatalError("recording indicator has no panel")
        }
        assert(!panel.hidesOnDeactivate, "dictation must remain visible in other apps")
        assert(panel.isVisible)
        indicator.show(.systemOrange, reposition: false)
        assert(panel.isVisible)
        indicator.hide()
        assert(!panel.isVisible)
        indicator.show(.systemRed, reposition: true)
        assert(panel.isVisible, "the next recording must show the panel again")
        indicator.hide()
        print("indicator checks passed")
    }
}

// Records 1.5 s through the app's Recorder; a room is never digitally silent,
// so a zero peak means the capture is broken.
if CommandLine.arguments.contains("--mic") {
    let recorder = Recorder()
    let t0 = Date()
    try recorder.start()
    let startup = Date().timeIntervalSince(t0)
    Thread.sleep(forTimeInterval: 1.5)
    let pcm = recorder.stop()
    print(String(format: "mic check: start took %.2f s, peak %d", startup, peakLevel(pcm)))
    if peakLevel(pcm) == 0 { print("mic check FAILED: silent capture"); exit(1) }

    // A ready microphone prepends the 0.4 s before start() to the recording.
    let warm = Recorder()
    warm.setWarm(true)
    Thread.sleep(forTimeInterval: 1)
    try warm.start()
    Thread.sleep(forTimeInterval: 0.5)
    let seconds = Double(warm.stop().count) / 32000
    warm.setWarm(false)
    print(String(format: "mic check (kept ready): 0.5 s recording holds %.2f s", seconds))
    if seconds < 0.8 { print("mic check FAILED: no pre-roll"); exit(1) }
}

// A file of the wrong size is refused before hashing; the hash itself is SHA-256.
let notModel = FileManager.default.temporaryDirectory.appendingPathComponent("voicebar-not-model.bin")
try Data("abc".utf8).write(to: notModel)
assert(!LocalModel.isInstalled(at: notModel))
let abcHash = try LocalModel.sha256(of: notModel)
assert(abcHash == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
do { try LocalModel.importFile(notModel); fatalError("imported a file that is not the model") } catch {}
print("model file checks passed")

// Failed recordings queue up instead of overwriting each other; retries take the oldest.
let savedDir = FileManager.default.temporaryDirectory.appendingPathComponent("voicebar-saved-\(UUID().uuidString)")
let queue = SavedRecordings(directory: savedDir)
let first = wavData(Data(repeating: 1, count: 3200)), second = wavData(Data(repeating: 2, count: 3200))
try queue.save(first, action: .submit, at: Date(timeIntervalSince1970: 1_000))
try queue.save(second, action: .record, at: Date(timeIntervalSince1970: 2_000))
assert(queue.all().map(\.action) == [.submit, .record], "oldest first, each with its own action")
assert(SavedRecordings.pcm(of: queue.all()[0].file) == first.dropFirst(44))
try Data(count: 45).write(to: savedDir.appendingPathComponent("0-x-a0.wav"))
assert(SavedRecordings.pcm(of: savedDir.appendingPathComponent("0-x-a0.wav")) == nil, "truncated file rejected")
try FileManager.default.removeItem(at: savedDir)
print("saved recording checks passed")

let catalogueJSON = #"{"data":[{"id":"org/whisper-future"},{"id":"chat"},{"id":"whisper-old","active":false}]}"#
let catalogue = try JSONDecoder().decode(Groq.Catalogue.self, from: Data(catalogueJSON.utf8))
assert(catalogue.whisperIDs == ["org/whisper-future"])
// The 24-hour counter splits services, sums Groq audio and forgets older dictations.
let t0 = Date(timeIntervalSince1970: 1_000_000)
var usage = UsageLog()
usage.record(groq: true, seconds: 30, at: t0)
usage.record(groq: true, seconds: 90, at: t0.addingTimeInterval(3600))
usage.record(groq: false, seconds: 10, at: t0.addingTimeInterval(7200))
assert(usage.summary(now: t0.addingTimeInterval(7200)) == "Last 24 h: 2 via Groq (2.0 min audio) · 1 on this Mac")
assert(usage.summary(now: t0.addingTimeInterval(25 * 3600)) == "Last 24 h: 1 via Groq (1.5 min audio) · 1 on this Mac")
usage.record(groq: false, seconds: 5, at: t0.addingTimeInterval(24.5 * 3600))
assert(usage.entries.count == 3, "only the entry older than 24 h is dropped")

assert(Groq.retryAfter("7.5") == 7.5 && Groq.retryAfter(" 60 ") == 60)
assert(Groq.retryAfter(nil) == nil && Groq.retryAfter("Wed, 21 Oct 2026 07:28:00 GMT") == nil)

/// Speech synthesised by `say` as 16 kHz mono 16-bit PCM, the Recorder's format.
func spoken(_ text: String) throws -> Data {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("voicebar-say.wav")
    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-o", file.path, "--file-format=WAVE", "--data-format=LEI16@16000", text]
    try say.run()
    say.waitUntilExit()
    let audio = try AVAudioFile(forReading: file, commonFormat: .pcmFormatInt16, interleaved: true)
    let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length))!
    try audio.read(into: buffer)
    return Data(bytes: buffer.int16ChannelData![0], count: Int(buffer.frameLength) * 2)
}

if CommandLine.arguments.contains("--model") {
    guard LocalModel.isInstalled() else { fatalError("no weights at \(LocalModel.url.path)") }
    let engine = LocalWhisper()
    var failure: String?
    let done = DispatchSemaphore(value: 0)
    Task {
        do {
            let loaded = try await engine.load()
            print(String(format: "model check: loaded in %.1f s", loaded))
            for sentence in ["The quick brown fox jumps over the lazy dog.", "Send the referee report on Friday."] {
                let start = Date()
                let text = try await engine.transcribe(pcm16: try spoken(sentence), language: "en", prompt: "")
                let words = { (s: String) in s.lowercased().filter { $0.isLetter || $0 == " " } }
                print(String(format: "model check: %.2f s -> \"%@\"", Date().timeIntervalSince(start), text))
                if words(text) != words(sentence) { failure = "wrong transcript"; break }
            }
            if failure == nil, try await engine.load() != 0 { failure = "the second clip reloaded the model" }
        } catch {
            failure = error.localizedDescription
        }
        done.signal()
    }
    done.wait()
    engine.shutdown()  // before exit, or ggml aborts and hides the result
    if let failure { print("model check FAILED: \(failure)"); exit(1) }
    print("model checks passed")
}

if CommandLine.arguments.contains("--groq") {
    guard let key = Config.load().string("transcription", "api_key") else { fatalError("no api_key in config.toml") }
    let sentence = "Send the referee report on Friday."
    let wav = wavData(try spoken(sentence))
    let done = DispatchSemaphore(value: 0)
    Task {
        do {
            let text = try await Groq(apiKey: key, model: "whisper-large-v3-turbo", language: "en", prompt: "").transcribe(wav: wav)
            print("groq check: \"\(text)\"")
        } catch {
            print("groq check FAILED: \(error.localizedDescription)")
            exit(1)
        }
        done.signal()
    }
    done.wait()
}
