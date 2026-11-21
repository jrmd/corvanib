import AppKit

extension NSPasteboard.PasteboardType {
    /// Standard markers clipboard managers honour: the item is transient and private, so it is not recorded.
    static let transientMarker = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealedMarker = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
}

extension NSPasteboard {
    /// Replaces the contents with a single item holding `text`, optionally marked transient and concealed so
    /// clipboard managers skip it. Returns the change count to compare against before restoring.
    @discardableResult
    func writeDictation(_ text: String, concealed: Bool) -> Int {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if concealed {
            item.setData(Data(), forType: .transientMarker)
            item.setData(Data(), forType: .concealedMarker)
        }
        clearContents()
        writeObjects([item])
        return changeCount
    }
}

/// A copy of the pasteboard's items, keeping every type (text, file URLs, images) so it can be put back after a paste.
/// Large or promised items are skipped rather than stalling the main thread or blowing up memory; when skipped,
/// `restore` is a safe no-op instead of wiping the pasteboard.
struct PasteboardSnapshot {
    /// Total snapshotted payload cap across all items and representations (10 MB).
    private static let maxBytes = 10 * 1_048_576
    private static let promisedTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
    ]

    private let items: [[NSPasteboard.PasteboardType: Data]]
    private let skipped: Bool
    private let totalBytes: Int
    /// False when the clipboard held a promised file or >10 MB payload that cannot be safely snapshotted and restored.
    var canRestore: Bool { !skipped }

    init(_ pasteboard: NSPasteboard = .general) {
        guard let pbItems = pasteboard.pasteboardItems, !pbItems.isEmpty else {
            items = []; skipped = false; totalBytes = 0
            return
        }
        var captured: [[NSPasteboard.PasteboardType: Data]] = []
        var bytes = 0
        for item in pbItems {
            // Reading a promised file's representations forces the source app to render them synchronously.
            if !Self.promisedTypes.isDisjoint(with: item.types) {
                items = []; skipped = true; totalBytes = 0
                return
            }
            var contents: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                // An unreadable advertised type cannot be restored faithfully, so bypass the pasteboard instead.
                guard let data = item.data(forType: type) else {
                    items = []; skipped = true; totalBytes = bytes
                    return
                }
                bytes += data.count
                if bytes > Self.maxBytes {
                    items = []; skipped = true; totalBytes = bytes
                    return
                }
                contents[type] = data
            }
            captured.append(contents)
        }
        items = captured
        skipped = false
        totalBytes = bytes
    }

    /// How much the snapshot holds, for the diagnostic log: how many items and how many megabytes.
    var summary: String {
        if skipped { return "skipped (too large or promised)" }
        return "\(items.count) item(s), \(totalBytes / 1_048_576) MB"
    }

    /// Puts the snapshot back. An empty snapshot leaves the pasteboard cleared; a skipped snapshot leaves it alone.
    func restore(to pasteboard: NSPasteboard = .general) {
        guard !skipped else { return }
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        pasteboard.writeObjects(items.map { contents in
            let item = NSPasteboardItem()
            for (type, data) in contents { item.setData(data, forType: type) }
            return item
        })
    }
}
