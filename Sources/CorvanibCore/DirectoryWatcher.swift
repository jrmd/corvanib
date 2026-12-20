import Darwin
import Foundation
#if os(macOS)
import CoreServices
#endif

/// Watches a directory for `.md` file creations, atomic replacements, renames, deletions, and in-place edits
/// without exhausting the per-process file descriptor limit (`RLIMIT_NOFILE = 256`).
///
/// On macOS this uses a single file-level `FSEventStream` (**0 file descriptors**, unlimited files).
/// On iOS it watches the directory vnode plus a bounded number of the most recently modified files.
final class MarkdownDirectoryWatcher: @unchecked Sendable {
    #if os(macOS)
    private final class FSEventBox {
        weak var owner: MarkdownDirectoryWatcher?
        init(_ owner: MarkdownDirectoryWatcher) { self.owner = owner }
    }
    private var eventStream: FSEventStreamRef?
    #else
    private static let maxWatchedFiles = 16
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSources: [String: DispatchSourceFileSystemObject] = [:]
    #endif

    private let directory: URL
    private let fileExtension: String
    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private let queue: DispatchQueue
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
        self.queue = DispatchQueue(label: queueLabel, qos: .utility)
        self.debounce = max(0.01, debounce)
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        #if os(macOS)
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            stopOnQueue()
            return
        }
        queue.sync {
            self.stopOnQueue()
        }
        #else
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
        #endif
    }

    #if os(macOS)
    private static let queueKey = DispatchSpecificKey<UInt8>()

    private func startOnQueue() {
        guard !stopped, eventStream == nil else { return }
        queue.setSpecific(key: Self.queueKey, value: 1)

        let canonicalPath = directory.resolvingSymlinksInPath().path
        let box = FSEventBox(self)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(box).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<FSEventBox>.fromOpaque(ptr).retain()
                return ptr
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<FSEventBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info else { return }
            let box = Unmanaged<FSEventBox>.fromOpaque(info).takeUnretainedValue()
            guard let watcher = box.owner, !watcher.stopped else { return }
            let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            let ext = watcher.fileExtension
            let count = min(numEvents, CFArrayGetCount(cfArray))
            var relevant = count == 0
            for i in 0..<count {
                if let raw = CFArrayGetValueAtIndex(cfArray, i) {
                    let path = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
                    let url = URL(fileURLWithPath: path)
                    if url.pathExtension.lowercased() == ext || url.resolvingSymlinksInPath().path == watcher.directory.resolvingSymlinksInPath().path {
                        relevant = true
                        break
                    }
                }
            }
            if relevant {
                watcher.scheduleEmitOnQueue()
            }
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes
        )
        let paths = [canonicalPath] as CFArray
        guard let stream = FSEventStreamCreate(
            nil,
            callback,
            &context,
            paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            min(0.05, debounce),
            flags
        ) else {
            Unmanaged<FSEventBox>.fromOpaque(context.info!).release()
            return
        }
        // Release our initial passRetained; FSEventStreamCreate retained `context.info` via `retain`.
        Unmanaged<FSEventBox>.fromOpaque(context.info!).release()

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        eventStream = stream
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        pendingEmit?.cancel()
        pendingEmit = nil
        if let stream = eventStream {
            eventStream = nil
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
    #else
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

        // Pre-fetch modification dates once rather than querying resourceValues inside the sort comparator.
        let dated: [(url: URL, modDate: Date)] = entries.compactMap { url in
            guard url.pathExtension.lowercased() == fileExtension else { return nil }
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (url, mod)
        }
        let matchedFiles = dated
            .sorted { $0.modDate > $1.modDate }
            .prefix(Self.maxWatchedFiles)
            .map(\.url)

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
            source.setEventHandler { [weak self, weak source] in
                guard let self, !self.stopped, let source else { return }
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
    #endif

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
