import Darwin
import Foundation

/// Watches a directory vnode and up to 256 `.md` file vnodes inside it so both atomic writes and
/// in-place edits by external editors or agents fire debounced notifications without leaking file descriptors.
final class MarkdownDirectoryWatcher: @unchecked Sendable {
    private static let maxWatchedFiles = 256

    private let directory: URL
    private let fileExtension: String
    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private let queue: DispatchQueue
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSources: [String: DispatchSourceFileSystemObject] = [:]
    private var pendingEmit: DispatchWorkItem?
    private var stopped = false

    init(
        directory: URL,
        fileExtension: String = "md",
        queueLabel: String = "com.corvanib.markdown-directory.watcher",
        debounce: TimeInterval,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.directory = directory
        self.fileExtension = fileExtension.lowercased()
        self.queue = DispatchQueue(label: queueLabel)
        self.debounce = max(0.01, debounce)
        self.onChange = onChange
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func startOnQueue() {
        guard !stopped else { return }
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            self.refreshFileWatchersOnQueue()
            self.scheduleEmitOnQueue()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        dirSource = source
        source.resume()
        refreshFileWatchersOnQueue()
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        pendingEmit?.cancel()
        pendingEmit = nil
        dirSource?.cancel()
        dirSource = nil
        for source in fileSources.values {
            source.cancel()
        }
        fileSources.removeAll()
    }

    private func refreshFileWatchersOnQueue() {
        guard !stopped else { return }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        let entries = (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []

        let matchedFiles = entries
            .filter { $0.pathExtension.lowercased() == fileExtension }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lDate > rDate
            }
            .prefix(Self.maxWatchedFiles)

        let wantedPaths = Set(matchedFiles.map(\.path))
        for (path, source) in fileSources where !wantedPaths.contains(path) {
            source.cancel()
            fileSources.removeValue(forKey: path)
        }

        for url in matchedFiles where fileSources[url.path] == nil {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let path = url.path
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .extend, .rename, .delete, .attrib],
                queue: queue
            )
            source.setEventHandler { [weak self] in
                guard let self, !self.stopped else { return }
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.rename) {
                    self.fileSources.removeValue(forKey: path)?.cancel()
                    self.refreshFileWatchersOnQueue()
                }
                self.scheduleEmitOnQueue()
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            fileSources[path] = source
            source.resume()
        }
    }

    private func scheduleEmitOnQueue() {
        guard !stopped else { return }
        pendingEmit?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange()
        }
        pendingEmit = item
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }
}
