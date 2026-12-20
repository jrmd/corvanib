import Darwin
import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
    sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
}

private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
    if let value {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
    } else {
        sqlite3_bind_null(stmt, index)
    }
}

/// Thread-safe local SQLite (WAL + FTS5) context index backing Corvanib's MCP integration.
/// Uses only the system `SQLite3` library so it compiles with zero external dependencies on macOS and iOS.
public final class ContextIndexStore: @unchecked Sendable {
    public let databaseURL: URL

    private let lock = NSLock()
    private var db: OpaquePointer?
    private let isInMemory: Bool
    private var openedFileIdentity: (dev: dev_t, ino: ino_t)?

    private static let schemaVersion = "1"
    private static let schemaVersionKey = "schema_version"
    private static let lastSyncedAtKey = "last_synced_at"

    public init(databaseURL: URL = AppStorage.shared.contextIndexURL()) throws {
        self.databaseURL = databaseURL
        self.isInMemory = databaseURL.path == ":memory:"
        try openAndMigrateLocked()
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    private func openAndMigrateLocked() throws {
        if !isInMemory {
            let parentDir = databaseURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 returned \(rc)"
            if let handle {
                sqlite3_close_v2(handle)
            }
            throw ContextIndexError.openFailed(path: databaseURL.path, message: message)
        }

        do {
            try Self.configurePragmas(on: handle)
            try Self.createSchema(on: handle)
            if !isInMemory {
                Self.enforceSecurePermissions(for: databaseURL)
            }
            self.db = handle
            self.openedFileIdentity = isInMemory ? nil : Self.fileIdentity(at: databaseURL.path)
        } catch {
            sqlite3_close_v2(handle)
            self.db = nil
            self.openedFileIdentity = nil
            throw error
        }
    }

    private func ensureFreshConnectionLocked() throws {
        if isInMemory {
            if db == nil {
                try openAndMigrateLocked()
            }
            return
        }

        guard let currentDB = db else {
            try openAndMigrateLocked()
            return
        }

        let currentIdentity = Self.fileIdentity(at: databaseURL.path)
        if let opened = openedFileIdentity {
            if let current = currentIdentity,
               current.dev == opened.dev,
               current.ino == opened.ino {
                return
            }
            sqlite3_close_v2(currentDB)
            self.db = nil
            self.openedFileIdentity = nil
            try openAndMigrateLocked()
        } else if let currentIdentity {
            self.openedFileIdentity = currentIdentity
        }
    }

    private static func fileIdentity(at path: String) -> (dev: dev_t, ino: ino_t)? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0 else { return nil }
        return (st.st_dev, st.st_ino)
    }

    // MARK: - FTS5 Query Sanitization

    /// Converts arbitrary user/agent search input into a safe SQLite FTS5 `MATCH` expression.
    ///
    /// - Splits on whitespace into terms, and within each term groups Unicode letters, numbers, and
    ///   nonspacing marks into subtokens (preserving diacritics and CJK characters).
    /// - Wraps every term in double quotes with trailing prefix `*` (e.g., `TERN-42` -> `"TERN 42"*`).
    /// - Neutralizes FTS5 operators (`AND`, `OR`, `NOT`, `NEAR`), column filters (`foo:bar`), quotes,
    ///   punctuation, and SQL injection payloads so `MATCH` never triggers syntax errors.
    /// - Returns `nil` when no searchable tokens remain.
    public static func sanitizeFTSQuery(_ query: String) -> String? {
        let maxTerms = 16
        let maxSubtokenScalars = 64

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var clauses: [String] = []
        for chunk in trimmed.split(whereSeparator: { $0.isWhitespace }) {
            if clauses.count >= maxTerms { break }
            var subtokens: [String] = []
            var current = String.UnicodeScalarView()

            for scalar in chunk.unicodeScalars {
                if isFTSTokenScalar(scalar) {
                    if current.count < maxSubtokenScalars {
                        current.append(scalar)
                    }
                } else if !current.isEmpty {
                    subtokens.append(String(current))
                    current.removeAll(keepingCapacity: true)
                }
            }
            if !current.isEmpty {
                subtokens.append(String(current))
            }

            guard !subtokens.isEmpty else { continue }
            let phrase = subtokens.joined(separator: " ")
            clauses.append("\"\(phrase)\"*")
        }

        guard !clauses.isEmpty else { return nil }
        return clauses.joined(separator: " ")
    }

