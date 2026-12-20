import XCTest
import Combine
@testable import CorvanibCore

@MainActor
final class DictionaryStoreTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        super.tearDown()
    }

    private func makeStore() -> (DictionaryStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-dict-\(UUID())")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let url = folder.appendingPathComponent("dictionary.json")
        return (DictionaryStore(fileURL: url), url)
    }

    private func persisted(_ url: URL) throws -> [DictionaryEntry] {
        try JSONDecoder().decode([DictionaryEntry].self, from: Data(contentsOf: url))
    }

    private func quarantinedFiles(near url: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return names.filter { $0.contains(".corrupt-") }.sorted().map { url.deletingLastPathComponent().appendingPathComponent($0) }
    }

    // MARK: Corrupt file

    func testCorruptFileIsMovedAsideBeforeAnyWrite() throws {
        let (store, url) = makeStore()
        try Data("not a dictionary".utf8).write(to: url)

        let reopened = DictionaryStore(fileURL: url)
        XCTAssertTrue(reopened.entries.isEmpty)
        XCTAssertEqual(reopened.persistenceError?.contains("couldn't be read"), true, reopened.persistenceError ?? "nil")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the unreadable file must be moved, not left in place")

        let backups = quarantinedFiles(near: url)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try String(contentsOf: backups[0], encoding: .utf8), "not a dictionary")
        XCTAssertEqual(reopened.persistenceError?.contains(backups[0].lastPathComponent), true)

        reopened.add(DictionaryEntry(heard: "murmer", replacement: "Corvanib"))
        reopened.flush()
        XCTAssertEqual(try persisted(url).map(\.heard), ["murmer"])

        // The next launch reads cleanly instead of failing again.
        let third = DictionaryStore(fileURL: url)
        XCTAssertEqual(third.entries.map(\.heard), ["murmer"])
        XCTAssertNil(third.persistenceError)
        _ = store
    }

    func testCorruptFileKeepsBothBackupsWhenItHappensTwice() throws {
        let (_, url) = makeStore()
        try Data("garbage one".utf8).write(to: url)
        _ = DictionaryStore(fileURL: url)
        try Data("garbage two".utf8).write(to: url)
        _ = DictionaryStore(fileURL: url)
        XCTAssertEqual(quarantinedFiles(near: url).count, 2)
    }

    // MARK: Persistence errors

    func testWriteFailureIsReportedAsAWriteFailure() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-dict-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let blocker = folder.appendingPathComponent("blocker")
        try Data("not a folder".utf8).write(to: blocker)

        let store = DictionaryStore(fileURL: blocker.appendingPathComponent("dictionary.json"))
        XCTAssertNil(store.persistenceError)
        store.add(DictionaryEntry(heard: "a", replacement: "b"))
        store.flush()
        XCTAssertEqual(store.persistenceError?.contains("couldn't be saved"), true, store.persistenceError ?? "nil")
        XCTAssertEqual(store.persistenceError?.contains("couldn't be read"), false)
    }

    func testReadErrorSurvivesALaterSuccessfulWrite() throws {
        let (_, url) = makeStore()
        try Data("garbage".utf8).write(to: url)
        let store = DictionaryStore(fileURL: url)
        store.add(DictionaryEntry(heard: "a", replacement: "b"))
        store.flush()
        XCTAssertEqual(store.persistenceError?.contains("couldn't be read"), true, "the quarantine notice should not be wiped by a write")
    }

    // MARK: Debounce and flush

    func testEditsAreDebouncedUntilFlush() throws {
        let (store, url) = makeStore()
        store.add(DictionaryEntry(heard: "a", replacement: "b"))
        XCTAssertEqual(try persisted(url).map(\.replacement), ["b"], "add should flush promptly")

        var entry = store.entries[0]
        entry.replacement = "c"
        store.update(entry)
        XCTAssertEqual(try persisted(url).map(\.replacement), ["b"], "a keystroke edit should not hit the disk immediately")

        store.flush()
        XCTAssertEqual(try persisted(url).map(\.replacement), ["c"])
    }

    func testRemoveFlushesPromptly() throws {
        let (store, url) = makeStore()
        let entry = DictionaryEntry(heard: "a", replacement: "b")
        store.add(entry)
        store.remove(entry)
        XCTAssertTrue(try persisted(url).isEmpty)
    }

    func testDeinitFlushesPendingEdits() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-dict-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let url = folder.appendingPathComponent("dictionary.json")

        editAndDropStore(at: url)
        XCTAssertEqual(try persisted(url).map(\.replacement), ["pending"], "deinit must flush the pending write")
    }

    /// Creates a store, makes a debounced edit, then lets it deallocate.
    private func editAndDropStore(at url: URL) {
        let store = DictionaryStore(fileURL: url)
        store.add(DictionaryEntry(heard: "a", replacement: "b"))
        var entry = store.entries[0]
        entry.replacement = "pending"
        store.update(entry)
        XCTAssertEqual(try? persisted(url).map(\.replacement), ["b"], "the edit should still be pending")
    }

    // MARK: Blank rows

    func testBlankRowsStayInMemoryButAreNeverWritten() throws {
        let (store, url) = makeStore()
        store.add(DictionaryEntry(heard: "  ", replacement: ""))
        store.flush()
        XCTAssertEqual(store.entries.count, 1, "the row the UI is editing must stay in memory")
        XCTAssertEqual(store.persistedCount, 0)
        XCTAssertTrue(try persisted(url).isEmpty)

        store.add(DictionaryEntry(heard: "", replacement: "Corvanib"))
        store.flush()
        XCTAssertEqual(store.persistedCount, 1)
        XCTAssertEqual(try persisted(url).map(\.replacement), ["Corvanib"], "only rows with both fields blank are dropped")
    }

    func testBlankRowsAreLeftOutOfExports() throws {
        let (store, _) = makeStore()
        store.add(DictionaryEntry(heard: "", replacement: ""))
        store.add(DictionaryEntry(heard: "a", replacement: "b"))
        XCTAssertEqual(store.csvString().split(separator: "\n").count, 2)
        let json = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-export-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: json) }
        try store.export(to: json)
        XCTAssertEqual(try persisted(json).map(\.heard), ["a"])
    }

    // MARK: JSON import

    func testImportJSONMergesOnHeardIgnoringCase() throws {
        let (store, _) = makeStore()
        store.add(DictionaryEntry(heard: "Hello", replacement: "hi"))
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-import-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: source) }
        try JSONEncoder().encode([
            DictionaryEntry(heard: "hello", replacement: "HI", caseSensitive: true, enabled: false),
            DictionaryEntry(heard: "new", replacement: "N"),
            DictionaryEntry(heard: "   ", replacement: "ignored")
        ]).write(to: source)

        XCTAssertEqual(try store.importJSON(from: source, replacing: false), 2)
        XCTAssertEqual(store.entries.count, 2)
        XCTAssertEqual(store.entries[0].replacement, "HI")
        XCTAssertTrue(store.entries[0].caseSensitive)
        XCTAssertFalse(store.entries[0].enabled)
        XCTAssertEqual(store.entries[1].heard, "new")
    }

    func testImportJSONReplacingSwapsEverything() throws {
        let (store, url) = makeStore()
        store.add(DictionaryEntry(heard: "old", replacement: "x"))
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-import-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: source) }
        try JSONEncoder().encode([DictionaryEntry(heard: "only", replacement: "y")]).write(to: source)

        XCTAssertEqual(try store.importJSON(from: source, replacing: true), 1)
        XCTAssertEqual(store.entries.map(\.heard), ["only"])
        XCTAssertEqual(try persisted(url).map(\.heard), ["only"], "replacing import should flush")
    }

    func testLegacyImportStillReplaces() throws {
        let (store, _) = makeStore()
        store.add(DictionaryEntry(heard: "old", replacement: "x"))
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-import-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: source) }
        try JSONEncoder().encode([DictionaryEntry(heard: "only", replacement: "y")]).write(to: source)
        try store.import(from: source)
        XCTAssertEqual(store.entries.map(\.heard), ["only"])
    }

    // MARK: Replacer

    func testNonWordEdgesMatch() {
        let entries = [DictionaryEntry(heard: "C++", replacement: "cpp"), DictionaryEntry(heard: ".NET", replacement: "dotnet")]
        XCTAssertEqual(DictionaryReplacer.apply("I like C++ and .NET 8", entries: entries), "I like cpp and dotnet 8")
        XCTAssertEqual(DictionaryReplacer.apply("C++x and a.NET", entries: entries), "C++x and a.NET", "adjacent word characters still block a match")
        XCTAssertEqual(DictionaryReplacer.apply("(C++)", entries: entries), "(cpp)")
    }

    func testReplacementStringsAreLiteral() {
        let entries = [DictionaryEntry(heard: "price", replacement: "$1 \\0 $&"), DictionaryEntry(heard: "path", replacement: "C:\\temp")]
        XCTAssertEqual(DictionaryReplacer.apply("price path", entries: entries), "$1 \\0 $& C:\\temp")
    }

    func testCacheKeepsCaseOptionsApart() {
        let sensitive = [DictionaryEntry(heard: "cat", replacement: "X", caseSensitive: true)]
        let loose = [DictionaryEntry(heard: "cat", replacement: "Y")]
        XCTAssertEqual(DictionaryReplacer.apply("Cat cat", entries: sensitive), "Cat X")
        XCTAssertEqual(DictionaryReplacer.apply("Cat cat", entries: loose), "Y Y")
        XCTAssertEqual(DictionaryReplacer.apply("Cat cat", entries: sensitive), "Cat X")
    }

    func testManyMatchesAreAllReplaced() {
        let text = Array(repeating: "new", count: 50).joined(separator: " ")
        let entries = [DictionaryEntry(heard: "new", replacement: "old"), DictionaryEntry(heard: "new new", replacement: "pair")]
        let output = DictionaryReplacer.apply(text, entries: entries)
        XCTAssertEqual(output, Array(repeating: "pair", count: 25).joined(separator: " "))
    }

    func testLongestWinsAndTiesKeepEntryOrder() {
        let entries = [DictionaryEntry(heard: "a b", replacement: "first"), DictionaryEntry(heard: "a b", replacement: "second")]
        XCTAssertEqual(DictionaryReplacer.apply("a b", entries: entries), "first")
        XCTAssertEqual(DictionaryReplacer.apply("a b c", entries: [DictionaryEntry(heard: "a", replacement: "1"), DictionaryEntry(heard: "a b", replacement: "2")]), "2 c")
    }

    // MARK: Quick add

    func testUpsertInsertsTrimmedEnabledEntryAndFlushes() throws {
        let (store, url) = makeStore()
        XCTAssertTrue(store.upsert(heard: "  g p u i \n", replacement: " GPUI ", caseSensitive: true))
        let saved = try persisted(url)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].heard, "g p u i")
        XCTAssertEqual(saved[0].replacement, "GPUI")
        XCTAssertTrue(saved[0].caseSensitive)
        XCTAssertTrue(saved[0].enabled)
    }

    func testUpsertUpdatesExistingEntryIgnoringCase() throws {
        let (store, url) = makeStore()
        let original = DictionaryEntry(heard: "Jerome Duncan", replacement: "old", caseSensitive: true, enabled: false)
        store.add(original)
        XCTAssertTrue(store.upsert(heard: "jerome duncan", replacement: "Jerome Duncan"))
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries[0].id, original.id)
        XCTAssertEqual(store.entries[0].heard, "Jerome Duncan")
        XCTAssertEqual(store.entries[0].replacement, "Jerome Duncan")
        XCTAssertFalse(store.entries[0].caseSensitive)
        XCTAssertTrue(store.entries[0].enabled)
        XCTAssertEqual(try persisted(url), store.entries)
    }

    func testUpsertRejectsBlankHeard() throws {
        let (store, url) = makeStore()
        XCTAssertFalse(store.upsert(heard: "  \n ", replacement: "x"))
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testUpsertAllowsEmptyHeardWhenEnabledAndPreservesExistingVariations() throws {
        let (store, url) = makeStore()
        XCTAssertTrue(store.upsert(heard: "", replacement: "Corvanib", allowEmptyHeard: true))
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries[0].heard, "")
        XCTAssertEqual(store.entries[0].replacement, "Corvanib")
        XCTAssertEqual(try persisted(url), store.entries)

        // Updating casing with empty heard must keep existing variations intact.
        let (store2, url2) = makeStore()
        store2.add(DictionaryEntry(heard: "carbonip", replacement: "corvanib"))
        XCTAssertTrue(store2.upsert(heard: "", replacement: "Corvanib", allowEmptyHeard: true))
        XCTAssertEqual(store2.entries.count, 1)
        XCTAssertEqual(store2.entries[0].heard, "carbonip")
        XCTAssertEqual(store2.entries[0].replacement, "Corvanib")
        XCTAssertTrue(store2.entries[0].enabled)
        XCTAssertEqual(try persisted(url2), store2.entries)
    }

    func testDictationWordsStripOuterPunctuationAndKeepInnerMarks() {
        XCTAssertEqual(DictationWords.tokens(in: "Hello, \u{201C}world\u{201D}! It's a well-known (GPU) thing..."),
                       ["Hello", "world", "It's", "a", "well-known", "GPU", "thing"])
    }

    func testDictationWordsAreUniqueIgnoringCaseAndSkipPunctuationOnly() {
        XCTAssertEqual(DictationWords.tokens(in: "the The THE — cat, - cat\nsat"), ["the", "cat", "sat"])
        XCTAssertEqual(DictationWords.tokens(in: " ... ").count, 0)
    }

    // MARK: Multiple comma-separated heard variations

    func testCommaSeparatedVariationsAllMatchSingleWord() {
        let entries = [
            DictionaryEntry(heard: "corva nib, corva nip,  corva-nib , , ", replacement: "Corvanib"),
            DictionaryEntry(heard: "g p u i, gee pee you eye", replacement: "GPUI"),
        ]
        XCTAssertEqual(
            DictionaryReplacer.apply("Try corva nip or Corva Nib with gee pee you eye and g p u i.", entries: entries),
            "Try Corvanib or Corvanib with GPUI and GPUI."
        )
    }

    func testLongestVariationWinsAcrossAndWithinEntries() {
        let entries = [
            DictionaryEntry(heard: "corva, corva nib", replacement: "Corvanib"),
        ]
        XCTAssertEqual(DictionaryReplacer.apply("Use corva nib and corva", entries: entries), "Use Corvanib and Corvanib")
    }

    func testUpsertMergesNewVariationsIntoSameWordWithoutDuplicates() throws {
        let (store, url) = makeStore()
        XCTAssertTrue(store.upsert(heard: "corva nib", replacement: "Corvanib"))
        XCTAssertTrue(store.upsert(heard: "corva nip, CORVA NIB, corva knit", replacement: "Corvanib"))
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries[0].replacement, "Corvanib")
        XCTAssertEqual(store.entries[0].heard, "corva nib, corva nip, corva knit")
        XCTAssertEqual(try persisted(url), store.entries)
    }

    func testCSVRoundTripWithVariationsAndLegacyHeardFirstImport() throws {
        let (store, _) = makeStore()
        store.add(DictionaryEntry(heard: "corva nib, corva nip", replacement: "Corvanib", caseSensitive: true, enabled: true))
        let csvURL = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-vars-\(UUID()).csv")
        defer { try? FileManager.default.removeItem(at: csvURL) }
        try store.exportCSV(to: csvURL)
        let exported = try String(contentsOf: csvURL, encoding: .utf8)
        XCTAssertTrue(exported.hasPrefix("word,heard,match_case,enabled\n"))

        let (reimported, _) = makeStore()
        XCTAssertEqual(try reimported.importCSV(from: csvURL), 1)
        XCTAssertEqual(reimported.entries.first?.replacement, "Corvanib")
        XCTAssertEqual(reimported.entries.first?.heard, "corva nib, corva nip")
        XCTAssertEqual(reimported.entries.first?.caseSensitive, true)

        // Legacy `heard,replacement` CSVs still import cleanly
        let legacyURL = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-legacy-\(UUID()).csv")
        defer { try? FileManager.default.removeItem(at: legacyURL) }
        try "heard,replacement,match_case,enabled\ng p u i,GPUI,false,true\n".write(to: legacyURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(try reimported.importCSV(from: legacyURL), 1)
        XCTAssertEqual(reimported.entries.last?.replacement, "GPUI")
        XCTAssertEqual(reimported.entries.last?.heard, "g p u i")
    }

    // MARK: Live file-watching reload

    private func waitUntil(timeout: TimeInterval = 3.0, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    private func openFileDescriptorCount() -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []).count
    }

    func testExternalAtomicWriteReloadsEntries() async throws {
        let (store, url) = makeStore()
        store.add(DictionaryEntry(heard: "initial", replacement: "Initial"))

        let external = [
            DictionaryEntry(heard: "corva nib", replacement: "Corvanib"),
            DictionaryEntry(heard: "g p u i", replacement: "GPUI")
        ]
        try JSONEncoder().encode(external).write(to: url, options: .atomic)

        let reloaded = await waitUntil { store.entries == external }
        XCTAssertTrue(reloaded, "expected atomic external write to reload entries, got \(store.entries)")
        XCTAssertNil(store.persistenceError)
    }

    func testExternalAtomicWriteCreatesMissingParentAndReloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-dict-deferred-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        folders.append(root)
        let nestedDir = root.appendingPathComponent("sub/folder", isDirectory: true)
        let url = nestedDir.appendingPathComponent("dictionary.json")

        let store = DictionaryStore(fileURL: url)
        XCTAssertTrue(store.entries.isEmpty)

        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let external = [DictionaryEntry(heard: "late", replacement: "Late")]
        try JSONEncoder().encode(external).write(to: url, options: .atomic)

        let reloaded = await waitUntil { store.entries == external }
        XCTAssertTrue(reloaded, "expected watcher to detect newly created parent dir and file")
    }

    func testExternalNonAtomicWriteReloadsEntries() async throws {
        let (store, url) = makeStore()
        store.add(DictionaryEntry(heard: "first", replacement: "First"))

        // Overwrite the existing file in place (non-atomic, same inode).
        let external = [DictionaryEntry(heard: "in place", replacement: "InPlace")]
        let data = try JSONEncoder().encode(external)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        try handle.close()

        let reloaded = await waitUntil { store.entries == external }
        XCTAssertTrue(reloaded, "expected non-atomic in-place write to reload entries, got \(store.entries)")
        XCTAssertNil(store.persistenceError)
    }

    func testOwnWriteDoesNotTriggerReloadLoop() async throws {
        let (store, url) = makeStore()
        var publications = 0
        let cancellable = store.$entries.dropFirst().sink { _ in publications += 1 }
        defer { cancellable.cancel() }

        store.add(DictionaryEntry(heard: "mine", replacement: "Mine"))
        XCTAssertEqual(publications, 1)
        let attrsBefore = try FileManager.default.attributesOfItem(atPath: url.path)
        let mtimeBefore = attrsBefore[.modificationDate] as? Date

        // Wait well past both the watcher debounce (250ms) and writer debounce (300ms).
        try await Task.sleep(nanoseconds: 750_000_000)

        XCTAssertEqual(publications, 1, "own write must not trigger a reload or extra publish")
        let attrsAfter = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attrsAfter[.modificationDate] as? Date, mtimeBefore, "own write must not rewrite disk in a loop")
    }

    func testExternalInvalidJSONKeepsInMemoryEntriesAndRecovers() async throws {
        let (store, url) = makeStore()
        let original = DictionaryEntry(heard: "keep", replacement: "Keep")
        store.add(original)

        // Write partial/invalid JSON externally.
        try Data("{\"broken\":".utf8).write(to: url, options: .atomic)

        let warned = await waitUntil { store.persistenceError != nil }
        XCTAssertTrue(warned, "expected non-destructive warning for invalid external JSON")
        XCTAssertEqual(store.entries, [original], "in-memory entries must not be wiped on invalid external JSON")
        XCTAssertTrue(quarantinedFiles(near: url).isEmpty, "transient external invalid JSON must not be quarantined")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{\"broken\":", "store must not overwrite external invalid file")

        // Now land valid JSON externally and verify recovery clears the warning.
        let recovered = [DictionaryEntry(heard: "fixed", replacement: "Fixed")]
        try JSONEncoder().encode(recovered).write(to: url, options: .atomic)

        let didRecover = await waitUntil { store.entries == recovered && store.persistenceError == nil }
        XCTAssertTrue(didRecover, "expected valid external JSON to reload and clear warning")
    }

    func testDisableFileWatchingAndDeinitCleanUpFileDescriptors() async throws {
        let (store, url) = makeStore()
        store.add(DictionaryEntry(heard: "before", replacement: "Before"))
        store.enableFileWatching = false

        let external = [DictionaryEntry(heard: "ignored", replacement: "Ignored")]
        try JSONEncoder().encode(external).write(to: url, options: .atomic)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(store.entries.map(\.heard), ["before"], "disabled watcher must not reload")

        // Verify repeated creation and deallocation does not leak file descriptors.
        let baselineFDs = openFileDescriptorCount()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-fd-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let fdURL = folder.appendingPathComponent("dictionary.json")
        try JSONEncoder().encode(external).write(to: fdURL, options: .atomic)

        for _ in 0..<30 {
            autoreleasepool {
                let transient = DictionaryStore(fileURL: fdURL, watchFile: true)
                XCTAssertEqual(transient.entries.count, 1)
            }
        }

        // Allow async DispatchSource cancel handlers to close FDs on the utility queue.
        let settled = await waitUntil(timeout: 2.0) { self.openFileDescriptorCount() <= baselineFDs + 6 }
        XCTAssertTrue(settled, "file descriptors leaked after DictionaryStore deinit (baseline=\(baselineFDs), current=\(openFileDescriptorCount()))")
    }
}
