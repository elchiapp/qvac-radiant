import Foundation

/// Non-Timeline dictation stays outside the library and outside iCloud. Failed
/// audio/transcripts remain recoverable. Only a delivered session is removed.
enum DictationOutbox {
    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.elchiapp.dropsift/DictationOutbox", isDirectory: true)
    }

    static func contains(_ directory: URL, root: URL = root) -> Bool {
        directory.standardizedFileURL.deletingLastPathComponent().path == root.standardizedFileURL.path
    }

    static func removeDelivered(_ directory: URL, root: URL = root) throws {
        guard contains(directory, root: root),
              directory.lastPathComponent.contains("-dictation-"),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent(".dictation").path) else { return }
        try FileManager.default.removeItem(at: directory)
    }
}
