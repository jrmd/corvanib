import Darwin
import Foundation

/// Model Context Protocol (MCP) server exposing Corvanib's local context index over JSON-RPC 2.0.
public final class MCPServer: @unchecked Sendable {
    public static let serverName = "corvanib-mcp"
    public static let serverVersion = "1.0.0"
    public static let supportedProtocolVersions = ["2025-03-26", "2024-11-05"]

    private let contextLock = NSLock()
    private let storeProvider: @Sendable () throws -> ContextIndexStore
    private let syncerProvider: @Sendable (ContextIndexStore) -> ContextIndexSyncer
    private var cachedStore: ContextIndexStore?
    private var cachedSyncer: ContextIndexSyncer?

    public let privacyConfigURL: URL
    public let ignorePrivacyConfig: Bool
    public let meetingStore: MeetingStore
    public let noteStore: NoteStore
    public let notesDirectory: URL
    public let meetingsDirectory: URL

    /// Currently opened `ContextIndexStore`, or `nil` if lazy initialization has not run yet.
    public var store: ContextIndexStore? {
        contextLock.withLock { cachedStore }
    }

    /// Currently opened `ContextIndexSyncer`, or `nil` if lazy initialization has not run yet.
    public var syncer: ContextIndexSyncer? {
        contextLock.withLock { cachedSyncer }
    }

    private let nowProvider: () -> Date
    private let calendar: Calendar
    private let fileManager: FileManager
    private let responseEncoder: JSONEncoder
    private let toolEncoder: JSONEncoder
    private let requestDecoder: JSONDecoder

    public init(
        store: ContextIndexStore,
        syncer: ContextIndexSyncer,
        privacyConfigURL: URL = AppStorage.shared.mcpConfigURL(),
        ignorePrivacyConfig: Bool = false,
        meetingStore: MeetingStore? = nil,
        noteStore: NoteStore? = nil,
        meetingsDirectory: URL? = nil,
        notesDirectory: URL? = nil,
        calendar: Calendar = .current,
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init
    ) {
        self.storeProvider = { store }
        self.syncerProvider = { _ in syncer }
        self.cachedStore = store
        self.cachedSyncer = syncer
        self.privacyConfigURL = privacyConfigURL
        self.ignorePrivacyConfig = ignorePrivacyConfig
        let resolvedMeetingsDir = meetingsDirectory ?? syncer.meetingsDirectory
        let resolvedNotesDir = notesDirectory ?? syncer.notesDirectory
        self.meetingsDirectory = resolvedMeetingsDir
        self.notesDirectory = resolvedNotesDir
        self.meetingStore = meetingStore ?? MeetingStore(defaultDirectory: resolvedMeetingsDir, fileManager: fileManager)
        self.noteStore = noteStore ?? NoteStore(defaultDirectory: resolvedNotesDir, fileManager: fileManager)
        self.calendar = calendar
        self.fileManager = fileManager
        self.nowProvider = now

        let responseEncoder = JSONEncoder()
        responseEncoder.outputFormatting = [.withoutEscapingSlashes]
        self.responseEncoder = responseEncoder

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let toolEncoder = JSONEncoder()
        toolEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        toolEncoder.keyEncodingStrategy = .convertToSnakeCase
        toolEncoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(isoFormatter.string(from: date))
        }
        self.toolEncoder = toolEncoder

