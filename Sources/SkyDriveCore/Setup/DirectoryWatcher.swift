import Foundation

/// Calls `onChange` once, a few seconds after the last change in any of the watched folders: an app dragged into
/// /Applications or removed from it is noticed without waiting for the next start. Folders that do not exist are skipped.
public final class DirectoryWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "skydrive.directory-watcher")
    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private var stopped = false

    public init(paths: [String], debounce: TimeInterval = 3, onChange: @escaping @Sendable () -> Void) {
        self.debounce = debounce
        self.onChange = onChange
        for path in paths {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
            source.setEventHandler { [weak self] in self?.changed() }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    /// How many folders are really watched (the ones that exist).
    public var watchedCount: Int { queue.sync { sources.count } }

    public func stop() {
        queue.sync {
            stopped = true
            pending?.cancel()
            pending = nil
            sources.forEach { $0.cancel() }
            sources.removeAll()
        }
    }

    deinit { sources.forEach { $0.cancel() } }

    private func changed() {
        guard !stopped else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange()
        }
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }
}
