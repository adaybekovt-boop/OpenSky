import Foundation

/// Calls `onChange` once, a few seconds after the last change in any of the watched folders: an app dragged into
/// /Applications or removed from it is noticed without waiting for the next start. Folders that do not exist are skipped.
public final class DirectoryWatcher: Sendable {
    private struct State {
        var sources: [DispatchSourceFileSystemObject] = []
        var pending: DispatchWorkItem?
        var stopped = false
    }
    private let queue = DispatchQueue(label: "skydrive.directory-watcher")
    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private let state = Guarded(State())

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
            state.withLock { $0.sources.append(source) }
        }
    }

    /// How many folders are really watched (the ones that exist).
    public var watchedCount: Int { state.withLock { $0.sources.count } }

    public func stop() {
        let (sources, pending): ([DispatchSourceFileSystemObject], DispatchWorkItem?) = state.withLock { s in
            s.stopped = true
            let taken = (s.sources, s.pending)
            s.pending = nil
            s.sources.removeAll()
            return taken
        }
        pending?.cancel()
        sources.forEach { $0.cancel() }
    }

    deinit { state.withLock { $0.sources }.forEach { $0.cancel() } }

    private func changed() {
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.state.withLock({ $0.stopped }) else { return }
            self.onChange()
        }
        let scheduled: Bool = state.withLock { s in
            guard !s.stopped else { return false }
            s.pending?.cancel()
            s.pending = work
            return true
        }
        if scheduled { queue.asyncAfter(deadline: .now() + debounce, execute: work) }
    }
}