    private static func isFTSTokenScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter,
             .lowercaseLetter,
             .titlecaseLetter,
             .modifierLetter,
             .otherLetter,
             .nonspacingMark,
             .decimalNumber,
             .letterNumber,
             .otherNumber:
            return true
        default:
            return false
        }
    }

    // MARK: - Schema Metadata

    public func metaValue(forKey key: String) -> String? {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return nil }
            return try? querySingleOptionalString(
                db: db,
                sql: "SELECT value FROM schema_meta WHERE key = ?;",
                bind: { stmt in bindText(stmt, 1, key) }
            )
        }
    }

    public func setMetaValue(_ value: String?, forKey key: String) {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return }
            if let value {
                try? executeStatement(
                    db: db,
                    sql: """
                        INSERT INTO schema_meta (key, value) VALUES (?, ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value;
                        """,
                    bind: { stmt in
                        bindText(stmt, 1, key)
                        bindText(stmt, 2, value)
                    }
                )
            } else {
                try? executeStatement(
                    db: db,
                    sql: "DELETE FROM schema_meta WHERE key = ?;",
                    bind: { stmt in bindText(stmt, 1, key) }
                )
            }
        }
    }

    // MARK: - Dictations

    public func upsertDictation(_ dictation: IndexedDictation) throws {
        try lock.withLock {
            let db = try requireDB()
            try upsertDictationLocked(dictation, db: db)
        }
    }

    /// Replaces the entire `dictations` table inside a single transaction.
    /// Preserves any existing `source_app` / `source_bundle_id` for matching deterministic IDs
    /// when the incoming record has `nil` metadata (so incremental JSONL sync preserves live app tags).
    public func replaceDictations(_ dictations: [IndexedDictation]) throws {
        try lock.withLock {
            let db = try requireDB()
            try withTransaction(db: db) {
                var existingAppInfo: [String: (String?, String?)] = [:]
                try queryRows(
                    db: db,
                    sql: "SELECT id, source_app, source_bundle_id FROM dictations WHERE source_app IS NOT NULL OR source_bundle_id IS NOT NULL;",
                    bind: nil,
                    row: { stmt in
                        let id = columnString(stmt, 0)
                        let app = columnOptionalString(stmt, 1)
                        let bundleID = columnOptionalString(stmt, 2)
                        existingAppInfo[id] = (app, bundleID)
                    }
                )

                try executeSQL(db: db, sql: "DELETE FROM dictations;")

                let sql = """
                    INSERT OR REPLACE INTO dictations (
                        id, timestamp, raw, after_dictionary, final,
                        language, speech_model, cleanup_model, was_cleaned,
                        source_app, source_bundle_id
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """
                let stmt = try prepare(db: db, sql: sql)
                defer { sqlite3_finalize(stmt) }

                for item in dictations {
                    let fallback = existingAppInfo[item.id]
                    let sourceApp = item.sourceApp ?? fallback?.0
                    let sourceBundleID = item.sourceBundleID ?? fallback?.1
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    bindDictation(stmt, item, sourceApp: sourceApp, sourceBundleID: sourceBundleID)
                    let rc = sqlite3_step(stmt)
                    if rc != SQLITE_DONE {
                        throw ContextIndexError.stepFailed(message: lastError(db))
                    }
                }
            }
        }
    }

    private func upsertDictationLocked(_ item: IndexedDictation, db: OpaquePointer) throws {
        let sql = """
            INSERT OR REPLACE INTO dictations (
                id, timestamp, raw, after_dictionary, final,
                language, speech_model, cleanup_model, was_cleaned,
                source_app, source_bundle_id
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        try executeStatement(db: db, sql: sql) { stmt in
            self.bindDictation(stmt, item, sourceApp: item.sourceApp, sourceBundleID: item.sourceBundleID)
        }
    }

    private func bindDictation(
        _ stmt: OpaquePointer,
        _ item: IndexedDictation,
        sourceApp: String?,
        sourceBundleID: String?
    ) {
        bindText(stmt, 1, item.id)
        sqlite3_bind_double(stmt, 2, item.timestamp.timeIntervalSince1970)
        bindText(stmt, 3, item.raw)
        bindOptionalText(stmt, 4, item.afterDictionary)
        bindText(stmt, 5, item.final)
        bindOptionalText(stmt, 6, item.language)
        bindOptionalText(stmt, 7, item.speechModel)
        bindOptionalText(stmt, 8, item.cleanupModel)
        sqlite3_bind_int(stmt, 9, item.wasCleaned ? 1 : 0)
        bindOptionalText(stmt, 10, sourceApp)
        bindOptionalText(stmt, 11, sourceBundleID)
    }

    // MARK: - Meetings

    public func upsertMeeting(
        _ meeting: IndexedMeetingSummary,
        fullBody: String,
        inode: UInt64,
        size: Int64,
        mtimeNs: Int64
    ) throws {
        let participantsJSON = Self.encodeStringArray(meeting.participants)
        try lock.withLock {
            let db = try requireDB()
            let sql = """
                INSERT OR REPLACE INTO meetings (
                    id, file_path, title, date, duration_seconds,
                    participants_json, preview, body_text, modified_at,
                    inode, size, mtime_ns
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
            try executeStatement(db: db, sql: sql) { stmt in
                bindText(stmt, 1, meeting.id)
                bindText(stmt, 2, meeting.filePath)
                bindText(stmt, 3, meeting.title)
                sqlite3_bind_double(stmt, 4, meeting.date.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 5, meeting.durationSeconds)
                bindText(stmt, 6, participantsJSON)
                bindText(stmt, 7, meeting.preview)
                bindText(stmt, 8, fullBody)
                sqlite3_bind_double(stmt, 9, meeting.modifiedAt.timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 10, Int64(bitPattern: inode))
                sqlite3_bind_int64(stmt, 11, size)
                sqlite3_bind_int64(stmt, 12, mtimeNs)
            }
        }
    }

    public func meetingFileCache() -> [String: FileStatStamp] {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return [:] }
            return fileCacheLocked(table: "meetings", db: db)
        }
    }

    public func deleteMeetingsNotIn(paths: Set<String>) throws {
        try lock.withLock {
            let db = try requireDB()
            try deleteRowsNotInPathsLocked(table: "meetings", column: "file_path", keepPaths: paths, db: db)
        }
    }

    // MARK: - Quill Notes

    public func upsertQuillNote(
        _ note: IndexedQuillNote,
        inode: UInt64,
        size: Int64,
        mtimeNs: Int64
    ) throws {
        let tagsJSON = Self.encodeStringArray(note.tags)
        let body = note.body ?? ""
        try lock.withLock {
            let db = try requireDB()
            let sql = """
                INSERT OR REPLACE INTO quill_notes (
                    id, file_path, title, snippet, tags_json, body,
                    is_pinned, word_count, created_at, updated_at, modified_at,
                    inode, size, mtime_ns
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
            try executeStatement(db: db, sql: sql) { stmt in
                bindText(stmt, 1, note.id)
                bindText(stmt, 2, note.filePath)
                bindText(stmt, 3, note.title)
                bindText(stmt, 4, note.snippet)
                bindText(stmt, 5, tagsJSON)
                bindText(stmt, 6, body)
                sqlite3_bind_int(stmt, 7, note.isPinned ? 1 : 0)
                sqlite3_bind_int64(stmt, 8, Int64(note.wordCount))
                sqlite3_bind_double(stmt, 9, note.createdAt.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 10, note.updatedAt.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 11, note.modifiedAt.timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 12, Int64(bitPattern: inode))
                sqlite3_bind_int64(stmt, 13, size)
                sqlite3_bind_int64(stmt, 14, mtimeNs)
            }
        }
    }

    public func quillNoteFileCache() -> [String: FileStatStamp] {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return [:] }
            return fileCacheLocked(table: "quill_notes", db: db)
        }
    }

    public func deleteQuillNotesNotIn(paths: Set<String>) throws {
        try lock.withLock {
            let db = try requireDB()
            try deleteRowsNotInPathsLocked(table: "quill_notes", column: "file_path", keepPaths: paths, db: db)
        }
    }

    // MARK: - Talon Captures

    public func upsertTalonCapture(_ capture: TalonCaptureRecord) throws {
        try lock.withLock {
            let db = try requireDB()
            let sql = """
                INSERT OR REPLACE INTO talon_captures (
                    id, captured_at, capture_mode, source_app, source_bundle_id,
                    window_title, pixel_width, pixel_height, scale_factor,
                    file_path, cache_path, was_copied, was_saved, annotation_text
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
            try executeStatement(db: db, sql: sql) { stmt in
                bindText(stmt, 1, capture.id)
                sqlite3_bind_double(stmt, 2, capture.capturedAt.timeIntervalSince1970)
                bindText(stmt, 3, capture.captureMode)
                bindOptionalText(stmt, 4, capture.sourceApp)
                bindOptionalText(stmt, 5, capture.sourceBundleID)
                bindOptionalText(stmt, 6, capture.windowTitle)
                sqlite3_bind_int64(stmt, 7, Int64(capture.pixelWidth))
                sqlite3_bind_int64(stmt, 8, Int64(capture.pixelHeight))
                sqlite3_bind_double(stmt, 9, capture.scaleFactor)
                bindOptionalText(stmt, 10, capture.filePath)
                bindOptionalText(stmt, 11, capture.cachePath)
                sqlite3_bind_int(stmt, 12, capture.wasCopied ? 1 : 0)
                sqlite3_bind_int(stmt, 13, capture.wasSaved ? 1 : 0)
                bindText(stmt, 14, capture.annotationText)
            }
        }
    }

    /// Updates export state and annotation text on an existing Talon capture.
    /// Boolean flags `wasCopied` and `wasSaved` are sticky (OR'd with existing values) so copying
    /// and subsequently saving keeps both flags `true`.
    public func updateTalonCapture(
        id: String,
        filePath: String? = nil,
        wasCopied: Bool? = nil,
        wasSaved: Bool? = nil,
        annotationText: String? = nil
    ) throws {
        try lock.withLock {
            let db = try requireDB()
            var existing: (filePath: String?, wasCopied: Bool, wasSaved: Bool, annotationText: String)?
            try queryRows(
                db: db,
                sql: "SELECT file_path, was_copied, was_saved, annotation_text FROM talon_captures WHERE id = ?;",
                bind: { stmt in bindText(stmt, 1, id) },
                row: { stmt in
                    existing = (
                        filePath: columnOptionalString(stmt, 0),
                        wasCopied: sqlite3_column_int(stmt, 1) != 0,
                        wasSaved: sqlite3_column_int(stmt, 2) != 0,
                        annotationText: columnString(stmt, 3)
                    )
                }
            )
            guard let current = existing else { return }

            let nextFilePath: String?
            if let filePath, !filePath.isEmpty {
                nextFilePath = filePath
            } else {
                nextFilePath = current.filePath
            }
            let nextCopied = current.wasCopied || (wasCopied ?? false)
            let nextSaved = current.wasSaved || (wasSaved ?? false)
            let nextAnnotation = annotationText ?? current.annotationText

            try executeStatement(
                db: db,
                sql: """
                    UPDATE talon_captures
                    SET file_path = ?, was_copied = ?, was_saved = ?, annotation_text = ?
                    WHERE id = ?;
                    """,
                bind: { stmt in
                    bindOptionalText(stmt, 1, nextFilePath)
                    sqlite3_bind_int(stmt, 2, nextCopied ? 1 : 0)
                    sqlite3_bind_int(stmt, 3, nextSaved ? 1 : 0)
                    bindText(stmt, 4, nextAnnotation)
                    bindText(stmt, 5, id)
                }
            )
        }
    }

    /// Deletes captures older than `maxAgeDays` or beyond the newest `keepLast` entries.
    /// Returns the non-nil `cachePath` values of pruned captures so callers can delete cached PNGs.
    @discardableResult
    public func pruneTalonCaptures(
        keepLast: Int = 50,
        maxAgeDays: Int = 30,
        now: Date = Date()
    ) throws -> [String] {
        let clampedKeep = max(0, keepLast)
        let cutoff = now.addingTimeInterval(-TimeInterval(max(0, maxAgeDays)) * 86_400).timeIntervalSince1970

        return try lock.withLock {
            let db = try requireDB()
            var idsToDelete: [String] = []
            var prunedCachePaths: [String] = []

            try withTransaction(db: db) {
                var index = 0
                try queryRows(
                    db: db,
                    sql: "SELECT id, captured_at, cache_path FROM talon_captures ORDER BY captured_at DESC, id ASC;",
                    bind: nil,
                    row: { stmt in
                        let id = columnString(stmt, 0)
                        let capturedAt = sqlite3_column_double(stmt, 1)
                        let cachePath = columnOptionalString(stmt, 2)
                        if index >= clampedKeep || capturedAt < cutoff {
                            idsToDelete.append(id)
                            if let cachePath, !cachePath.isEmpty {
                                prunedCachePaths.append(cachePath)
                            }
                        }
                        index += 1
                    }
                )

                guard !idsToDelete.isEmpty else { return }
                let stmt = try prepare(db: db, sql: "DELETE FROM talon_captures WHERE id = ?;")
                defer { sqlite3_finalize(stmt) }
                for id in idsToDelete {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    bindText(stmt, 1, id)
                    let rc = sqlite3_step(stmt)
                    if rc != SQLITE_DONE {
                        throw ContextIndexError.stepFailed(message: lastError(db))
                    }
                }
            }

            return prunedCachePaths
        }
    }

    public func existingTalonFilePaths() -> Set<String> {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return [] }
            var paths = Set<String>()
            try? queryRows(
                db: db,
                sql: "SELECT file_path FROM talon_captures WHERE file_path IS NOT NULL AND file_path != '';",
                bind: nil,
                row: { stmt in
                    paths.insert(columnString(stmt, 0))
                }
            )
            return paths
        }
    }

    /// Returns all non-empty `file_path` and `cache_path` values recorded in `talon_captures`.
    public func existingTalonPaths() -> Set<String> {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return [] }
            var paths = Set<String>()
            try? queryRows(
                db: db,
                sql: """
                    SELECT file_path, cache_path FROM talon_captures
                    WHERE (file_path IS NOT NULL AND file_path != '')
                       OR (cache_path IS NOT NULL AND cache_path != '');
                    """,
                bind: nil,
                row: { stmt in
                    if let filePath = columnOptionalString(stmt, 0), !filePath.isEmpty {
                        paths.insert(filePath)
                    }
                    if let cachePath = columnOptionalString(stmt, 1), !cachePath.isEmpty {
                        paths.insert(cachePath)
                    }
                }
            )
            return paths
        }
    }

    // MARK: - Active State

    public func setActiveState(key: String, payloadJSON: String, updatedAt: Date = Date()) throws {
        try lock.withLock {
            let db = try requireDB()
            try executeStatement(
                db: db,
                sql: """
                    INSERT INTO active_state (key, payload_json, updated_at) VALUES (?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET payload_json = excluded.payload_json, updated_at = excluded.updated_at;
                    """,
                bind: { stmt in
                    bindText(stmt, 1, key)
                    bindText(stmt, 2, payloadJSON)
                    sqlite3_bind_double(stmt, 3, updatedAt.timeIntervalSince1970)
                }
            )
        }
    }

    public func getActiveState(
        key: String,
        maxAgeSeconds: TimeInterval? = nil,
        now: Date = Date()
    ) -> String? {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return nil }
            var result: (payload: String, updatedAt: Double)?
            try? queryRows(
                db: db,
                sql: "SELECT payload_json, updated_at FROM active_state WHERE key = ?;",
                bind: { stmt in bindText(stmt, 1, key) },
                row: { stmt in
                    result = (columnString(stmt, 0), sqlite3_column_double(stmt, 1))
                }
            )
            guard let result else { return nil }
            if let maxAgeSeconds, now.timeIntervalSince1970 - result.updatedAt > maxAgeSeconds {
                return nil
            }
            return result.payload
        }
    }

    public func clearActiveState(key: String) throws {
        try lock.withLock {
            let db = try requireDB()
            try executeStatement(
                db: db,
                sql: "DELETE FROM active_state WHERE key = ?;",
                bind: { stmt in bindText(stmt, 1, key) }
            )
        }
    }

    public func setActiveMeeting(_ snapshot: ActiveMeetingSnapshot?) throws {
        guard let snapshot else {
            try clearActiveState(key: ActiveStateKey.activeMeeting)
            return
        }
        let json = try Self.encodeJSON(snapshot)
        try setActiveState(key: ActiveStateKey.activeMeeting, payloadJSON: json)
    }

    public func activeMeeting(maxAgeSeconds: TimeInterval = 30, now: Date = Date()) -> ActiveMeetingSnapshot? {
        guard let payload = getActiveState(key: ActiveStateKey.activeMeeting, maxAgeSeconds: maxAgeSeconds, now: now) else {
            return nil
        }
        return Self.decodeJSON(ActiveMeetingSnapshot.self, from: payload)
    }

    public func setActiveQuillNote(_ snapshot: ActiveQuillSnapshot?) throws {
        guard let snapshot else {
            try clearActiveState(key: ActiveStateKey.activeQuillNote)
            return
        }
        let json = try Self.encodeJSON(snapshot)
        try setActiveState(key: ActiveStateKey.activeQuillNote, payloadJSON: json)
    }

    public func activeQuillNote(maxAgeSeconds: TimeInterval? = nil, now: Date = Date()) -> ActiveQuillSnapshot? {
        guard let payload = getActiveState(key: ActiveStateKey.activeQuillNote, maxAgeSeconds: maxAgeSeconds, now: now) else {
            return nil
        }
        return Self.decodeJSON(ActiveQuillSnapshot.self, from: payload)
    }

    // MARK: - Search & Query

    public func searchDictations(
        query: String? = nil,
        since: Date? = nil,
        limit: Int = 20
    ) -> [IndexedDictation] {
        let clampedLimit = max(1, min(limit, 500))
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let useFTS = !trimmed.isEmpty
        let sanitized = useFTS ? Self.sanitizeFTSQuery(trimmed) : nil
        if useFTS && sanitized == nil { return [] }

        return lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return [] }
            var sql: String
            if let sanitized {
                sql = """
                    SELECT d.id, d.timestamp, d.raw, d.after_dictionary, d.final,
                           d.language, d.speech_model, d.cleanup_model, d.was_cleaned,
                           d.source_app, d.source_bundle_id
                    FROM dictations_fts
                    JOIN dictations d ON d.rowid = dictations_fts.rowid
                    WHERE dictations_fts MATCH ?
                    """
                if since != nil { sql += " AND d.timestamp >= ?" }
                sql += " ORDER BY bm25(dictations_fts), d.timestamp DESC LIMIT ?;"

                var results: [IndexedDictation] = []
                try? queryRows(
                    db: db,
                    sql: sql,
                    bind: { stmt in
                        var idx: Int32 = 1
                        bindText(stmt, idx, sanitized); idx += 1
                        if let since {
                            sqlite3_bind_double(stmt, idx, since.timeIntervalSince1970); idx += 1
                        }
                        sqlite3_bind_int64(stmt, idx, Int64(clampedLimit))
                    },
                    row: { stmt in results.append(Self.readDictation(stmt)) }
                )
                return results
            } else {
                sql = """
                    SELECT id, timestamp, raw, after_dictionary, final,
                           language, speech_model, cleanup_model, was_cleaned,
                           source_app, source_bundle_id
                    FROM dictations
                    """
                if since != nil { sql += " WHERE timestamp >= ?" }
                sql += " ORDER BY timestamp DESC LIMIT ?;"

                var results: [IndexedDictation] = []
                try? queryRows(
                    db: db,
                    sql: sql,
                    bind: { stmt in
                        var idx: Int32 = 1
                        if let since {
                            sqlite3_bind_double(stmt, idx, since.timeIntervalSince1970); idx += 1
                        }
                        sqlite3_bind_int64(stmt, idx, Int64(clampedLimit))
                    },
                    row: { stmt in results.append(Self.readDictation(stmt)) }
                )
                return results
            }
        }
    }

    public func searchMeetings(
        query: String? = nil,
        since: Date? = nil,
        limit: Int = 10
    ) -> [IndexedMeetingSummary] {
        let clampedLimit = max(1, min(limit, 200))
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let useFTS = !trimmed.isEmpty
        let sanitized = useFTS ? Self.sanitizeFTSQuery(trimmed) : nil
        if useFTS && sanitized == nil { return [] }

        return lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return [] }
            if let sanitized {
                var sql = """
                    SELECT m.id, m.file_path, m.title, m.date, m.duration_seconds,
                           m.participants_json, m.preview, m.modified_at,
                           snippet(meetings_fts, 2, '[', ']', '…', 20)
                    FROM meetings_fts
                    JOIN meetings m ON m.rowid = meetings_fts.rowid
                    WHERE meetings_fts MATCH ?
                    """
                if since != nil { sql += " AND m.date >= ?" }
                sql += " ORDER BY bm25(meetings_fts, 5.0, 2.0, 1.0), m.date DESC LIMIT ?;"

                var results: [IndexedMeetingSummary] = []
                try? queryRows(
                    db: db,
                    sql: sql,
                    bind: { stmt in
                        var idx: Int32 = 1
                        bindText(stmt, idx, sanitized); idx += 1
                        if let since {
                            sqlite3_bind_double(stmt, idx, since.timeIntervalSince1970); idx += 1
                        }
                        sqlite3_bind_int64(stmt, idx, Int64(clampedLimit))
                    },
                    row: { stmt in results.append(Self.readMeetingSummary(stmt, snippetColumn: 8)) }
                )
                return results
            } else {
                var sql = """
                    SELECT id, file_path, title, date, duration_seconds,
                           participants_json, preview, modified_at
                    FROM meetings
                    """
                if since != nil { sql += " WHERE date >= ?" }
                sql += " ORDER BY date DESC, modified_at DESC LIMIT ?;"

                var results: [IndexedMeetingSummary] = []
                try? queryRows(
                    db: db,
                    sql: sql,
                    bind: { stmt in
                        var idx: Int32 = 1
                        if let since {
                            sqlite3_bind_double(stmt, idx, since.timeIntervalSince1970); idx += 1
                        }
                        sqlite3_bind_int64(stmt, idx, Int64(clampedLimit))
                    },
                    row: { stmt in results.append(Self.readMeetingSummary(stmt, snippetColumn: nil)) }
                )
                return results
            }
        }
    }

    public func getMeeting(idOrPath: String) -> (summary: IndexedMeetingSummary, bodyText: String)? {
        let trimmed = idOrPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        return lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return nil }
            var found: (IndexedMeetingSummary, String)?
            try? queryRows(
                db: db,
                sql: """
                    SELECT id, file_path, title, date, duration_seconds,
                           participants_json, preview, modified_at, body_text
                    FROM meetings
                    WHERE lower(id) = lower(?) OR file_path = ?
                    LIMIT 1;
                    """,
                bind: { stmt in
                    bindText(stmt, 1, trimmed)
                    bindText(stmt, 2, trimmed)
                },
                row: { stmt in
                    let summary = Self.readMeetingSummary(stmt, snippetColumn: nil)
                    let body = columnString(stmt, 8)
                    found = (summary, body)
                }
            )
            return found
        }
    }

    public func searchQuillNotes(
        query: String? = nil,
        tag: String? = nil,
        limit: Int = 20,
        includeBody: Bool = false
    ) -> [IndexedQuillNote] {
        let clampedLimit = max(1, min(limit, 500))
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let useFTS = !trimmed.isEmpty
        let sanitized = useFTS ? Self.sanitizeFTSQuery(trimmed) : nil
        if useFTS && sanitized == nil { return [] }

        let normalizedTag = tag.flatMap { NoteTag.normalize($0) }
        let sqlLimit: Int? = normalizedTag == nil ? clampedLimit : nil

        return lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return [] }
            let bodyExpr = includeBody ? "n.body" : "NULL"
            var results: [IndexedQuillNote] = []

            if let sanitized {
                var sql = """
                    SELECT n.id, n.file_path, n.title, n.snippet, n.tags_json,
                           n.is_pinned, n.word_count, n.created_at, n.updated_at, n.modified_at,
                           \(bodyExpr)
                    FROM quill_notes_fts
                    JOIN quill_notes n ON n.rowid = quill_notes_fts.rowid
                    WHERE quill_notes_fts MATCH ?
                    ORDER BY bm25(quill_notes_fts, 5.0, 3.0, 1.0), n.is_pinned DESC, n.updated_at DESC
                    """
                if sqlLimit != nil { sql += " LIMIT ?" }
                sql += ";"

                try? queryRows(
                    db: db,
                    sql: sql,
                    bind: { stmt in
                        bindText(stmt, 1, sanitized)
                        if let sqlLimit {
                            sqlite3_bind_int64(stmt, 2, Int64(sqlLimit))
                        }
                    },
                    row: { stmt in
                        let note = Self.readQuillNote(stmt, includeBody: includeBody)
                        if let normalizedTag {
                            guard note.tags.contains(where: { NoteTag.normalize($0) == normalizedTag }) else { return }
                        }
                        if results.count < clampedLimit {
                            results.append(note)
                        }
                    }
                )
            } else {
                var sql = """
                    SELECT n.id, n.file_path, n.title, n.snippet, n.tags_json,
                           n.is_pinned, n.word_count, n.created_at, n.updated_at, n.modified_at,
                           \(bodyExpr)
                    FROM quill_notes n
                    ORDER BY n.is_pinned DESC, n.updated_at DESC, n.created_at DESC
                    """
                if sqlLimit != nil { sql += " LIMIT ?" }
                sql += ";"

                try? queryRows(
                    db: db,
                    sql: sql,
                    bind: { stmt in
                        if let sqlLimit {
                            sqlite3_bind_int64(stmt, 1, Int64(sqlLimit))
                        }
                    },
                    row: { stmt in
                        let note = Self.readQuillNote(stmt, includeBody: includeBody)
                        if let normalizedTag {
                            guard note.tags.contains(where: { NoteTag.normalize($0) == normalizedTag }) else { return }
                        }
                        if results.count < clampedLimit {
                            results.append(note)
                        }
                    }
                )
            }

            return results
        }
    }

    public func searchTalonCaptures(
        query: String? = nil,
        since: Date? = nil,
        limit: Int = 10
    ) -> [TalonCaptureRecord] {
        let clampedLimit = max(1, min(limit, 200))
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let useFTS = !trimmed.isEmpty
        let sanitized = useFTS ? Self.sanitizeFTSQuery(trimmed) : nil
        if useFTS && sanitized == nil { return [] }

        return lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return [] }
            if let sanitized {
                var sql = """
                    SELECT t.id, t.captured_at, t.capture_mode, t.source_app, t.source_bundle_id,
                           t.window_title, t.pixel_width, t.pixel_height, t.scale_factor,
                           t.file_path, t.cache_path, t.was_copied, t.was_saved, t.annotation_text
                    FROM talon_captures_fts
                    JOIN talon_captures t ON t.rowid = talon_captures_fts.rowid
                    WHERE talon_captures_fts MATCH ?
                    """
                if since != nil { sql += " AND t.captured_at >= ?" }
                sql += " ORDER BY bm25(talon_captures_fts, 2.0, 3.0, 4.0, 1.0), t.captured_at DESC LIMIT ?;"

                var results: [TalonCaptureRecord] = []
                try? queryRows(
                    db: db,
                    sql: sql,
                    bind: { stmt in
                        var idx: Int32 = 1
                        bindText(stmt, idx, sanitized); idx += 1
                        if let since {
                            sqlite3_bind_double(stmt, idx, since.timeIntervalSince1970); idx += 1
                        }
                        sqlite3_bind_int64(stmt, idx, Int64(clampedLimit))
                    },
                    row: { stmt in results.append(Self.readTalonCapture(stmt)) }
                )
                return results
            } else {
                var sql = """
                    SELECT id, captured_at, capture_mode, source_app, source_bundle_id,
                           window_title, pixel_width, pixel_height, scale_factor,
                           file_path, cache_path, was_copied, was_saved, annotation_text
                    FROM talon_captures
                    """
                if since != nil { sql += " WHERE captured_at >= ?" }
                sql += " ORDER BY captured_at DESC LIMIT ?;"

                var results: [TalonCaptureRecord] = []
                try? queryRows(
                    db: db,
                    sql: sql,
                    bind: { stmt in
                        var idx: Int32 = 1
                        if let since {
                            sqlite3_bind_double(stmt, idx, since.timeIntervalSince1970); idx += 1
                        }
                        sqlite3_bind_int64(stmt, idx, Int64(clampedLimit))
                    },
                    row: { stmt in results.append(Self.readTalonCapture(stmt)) }
                )
                return results
            }
        }
    }

    // MARK: - Stats & Maintenance

    public func stats() -> ContextIndexStats {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return .empty }
            let dictations = querySingleInt64(db: db, sql: "SELECT COUNT(*) FROM dictations;")
            let meetings = querySingleInt64(db: db, sql: "SELECT COUNT(*) FROM meetings;")
            let notes = querySingleInt64(db: db, sql: "SELECT COUNT(*) FROM quill_notes;")
            let captures = querySingleInt64(db: db, sql: "SELECT COUNT(*) FROM talon_captures;")
            let lastSyncedRaw = try? querySingleOptionalString(
                db: db,
                sql: "SELECT value FROM schema_meta WHERE key = ?;",
                bind: { stmt in bindText(stmt, 1, Self.lastSyncedAtKey) }
            )
            let lastSyncedAt = lastSyncedRaw.flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            let bytes = Self.databaseSizeBytes(for: databaseURL)

            return ContextIndexStats(
                dictationCount: Int(dictations),
                meetingCount: Int(meetings),
                noteCount: Int(notes),
                captureCount: Int(captures),
                databaseBytes: bytes,
                lastSyncedAt: lastSyncedAt
            )
        }
    }

    /// Rebuilds all FTS5 inverted indexes from their authoritative content tables.
    public func rebuild() throws {
        try lock.withLock {
            let db = try requireDB()
            try executeSQL(db: db, sql: """
                INSERT INTO dictations_fts(dictations_fts) VALUES('rebuild');
                INSERT INTO meetings_fts(meetings_fts) VALUES('rebuild');
                INSERT INTO quill_notes_fts(quill_notes_fts) VALUES('rebuild');
                INSERT INTO talon_captures_fts(talon_captures_fts) VALUES('rebuild');
                """)
        }
    }

    /// Returns the active SQLite journal mode (e.g. `"wal"`). Primarily useful for diagnostics and tests.
    public func journalMode() -> String? {
        lock.withLock {
            try? ensureFreshConnectionLocked()
            guard let db else { return nil }
            return try? querySingleOptionalString(db: db, sql: "PRAGMA journal_mode;", bind: nil)
        }
    }

    /// Checks FTS5 external-content integrity across all four virtual tables.
    internal func verifyFTSIntegrity() throws {
        try lock.withLock {
            let db = try requireDB()
            try executeSQL(db: db, sql: """
                INSERT INTO dictations_fts(dictations_fts) VALUES('integrity-check');
                INSERT INTO meetings_fts(meetings_fts) VALUES('integrity-check');
                INSERT INTO quill_notes_fts(quill_notes_fts) VALUES('integrity-check');
                INSERT INTO talon_captures_fts(talon_captures_fts) VALUES('integrity-check');
                """)
        }
    }

    // MARK: - Schema Setup

    private static func configurePragmas(on db: OpaquePointer) throws {
        try executeSQL(db: db, sql: """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA busy_timeout=5000;
            PRAGMA foreign_keys=ON;
            PRAGMA recursive_triggers=ON;
            """)
    }

    private static func createSchema(on db: OpaquePointer) throws {
        try executeSQL(db: db, sql: """
            CREATE TABLE IF NOT EXISTS schema_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS dictations (
                id TEXT PRIMARY KEY,
                timestamp REAL NOT NULL,
                raw TEXT NOT NULL,
                after_dictionary TEXT,
                final TEXT NOT NULL,
                language TEXT,
                speech_model TEXT,
                cleanup_model TEXT,
                was_cleaned INTEGER NOT NULL DEFAULT 0,
                source_app TEXT,
                source_bundle_id TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_dictations_timestamp ON dictations(timestamp DESC);

            CREATE VIRTUAL TABLE IF NOT EXISTS dictations_fts USING fts5(
                raw, final,
                content='dictations', content_rowid='rowid',
                tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER IF NOT EXISTS dictations_ai AFTER INSERT ON dictations BEGIN
                INSERT INTO dictations_fts(rowid, raw, final)
                VALUES (new.rowid, new.raw, new.final);
            END;
            CREATE TRIGGER IF NOT EXISTS dictations_ad AFTER DELETE ON dictations BEGIN
                INSERT INTO dictations_fts(dictations_fts, rowid, raw, final)
                VALUES ('delete', old.rowid, old.raw, old.final);
            END;
            CREATE TRIGGER IF NOT EXISTS dictations_au AFTER UPDATE ON dictations BEGIN
                INSERT INTO dictations_fts(dictations_fts, rowid, raw, final)
                VALUES ('delete', old.rowid, old.raw, old.final);
                INSERT INTO dictations_fts(rowid, raw, final)
                VALUES (new.rowid, new.raw, new.final);
            END;

            CREATE TABLE IF NOT EXISTS meetings (
                id TEXT PRIMARY KEY,
                file_path TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                date REAL NOT NULL,
                duration_seconds REAL NOT NULL,
                participants_json TEXT NOT NULL,
                preview TEXT NOT NULL,
                body_text TEXT NOT NULL,
                modified_at REAL NOT NULL,
                inode INTEGER NOT NULL,
                size INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_meetings_date ON meetings(date DESC);

            CREATE VIRTUAL TABLE IF NOT EXISTS meetings_fts USING fts5(
                title, participants_json, body_text,
                content='meetings', content_rowid='rowid',
                tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER IF NOT EXISTS meetings_ai AFTER INSERT ON meetings BEGIN
                INSERT INTO meetings_fts(rowid, title, participants_json, body_text)
                VALUES (new.rowid, new.title, new.participants_json, new.body_text);
            END;
            CREATE TRIGGER IF NOT EXISTS meetings_ad AFTER DELETE ON meetings BEGIN
                INSERT INTO meetings_fts(meetings_fts, rowid, title, participants_json, body_text)
                VALUES ('delete', old.rowid, old.title, old.participants_json, old.body_text);
            END;
            CREATE TRIGGER IF NOT EXISTS meetings_au AFTER UPDATE ON meetings BEGIN
                INSERT INTO meetings_fts(meetings_fts, rowid, title, participants_json, body_text)
                VALUES ('delete', old.rowid, old.title, old.participants_json, old.body_text);
                INSERT INTO meetings_fts(rowid, title, participants_json, body_text)
                VALUES (new.rowid, new.title, new.participants_json, new.body_text);
            END;

            CREATE TABLE IF NOT EXISTS quill_notes (
                id TEXT PRIMARY KEY,
                file_path TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                snippet TEXT NOT NULL,
                tags_json TEXT NOT NULL,
                body TEXT NOT NULL,
                is_pinned INTEGER NOT NULL DEFAULT 0,
                word_count INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                modified_at REAL NOT NULL,
                inode INTEGER NOT NULL,
                size INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_quill_notes_updated ON quill_notes(is_pinned DESC, updated_at DESC);

            CREATE VIRTUAL TABLE IF NOT EXISTS quill_notes_fts USING fts5(
                title, tags_json, body,
                content='quill_notes', content_rowid='rowid',
                tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER IF NOT EXISTS quill_notes_ai AFTER INSERT ON quill_notes BEGIN
                INSERT INTO quill_notes_fts(rowid, title, tags_json, body)
                VALUES (new.rowid, new.title, new.tags_json, new.body);
            END;
            CREATE TRIGGER IF NOT EXISTS quill_notes_ad AFTER DELETE ON quill_notes BEGIN
                INSERT INTO quill_notes_fts(quill_notes_fts, rowid, title, tags_json, body)
                VALUES ('delete', old.rowid, old.title, old.tags_json, old.body);
            END;
            CREATE TRIGGER IF NOT EXISTS quill_notes_au AFTER UPDATE ON quill_notes BEGIN
                INSERT INTO quill_notes_fts(quill_notes_fts, rowid, title, tags_json, body)
                VALUES ('delete', old.rowid, old.title, old.tags_json, old.body);
                INSERT INTO quill_notes_fts(rowid, title, tags_json, body)
                VALUES (new.rowid, new.title, new.tags_json, new.body);
            END;

            CREATE TABLE IF NOT EXISTS talon_captures (
                id TEXT PRIMARY KEY,
                captured_at REAL NOT NULL,
                capture_mode TEXT NOT NULL,
                source_app TEXT,
                source_bundle_id TEXT,
                window_title TEXT,
                pixel_width INTEGER NOT NULL DEFAULT 0,
                pixel_height INTEGER NOT NULL DEFAULT 0,
                scale_factor REAL NOT NULL DEFAULT 1.0,
                file_path TEXT,
                cache_path TEXT,
                was_copied INTEGER NOT NULL DEFAULT 0,
                was_saved INTEGER NOT NULL DEFAULT 0,
                annotation_text TEXT NOT NULL DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS idx_talon_captures_at ON talon_captures(captured_at DESC);

            CREATE VIRTUAL TABLE IF NOT EXISTS talon_captures_fts USING fts5(
                source_app, window_title, annotation_text, file_path,
                content='talon_captures', content_rowid='rowid',
                tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER IF NOT EXISTS talon_captures_ai AFTER INSERT ON talon_captures BEGIN
                INSERT INTO talon_captures_fts(rowid, source_app, window_title, annotation_text, file_path)
                VALUES (new.rowid, new.source_app, new.window_title, new.annotation_text, new.file_path);
            END;
            CREATE TRIGGER IF NOT EXISTS talon_captures_ad AFTER DELETE ON talon_captures BEGIN
                INSERT INTO talon_captures_fts(talon_captures_fts, rowid, source_app, window_title, annotation_text, file_path)
                VALUES ('delete', old.rowid, old.source_app, old.window_title, old.annotation_text, old.file_path);
            END;
            CREATE TRIGGER IF NOT EXISTS talon_captures_au AFTER UPDATE ON talon_captures BEGIN
                INSERT INTO talon_captures_fts(talon_captures_fts, rowid, source_app, window_title, annotation_text, file_path)
                VALUES ('delete', old.rowid, old.source_app, old.window_title, old.annotation_text, old.file_path);
                INSERT INTO talon_captures_fts(rowid, source_app, window_title, annotation_text, file_path)
                VALUES (new.rowid, new.source_app, new.window_title, new.annotation_text, new.file_path);
            END;

            CREATE TABLE IF NOT EXISTS active_state (
                key TEXT PRIMARY KEY,
                payload_json TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            """)

        try executeSQL(
            db: db,
            sql: """
                INSERT INTO schema_meta (key, value) VALUES ('\(schemaVersionKey)', '\(schemaVersion)')
                ON CONFLICT(key) DO UPDATE SET value = excluded.value;
                """
        )
    }

    // MARK: - Internal Helpers

    private func requireDB() throws -> OpaquePointer {
        try ensureFreshConnectionLocked()
        guard let db else {
            throw ContextIndexError.openFailed(path: databaseURL.path, message: "Database is closed")
        }
        return db
    }

    private func fileCacheLocked(table: String, db: OpaquePointer) -> [String: FileStatStamp] {
        var result: [String: FileStatStamp] = [:]
        try? queryRows(
            db: db,
            sql: "SELECT file_path, inode, size, mtime_ns FROM \(table);",
            bind: nil,
            row: { stmt in
                let path = columnString(stmt, 0)
                let inode = UInt64(bitPattern: sqlite3_column_int64(stmt, 1))
                let size = sqlite3_column_int64(stmt, 2)
                let mtimeNs = sqlite3_column_int64(stmt, 3)
                result[path] = FileStatStamp(inode: inode, size: size, mtimeNs: mtimeNs)
            }
        )
        return result
    }

    private func deleteRowsNotInPathsLocked(
        table: String,
        column: String,
        keepPaths: Set<String>,
        db: OpaquePointer
    ) throws {
        var stale: [String] = []
        try queryRows(
            db: db,
            sql: "SELECT \(column) FROM \(table);",
            bind: nil,
            row: { stmt in
                let path = columnString(stmt, 0)
                if !keepPaths.contains(path) {
                    stale.append(path)
                }
            }
        )
        guard !stale.isEmpty else { return }

        try withTransaction(db: db) {
            let stmt = try prepare(db: db, sql: "DELETE FROM \(table) WHERE \(column) = ?;")
            defer { sqlite3_finalize(stmt) }
            for path in stale {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, 1, path)
                let rc = sqlite3_step(stmt)
                if rc != SQLITE_DONE {
                    throw ContextIndexError.stepFailed(message: lastError(db))
                }
            }
        }
    }

    private func withTransaction(db: OpaquePointer, _ body: () throws -> Void) throws {
        try Self.executeSQL(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            try body()
            try Self.executeSQL(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeSQL(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    private static func executeSQL(db: OpaquePointer, sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        if rc != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errorMessage)
            throw ContextIndexError.executionFailed(message: message)
        }
    }

    private func executeSQL(db: OpaquePointer, sql: String) throws {
        try Self.executeSQL(db: db, sql: sql)
    }

    private func prepare(db: OpaquePointer, sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw ContextIndexError.prepareFailed(message: lastError(db))
        }
        return stmt
    }

    private func executeStatement(
        db: OpaquePointer,
        sql: String,
        bind: ((OpaquePointer) -> Void)?
    ) throws {
        let stmt = try prepare(db: db, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE {
            throw ContextIndexError.stepFailed(message: lastError(db))
        }
    }

    private func queryRows(
        db: OpaquePointer,
        sql: String,
        bind: ((OpaquePointer) -> Void)?,
        row: (OpaquePointer) -> Void
    ) throws {
        let stmt = try prepare(db: db, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                row(stmt)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw ContextIndexError.stepFailed(message: lastError(db))
            }
        }
    }

    private func querySingleOptionalString(
        db: OpaquePointer,
        sql: String,
        bind: ((OpaquePointer) -> Void)?
    ) throws -> String? {
        var result: String?
        try queryRows(db: db, sql: sql, bind: bind) { stmt in
            if result == nil {
                result = columnOptionalString(stmt, 0)
            }
        }
        return result
    }

    private func querySingleInt64(db: OpaquePointer, sql: String) -> Int64 {
        var value: Int64 = 0
        try? queryRows(db: db, sql: sql, bind: nil) { stmt in
            value = sqlite3_column_int64(stmt, 0)
        }
        return value
    }

    private func lastError(_ db: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(db))
    }

    private static func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }

    private static func columnOptionalString(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    private func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        Self.columnString(stmt, index)
    }

    private func columnOptionalString(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        Self.columnOptionalString(stmt, index)
    }

    private static func readDictation(_ stmt: OpaquePointer) -> IndexedDictation {
        IndexedDictation(
            id: columnString(stmt, 0),
            timestamp: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
            raw: columnString(stmt, 2),
            afterDictionary: columnOptionalString(stmt, 3),
            final: columnString(stmt, 4),
            language: columnOptionalString(stmt, 5),
            speechModel: columnOptionalString(stmt, 6),
            cleanupModel: columnOptionalString(stmt, 7),
            wasCleaned: sqlite3_column_int(stmt, 8) != 0,
            sourceApp: columnOptionalString(stmt, 9),
            sourceBundleID: columnOptionalString(stmt, 10)
        )
    }

    private static func readMeetingSummary(_ stmt: OpaquePointer, snippetColumn: Int32?) -> IndexedMeetingSummary {
        let participantsJSON = columnString(stmt, 5)
        let snippet = snippetColumn.flatMap { columnOptionalString(stmt, $0) }
        return IndexedMeetingSummary(
            id: columnString(stmt, 0),
            filePath: columnString(stmt, 1),
            title: columnString(stmt, 2),
            date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
            durationSeconds: sqlite3_column_double(stmt, 4),
            participants: decodeStringArray(participantsJSON),
            preview: columnString(stmt, 6),
            modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)),
            snippet: snippet
        )
    }

    private static func readQuillNote(_ stmt: OpaquePointer, includeBody: Bool) -> IndexedQuillNote {
        let tagsJSON = columnString(stmt, 4)
        let body = includeBody ? columnOptionalString(stmt, 10) : nil
        return IndexedQuillNote(
            id: columnString(stmt, 0),
            filePath: columnString(stmt, 1),
            title: columnString(stmt, 2),
            snippet: columnString(stmt, 3),
            tags: decodeStringArray(tagsJSON),
            isPinned: sqlite3_column_int(stmt, 5) != 0,
            wordCount: Int(sqlite3_column_int64(stmt, 6)),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
            modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)),
            body: body
        )
    }

    private static func readTalonCapture(_ stmt: OpaquePointer) -> TalonCaptureRecord {
        TalonCaptureRecord(
            id: columnString(stmt, 0),
            capturedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
            captureMode: columnString(stmt, 2),
            sourceApp: columnOptionalString(stmt, 3),
            sourceBundleID: columnOptionalString(stmt, 4),
            windowTitle: columnOptionalString(stmt, 5),
            pixelWidth: Int(sqlite3_column_int64(stmt, 6)),
            pixelHeight: Int(sqlite3_column_int64(stmt, 7)),
            scaleFactor: sqlite3_column_double(stmt, 8),
            filePath: columnOptionalString(stmt, 9),
            cachePath: columnOptionalString(stmt, 10),
            wasCopied: sqlite3_column_int(stmt, 11) != 0,
            wasSaved: sqlite3_column_int(stmt, 12) != 0,
            annotationText: columnString(stmt, 13)
        )
    }

    private static func encodeStringArray(_ values: [String]) -> String {
        guard let data = try? JSONEncoder().encode(values),
              let text = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return text
    }

    private static func decodeStringArray(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let values = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return values
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from json: String) -> T? {
        guard let data = json.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    private static func enforceSecurePermissions(for databaseURL: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = databaseURL.path + suffix
            if fm.fileExists(atPath: path) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
    }

    private static func databaseSizeBytes(for databaseURL: URL) -> Int64 {
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            var st = Darwin.stat()
            if stat(databaseURL.path + suffix, &st) == 0 {
                total += Int64(st.st_size)
            }
        }
        return total
    }
}
