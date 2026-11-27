import Foundation

/// A cheap runtime invalidation check, captured ONLY after a model loads.
/// Usability is established by the real loader; file existence/progress alone
/// never establishes readiness. No idle watcher, timer, or weight re-hashing.
struct LocalModelInventory: Sendable {
    struct Entry: Sendable, Equatable {
        let path: String
        let target: String
        let size: UInt64
        let modified: Date
    }
    let entries: [Entry]

    init(directory: URL) throws {
        let fm = FileManager.default
        guard let iterator = fm.enumerator(at: directory, includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles) else { throw ModelReadinessError.missingLocalModel(directory.lastPathComponent) }
        var result: [Entry] = []
        for case let url as URL in iterator {
            if let entry = Self.entry(url) { result.append(entry) }
        }
        guard !result.isEmpty else { throw ModelReadinessError.missingLocalModel(directory.lastPathComponent) }
        entries = result
    }
    var isCurrent: Bool { entries.allSatisfy { Self.entry(URL(fileURLWithPath: $0.path)) == $0 } }
    private static func entry(_ url: URL) -> Entry? {
        let target = url.resolvingSymlinksInPath()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: target.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return Entry(path: url.path, target: target.path, size: size.uint64Value, modified: modified)
    }
}