        self.requestDecoder = JSONDecoder()
    }

    /// Initializes an `MCPServer` that defers opening `ContextIndexStore` and `ContextIndexSyncer`
    /// until the first authorized `tools/call` (preventing empty DB creation when MCP is disabled).
    public init(
        storeProvider: @escaping @Sendable () throws -> ContextIndexStore,
        syncerProvider: @escaping @Sendable (ContextIndexStore) -> ContextIndexSyncer,
        privacyConfigURL: URL = AppStorage.shared.mcpConfigURL(),
        ignorePrivacyConfig: Bool = false,
        meetingStore: MeetingStore? = nil,
        noteStore: NoteStore? = nil,
        meetingsDirectory: URL,
        notesDirectory: URL,
        calendar: Calendar = .current,
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init
    ) {
        self.storeProvider = storeProvider
        self.syncerProvider = syncerProvider
        self.cachedStore = nil
        self.cachedSyncer = nil
        self.privacyConfigURL = privacyConfigURL
        self.ignorePrivacyConfig = ignorePrivacyConfig
        self.meetingsDirectory = meetingsDirectory
        self.notesDirectory = notesDirectory
        self.meetingStore = meetingStore ?? MeetingStore(defaultDirectory: meetingsDirectory, fileManager: fileManager)
        self.noteStore = noteStore ?? NoteStore(defaultDirectory: notesDirectory, fileManager: fileManager)
        self.calendar = calendar
        self.fileManager = fileManager
        self.nowProvider = now

        let responseEncoder = JSONEncoder()
        responseEncoder.outputFormatting = [.withoutEscapingSlashes]
        self.responseEncoder = responseEncoder

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let toolEncoder = JSONEncoder()
        toolEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        toolEncoder.keyEncodingStrategy = .convertToSnakeCase
        toolEncoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(isoFormatter.string(from: date))
        }
        self.toolEncoder = toolEncoder

        self.requestDecoder = JSONDecoder()
    }

    private func resolveContext() throws -> (store: ContextIndexStore, syncer: ContextIndexSyncer) {
        try contextLock.withLock {
            if let cachedStore, let cachedSyncer {
                return (cachedStore, cachedSyncer)
            }
            let openedStore = try storeProvider()
            let openedSyncer = syncerProvider(openedStore)
            self.cachedStore = openedStore
            self.cachedSyncer = openedSyncer
            return (openedStore, openedSyncer)
        }
    }

    // MARK: - Transport Entry Points

    /// Parses one newline-delimited JSON-RPC 2.0 message and returns a compact single-line JSON response,
    /// or `nil` for blank lines and notifications.
    public func handleLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8) else {
            return encodeResponse(.failure(id: .null, code: JSONRPCErrorObject.parseError, message: "Invalid UTF-8 input"))
        }

        let request: JSONRPCRequest
        do {
            request = try requestDecoder.decode(JSONRPCRequest.self, from: data)
        } catch {
            return encodeResponse(.failure(id: .null, code: JSONRPCErrorObject.parseError, message: "Parse error: \(error.localizedDescription)"))
        }

        guard let response = handleRequest(request) else {
            return nil
        }
        return encodeResponse(response)
    }

    /// Handles a decoded JSON-RPC 2.0 request. Returns `nil` for notifications (`id == nil`).
    public func handleRequest(_ request: JSONRPCRequest) -> JSONRPCResponse? {
        if request.jsonrpc != "2.0" || request.method.isEmpty {
            guard let id = request.id else { return nil }
            return .failure(id: id, code: JSONRPCErrorObject.invalidRequest, message: "Invalid JSON-RPC 2.0 request")
        }

        if request.isNotification {
            // Notifications (including `notifications/initialized`) MUST NOT produce a response.
            return nil
        }

        let id = request.id!
        switch request.method {
        case "initialize":
            return .success(id: id, result: handleInitialize(params: request.params))
        case "ping":
            return .success(id: id, result: .object([:]))
        case "tools/list":
            return .success(id: id, result: handleToolsList())
        case "tools/call":
            return .success(id: id, result: handleToolsCall(params: request.params))
        default:
            return .failure(id: id, code: JSONRPCErrorObject.methodNotFound, message: "Method not found: \(request.method)")
        }
    }

    // MARK: - Protocol Methods

    private func handleInitialize(params: [String: JSONValue]?) -> JSONValue {
        let requested = params?["protocolVersion"]?.stringValue
        let negotiated: String
        if let requested, Self.supportedProtocolVersions.contains(requested) {
            negotiated = requested
        } else {
            negotiated = Self.supportedProtocolVersions[0]
        }

        return .object([
            "protocolVersion": .string(negotiated),
            "capabilities": .object([
                "tools": .object([:])
            ]),
            "serverInfo": .object([
                "name": .string(Self.serverName),
                "version": .string(Self.serverVersion)
            ])
        ])
    }

    private func handleToolsList() -> JSONValue {
        let tools = Self.toolDefinitions.map { def -> JSONValue in
            .object([
                "name": .string(def.name),
                "description": .string(def.description),
                "inputSchema": def.inputSchema
            ])
        }
        return .object(["tools": .array(tools)])
    }

    private func handleToolsCall(params: [String: JSONValue]?) -> JSONValue {
        guard let name = params?["name"]?.stringValue, !name.isEmpty else {
            return MCPToolResult.text("Missing required 'name' parameter for tools/call.", isError: true)
        }
        let arguments = params?["arguments"]?.objectValue ?? [:]

        let config = currentPrivacyConfig()
        guard config.enabled else {
            return MCPToolResult.text(
                "Corvanib MCP access is currently disabled. Enable it in Corvanib Settings -> Labs -> AI Agents (MCP).",
                isError: true
            )
        }

        let context: (store: ContextIndexStore, syncer: ContextIndexSyncer)
        do {
            context = try resolveContext()
            try context.syncer.syncIfStale()
        } catch {
            return MCPToolResult.text("Failed to refresh local context index: \(error.localizedDescription)", isError: true)
        }

        switch name {
        case "get_active_context":
            return callGetActiveContext(store: context.store, arguments: arguments, config: config)
        case "search_meetings":
            guard config.allowMeetings else {
                return moduleDisabledError("Meetings", setting: "allowMeetings")
            }
            return callSearchMeetings(store: context.store, arguments: arguments)
        case "get_meeting_transcript":
            guard config.allowMeetings else {
                return moduleDisabledError("Meetings", setting: "allowMeetings")
            }
            return callGetMeetingTranscript(store: context.store, arguments: arguments)
        case "get_recent_dictations":
            guard config.allowDictations else {
                return moduleDisabledError("Dictations", setting: "allowDictations")
            }
            return callGetRecentDictations(store: context.store, arguments: arguments)
        case "get_recent_talon_captures":
            guard config.allowTalonCaptures else {
                return moduleDisabledError("Talon captures", setting: "allowTalonCaptures")
            }
            return callGetRecentTalonCaptures(store: context.store, arguments: arguments)
        case "list_quill_notes":
            guard config.allowQuillNotes else {
                return moduleDisabledError("Quill notes", setting: "allowQuillNotes")
            }
            return callListQuillNotes(store: context.store, arguments: arguments)
        case "create_quill_note":
            guard config.allowQuillNotes else {
                return moduleDisabledError("Quill notes", setting: "allowQuillNotes")
            }
            guard config.allowQuillWrites else {
                return MCPToolResult.text(
                    "Creating Quill notes via MCP is disabled in Corvanib Settings -> Labs -> AI Agents (MCP) (allowQuillWrites).",
                    isError: true
                )
            }
            return callCreateQuillNote(store: context.store, arguments: arguments)
        default:
            return MCPToolResult.text("Unknown tool: \(name)", isError: true)
        }
    }

    // MARK: - Tool Implementations

    private func callGetActiveContext(store: ContextIndexStore, arguments: [String: JSONValue], config: MCPPrivacyConfig) -> JSONValue {
        let rawWindow = arguments["window_minutes"]?.intValue ?? 5
        let windowMinutes = min(max(rawWindow, 1), 120)
        let now = nowProvider()
        let since = now.addingTimeInterval(-TimeInterval(windowMinutes * 60))

        var disabledModules: [String] = []
        let activeMeeting: ActiveMeetingSnapshot?
        if config.allowMeetings {
            activeMeeting = store.activeMeeting(maxAgeSeconds: 30, now: now)
        } else {
            activeMeeting = nil
            disabledModules.append("meetings")
        }

        let activeQuillNote: ActiveQuillSnapshot?
        if config.allowQuillNotes {
            activeQuillNote = store.activeQuillNote(maxAgeSeconds: nil, now: now)
        } else {
            activeQuillNote = nil
            disabledModules.append("quill_notes")
        }

        let recentDictations: [IndexedDictation]?
        if config.allowDictations {
            recentDictations = store.searchDictations(query: nil, since: since, limit: 20)
        } else {
            recentDictations = nil
            disabledModules.append("dictations")
        }

        let recentTalonCaptures: [TalonCaptureRecord]?
        if config.allowTalonCaptures {
            recentTalonCaptures = store.searchTalonCaptures(query: nil, since: since, limit: 10)
        } else {
            recentTalonCaptures = nil
            disabledModules.append("talon_captures")
        }

        struct ActiveContextPayload: Encodable {
            let generatedAt: Date
            let windowMinutes: Int
            let activeMeeting: ActiveMeetingSnapshot?
            let activeQuillNote: ActiveQuillSnapshot?
            let recentDictations: [IndexedDictation]?
            let recentTalonCaptures: [TalonCaptureRecord]?
            let disabledModules: [String]
        }

        let payload = ActiveContextPayload(
            generatedAt: now,
            windowMinutes: windowMinutes,
            activeMeeting: activeMeeting,
            activeQuillNote: activeQuillNote,
            recentDictations: recentDictations,
            recentTalonCaptures: recentTalonCaptures,
            disabledModules: disabledModules
        )
        return encodeToolPayload(payload)
    }

    private func callSearchMeetings(store: ContextIndexStore, arguments: [String: JSONValue]) -> JSONValue {
        let query = arguments["query"]?.stringValue
        let limit = min(max(arguments["limit"]?.intValue ?? 10, 1), 100)
        let since: Date?
        do {
            since = try parseOptionalSince(arguments["since"])
        } catch {
            return MCPToolResult.text(error.localizedDescription, isError: true)
        }

        let meetings = store.searchMeetings(query: query, since: since, limit: limit)
        struct Payload: Encodable {
            let count: Int
            let meetings: [IndexedMeetingSummary]
        }
        return encodeToolPayload(Payload(count: meetings.count, meetings: meetings))
    }

    private func callGetMeetingTranscript(store: ContextIndexStore, arguments: [String: JSONValue]) -> JSONValue {
        guard let id = arguments["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else {
            return MCPToolResult.text("Missing required 'id' parameter.", isError: true)
        }

        guard let match = store.getMeeting(idOrPath: id) else {
            return MCPToolResult.text("Meeting not found for id: \(id)", isError: true)
        }

        let fileURL = URL(fileURLWithPath: match.summary.filePath)
        let markdown: String
        if fileManager.fileExists(atPath: fileURL.path),
           let fromDisk = try? meetingStore.loadRawMarkdown(at: fileURL) {
            markdown = fromDisk
        } else {
            markdown = match.bodyText
        }

        struct Payload: Encodable {
            let meeting: IndexedMeetingSummary
            let markdown: String
        }
        return encodeToolPayload(Payload(meeting: match.summary, markdown: markdown))
    }

    private func callGetRecentDictations(store: ContextIndexStore, arguments: [String: JSONValue]) -> JSONValue {
        let query = arguments["query"]?.stringValue
        let limit = min(max(arguments["limit"]?.intValue ?? 20, 1), 200)
        let since: Date?
        do {
            since = try parseOptionalSince(arguments["since"])
        } catch {
            return MCPToolResult.text(error.localizedDescription, isError: true)
        }

        let dictations = store.searchDictations(query: query, since: since, limit: limit)
        struct Payload: Encodable {
            let count: Int
            let dictations: [IndexedDictation]
        }
        return encodeToolPayload(Payload(count: dictations.count, dictations: dictations))
    }

    private func callGetRecentTalonCaptures(store: ContextIndexStore, arguments: [String: JSONValue]) -> JSONValue {
        let query = arguments["query"]?.stringValue
        let limit = min(max(arguments["limit"]?.intValue ?? 10, 1), 100)

        let captures = store.searchTalonCaptures(query: query, since: nil, limit: limit)
        struct Payload: Encodable {
            let count: Int
            let captures: [TalonCaptureRecord]
        }
        return encodeToolPayload(Payload(count: captures.count, captures: captures))
    }

    private func callListQuillNotes(store: ContextIndexStore, arguments: [String: JSONValue]) -> JSONValue {
        let query = arguments["query"]?.stringValue
        let tag = arguments["tag"]?.stringValue
        let limit = min(max(arguments["limit"]?.intValue ?? 20, 1), 200)
        let includeBody = arguments["include_body"]?.boolValue ?? false

        let notes = store.searchQuillNotes(query: query, tag: tag, limit: limit, includeBody: includeBody)
        struct Payload: Encodable {
            let count: Int
            let notes: [IndexedQuillNote]
        }
        return encodeToolPayload(Payload(count: notes.count, notes: notes))
    }

    private func callCreateQuillNote(store: ContextIndexStore, arguments: [String: JSONValue]) -> JSONValue {
        guard let rawTitle = arguments["title"]?.stringValue else {
            return MCPToolResult.text("Missing required string 'title' parameter.", isError: true)
        }
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return MCPToolResult.text("'title' must not be empty.", isError: true)
        }
        guard let body = arguments["body"]?.stringValue else {
            return MCPToolResult.text("Missing required string 'body' parameter.", isError: true)
        }
        let tags = arguments["tags"]?.stringArrayValue ?? []
        let isPinned = arguments["is_pinned"]?.boolValue ?? false
        let now = nowProvider()

        do {
            let saved: NoteDocument
            if noteStore.directory.standardizedFileURL == notesDirectory.standardizedFileURL {
                saved = try noteStore.createNote(title: title, body: body, isPinned: isPinned, tags: tags, now: now)
            } else {
                try fileManager.createDirectory(at: notesDirectory, withIntermediateDirectories: true)
                let targetURL = noteStore.uniqueFileURL(forTitle: title, in: notesDirectory)
                let doc = NoteDocument(
                    title: title,
                    body: body,
                    createdAt: now,
                    updatedAt: now,
                    isPinned: isPinned,
                    tags: tags,
                    fileURL: targetURL
                )
                saved = try noteStore.save(doc)
            }

            if let fileURL = saved.fileURL {
                let stamp = statRegularFile(at: fileURL.path) ?? FileStatStamp(inode: 0, size: 0, mtimeNs: Int64(now.timeIntervalSince1970 * 1_000_000_000))
                let modifiedAt = Date(timeIntervalSince1970: Double(stamp.mtimeNs) / 1_000_000_000.0)
                let indexed = IndexedQuillNote(
                    id: saved.id.uuidString,
                    filePath: fileURL.path,
                    title: saved.title,
                    snippet: saved.previewSnippet,
                    tags: saved.tags,
                    isPinned: saved.isPinned,
                    wordCount: saved.wordCount,
                    createdAt: saved.createdAt,
                    updatedAt: saved.updatedAt,
                    modifiedAt: modifiedAt,
                    body: saved.body
                )
                try store.upsertQuillNote(indexed, inode: stamp.inode, size: stamp.size, mtimeNs: stamp.mtimeNs)
            }

            struct CreatedPayload: Encodable {
                let id: String
                let title: String
                let filePath: String
                let tags: [String]
                let isPinned: Bool
                let wordCount: Int
                let createdAt: Date
                let updatedAt: Date
            }
            let payload = CreatedPayload(
                id: saved.id.uuidString,
                title: saved.title,
                filePath: saved.fileURL?.path ?? "",
                tags: saved.tags,
                isPinned: saved.isPinned,
                wordCount: saved.wordCount,
                createdAt: saved.createdAt,
                updatedAt: saved.updatedAt
            )
            return encodeToolPayload(payload)
        } catch {
            return MCPToolResult.text("Failed to create Quill note: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Since Parser

    /// Parses flexible `since` strings: ISO-8601 (with/without fractional seconds), `YYYY-MM-DD`, `"today"`,
    /// or relative durations like `"15m"`, `"24h"`, `"7d"`, `"30d"`.
    public static func parseSince(_ raw: String, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        if lower == "today" {
            return calendar.startOfDay(for: now)
        }

        // Relative duration: e.g. 15m, 24h, 7d, 30d
        if let last = lower.last, let unitSeconds = relativeUnitSeconds(for: last) {
            let numberPart = lower.dropLast().trimmingCharacters(in: .whitespaces)
            if let amount = Double(numberPart), amount >= 0, amount.isFinite {
                return now.addingTimeInterval(-amount * unitSeconds)
            }
        }

        // YYYY-MM-DD
        if trimmed.count == 10 {
            let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 3,
               parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
               let year = Int(parts[0]),
               let month = Int(parts[1]),
               let day = Int(parts[2]),
               (1...12).contains(month),
               (1...31).contains(day) {
                var components = DateComponents()
                components.calendar = calendar
                components.timeZone = calendar.timeZone
                components.year = year
                components.month = month
                components.day = day
                if let date = calendar.date(from: components) {
                    return date
                }
            }
        }

        // ISO-8601 with or without fractional seconds
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }

        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        if let date = whole.date(from: trimmed) {
            return date
        }

        return nil
    }

    private static func relativeUnitSeconds(for unit: Character) -> TimeInterval? {
        switch unit {
        case "s": return 1
        case "m": return 60
        case "h": return 3_600
        case "d": return 86_400
        case "w": return 604_800
        default: return nil
        }
    }

    private func parseOptionalSince(_ value: JSONValue?) throws -> Date? {
        guard let value, !value.isNull else { return nil }
        guard let raw = value.stringValue else {
            throw NSError(
                domain: "CorvanibMCP",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "'since' must be a string (ISO-8601, YYYY-MM-DD, \"today\", or relative duration like \"24h\" or \"7d\")."]
            )
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let parsed = Self.parseSince(trimmed, now: nowProvider(), calendar: calendar) else {
            throw NSError(
                domain: "CorvanibMCP",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Invalid 'since' value '\(raw)'. Expected ISO-8601, YYYY-MM-DD, \"today\", or relative duration like \"15m\", \"24h\", \"7d\", \"30d\"."]
            )
        }
        return parsed
    }

    // MARK: - Helpers

    private func currentPrivacyConfig() -> MCPPrivacyConfig {
        if ignorePrivacyConfig {
            return MCPPrivacyConfig(
                enabled: true,
                allowDictations: true,
                allowMeetings: true,
                allowTalonCaptures: true,
                allowQuillNotes: true,
                allowQuillWrites: true
            )
        }
        return MCPPrivacyConfig.load(from: privacyConfigURL)
    }

    private func moduleDisabledError(_ label: String, setting: String) -> JSONValue {
        MCPToolResult.text(
            "\(label) access is disabled in Corvanib Settings -> Labs -> AI Agents (MCP) (\(setting)).",
            isError: true
        )
    }

    private func encodeToolPayload<T: Encodable>(_ payload: T) -> JSONValue {
        do {
            let data = try toolEncoder.encode(payload)
            let text = String(data: data, encoding: .utf8) ?? "{}"
            return MCPToolResult.text(text, isError: false)
        } catch {
            return MCPToolResult.text("Failed to encode tool result: \(error.localizedDescription)", isError: true)
        }
    }

    private func encodeResponse(_ response: JSONRPCResponse) -> String {
        guard let data = try? responseEncoder.encode(response),
              let rendered = String(data: data, encoding: .utf8) else {
            return "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Failed to encode response\"}}"
        }
        return rendered
    }

    private func statRegularFile(at path: String) -> FileStatStamp? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let mtimeNs = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return FileStatStamp(inode: UInt64(st.st_ino), size: Int64(st.st_size), mtimeNs: mtimeNs)
    }

    // MARK: - Tool Schemas

    public static let toolDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "get_active_context",
            description: "Returns Corvanib's current active context: live Conspiracy meeting snapshot (if recording), active Quill note, recent dictations, and recent Talon captures within the requested time window. Disabled modules are omitted and listed in disabled_modules.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "window_minutes": [
                        "type": "integer",
                        "description": "Lookback window in minutes (default 5, clamped 1..120).",
                        "default": 5,
                        "minimum": 1,
                        "maximum": 120
                    ]
                ],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "search_meetings",
            description: "Searches saved Conspiracy meeting transcripts by full-text query and/or date filter, returning summaries with matching snippets.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Optional full-text search query across title, participants, and transcript body."
                    ],
                    "since": [
                        "type": "string",
                        "description": "Optional lower bound date filter: ISO-8601, YYYY-MM-DD, \"today\", or relative duration (e.g. \"24h\", \"7d\", \"30d\")."
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "Maximum number of meetings to return (default 10).",
                        "default": 10,
                        "minimum": 1,
                        "maximum": 100
                    ]
                ],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "get_meeting_transcript",
            description: "Loads the full Markdown transcript of a Conspiracy meeting by meeting ID or file path.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "id": [
                        "type": "string",
                        "description": "Meeting ID or file path returned by search_meetings."
                    ]
                ],
                "required": ["id"],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "get_recent_dictations",
            description: "Searches or lists recent voice dictations from Corvanib's local dictation log.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "limit": [
                        "type": "integer",
                        "description": "Maximum number of dictations to return (default 20).",
                        "default": 20,
                        "minimum": 1,
                        "maximum": 200
                    ],
                    "query": [
                        "type": "string",
                        "description": "Optional full-text query across raw and final dictation text."
                    ],
                    "since": [
                        "type": "string",
                        "description": "Optional lower bound date filter: ISO-8601, YYYY-MM-DD, \"today\", or relative duration (e.g. \"15m\", \"24h\", \"7d\")."
                    ]
                ],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "get_recent_talon_captures",
            description: "Searches or lists recent Talon screenshot captures with source app, window title, dimensions, annotations, and local PNG file/cache paths.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "limit": [
                        "type": "integer",
                        "description": "Maximum number of captures to return (default 10).",
                        "default": 10,
                        "minimum": 1,
                        "maximum": 100
                    ],
                    "query": [
                        "type": "string",
                        "description": "Optional full-text query across source app, window title, annotation text, and file path."
                    ]
                ],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "list_quill_notes",
            description: "Searches or lists Quill Markdown notes by full-text query and/or tag. Set include_body to true to return full note contents.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Optional full-text search query across title, tags, and body."
                    ],
                    "tag": [
                        "type": "string",
                        "description": "Optional tag filter (leading # is ignored)."
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "Maximum number of notes to return (default 20).",
                        "default": 20,
                        "minimum": 1,
                        "maximum": 200
                    ],
                    "include_body": [
                        "type": "boolean",
                        "description": "Include full Markdown body text for each returned note (default false).",
                        "default": false
                    ]
                ],
                "additionalProperties": false
            ]
        ),
        MCPToolDefinition(
            name: "create_quill_note",
            description: "Creates a new Quill Markdown note atomically on disk and indexes it immediately.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "title": [
                        "type": "string",
                        "description": "Note title (must not be empty)."
                    ],
                    "body": [
                        "type": "string",
                        "description": "Markdown note body."
                    ],
                    "tags": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional list of tags."
                    ],
                    "is_pinned": [
                        "type": "boolean",
                        "description": "Pin the note in Quill (default false).",
                        "default": false
                    ]
                ],
                "required": ["title", "body"],
                "additionalProperties": false
            ]
        )
    ]
}
