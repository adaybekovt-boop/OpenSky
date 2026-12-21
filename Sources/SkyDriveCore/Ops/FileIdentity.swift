import Foundation

/// Which file it is, not only where it is: the volume and the file number. A file that was moved away and replaced by another
/// one with the same name has a different identity, so a «да» given for the first one never moves the second to the Trash.
struct FileIdentity: Equatable, Sendable {
    let volume: Int
    let fileNumber: UInt64

    static func of(_ url: URL) -> FileIdentity? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let volume = (attributes[.systemNumber] as? NSNumber)?.intValue else { return nil }
        return FileIdentity(volume: volume, fileNumber: number)
    }
}

/// The file a «в Корзину по имени» question was asked about. The step that follows the answer trashes this file, not
/// whatever a second search finds a moment later (the list of hits may have changed, a download may have finished).
actor TrashCandidates {
    static let shared = TrashCandidates()
    static let lifetime: TimeInterval = 600

    private var entries: [String: (url: URL, identity: FileIdentity, at: Date)] = [:]

    private static func key(_ name: String) -> String { name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }

    func remember(name: String, url: URL, now: Date = Date()) {
        entries = entries.filter { now.timeIntervalSince($0.value.at) < Self.lifetime }
        guard let identity = FileIdentity.of(url) else { return }
        entries[Self.key(name)] = (url, identity, now)
    }

    /// The remembered file when it is still at its place, is still the same file, and the question is not stale; else nil.
    func recall(name: String, now: Date = Date()) -> URL? {
        guard let entry = entries[Self.key(name)], now.timeIntervalSince(entry.at) < Self.lifetime,
              FileIdentity.of(entry.url) == entry.identity else { return nil }
        return entry.url
    }

    func forget(name: String) { entries[Self.key(name)] = nil }
}
