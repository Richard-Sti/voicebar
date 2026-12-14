import Cocoa

/// Each request has a private mailbox. Only the focused, paired VS Code window
/// acknowledges it, before the transcript is available.
@MainActor
final class VoiceEdit {
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/VoiceBar/Edits")
    let folder = root.appendingPathComponent(UUID().uuidString)
    private var sent = false

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }

    func close() {
        if !sent { try? FileManager.default.removeItem(at: folder) }
    }

    func ready() async -> Bool {
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("ready").path) {
                return true
            }
            if Task.isCancelled || !FileManager.default.fileExists(atPath: folder.path) { return false }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    func submit(_ instruction: String) throws {
        try instruction.write(to: folder.appendingPathComponent("instruction"), atomically: true, encoding: .utf8)
        sent = true
    }
}
