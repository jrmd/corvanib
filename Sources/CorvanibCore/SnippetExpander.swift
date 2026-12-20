import Foundation

/// Expands dynamic tokens inside voice snippet replacements in a single non-cascading pass.
public enum SnippetExpander {
    public enum Token: String, CaseIterable, Identifiable, Sendable {
        case date
        case time
        case datetime
        case weekday

        public var id: String { rawValue }
        public var placeholder: String { "{{\(rawValue)}}" }

        public var displayName: String {
            switch self {
            case .date: "Date"
            case .time: "Time"
            case .datetime: "Date & Time"
            case .weekday: "Weekday"
            }
        }

        public func resolve(date: Date = Date(), locale: Locale = .current, timeZone: TimeZone = .current) -> String {
            SnippetExpander.resolve(self, date: date, locale: locale, timeZone: timeZone)
        }
    }

    /// Replaces supported `{{token}}` placeholders once from left to right.
    /// Unknown or malformed placeholders and multi-line text are preserved verbatim.
    public static func expand(
        _ template: String,
        date: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        guard template.contains("{{") else { return template }
        var output = ""
        output.reserveCapacity(template.count)
        var cursor = template.startIndex
        var resolvedCache: [Token: String] = [:]

        while cursor < template.endIndex {
            guard let open = template.range(of: "{{", range: cursor..<template.endIndex) else {
                output.append(contentsOf: template[cursor...])
                break
            }
            output.append(contentsOf: template[cursor..<open.lowerBound])
            guard let close = template.range(of: "}}", range: open.upperBound..<template.endIndex) else {
                output.append(contentsOf: template[open.lowerBound...])
                break
            }
            let rawName = template[open.upperBound..<close.lowerBound]
            // Avoid swallowing nested `{{` if an earlier `{{` was never closed before a real token.
            if let nestedOpen = rawName.range(of: "{{") {
                let literalEnd = template.index(open.upperBound, offsetBy: rawName.distance(from: rawName.startIndex, to: nestedOpen.lowerBound))
                output.append(contentsOf: template[open.lowerBound..<literalEnd])
                cursor = literalEnd
                continue
            }
            let normalized = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let token = Token(rawValue: normalized) {
                let value = resolvedCache[token] ?? {
                    let computed = resolve(token, date: date, locale: locale, timeZone: timeZone)
                    resolvedCache[token] = computed
                    return computed
                }()
                output.append(value)
            } else {
                output.append(contentsOf: template[open.lowerBound..<close.upperBound])
            }
            cursor = close.upperBound
        }
        return output
    }

    private struct FormatterKey: Hashable {
        let token: Token
        let localeID: String
        let timeZoneID: String
    }

    private static let formatterLock = NSLock()
    private static var formatterCache: [FormatterKey: DateFormatter] = [:]

    public static func resolve(
        _ token: Token,
        date: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let key = FormatterKey(token: token, localeID: locale.identifier, timeZoneID: timeZone.identifier)
        let formatted: String = formatterLock.withLock {
            let formatter: DateFormatter
            if let cached = formatterCache[key] {
                formatter = cached
            } else {
                let created = DateFormatter()
                created.locale = locale
                created.timeZone = timeZone
                switch token {
                case .date:
                    created.dateStyle = .medium
                    created.timeStyle = .none
                case .time:
                    created.dateStyle = .none
                    created.timeStyle = .short
                case .datetime:
                    created.dateStyle = .medium
                    created.timeStyle = .short
                case .weekday:
                    created.setLocalizedDateFormatFromTemplate("EEEE")
                }
                if formatterCache.count >= 64 { formatterCache.removeAll(keepingCapacity: true) }
                formatterCache[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
        return normalizeSpaces(formatted)
    }

    /// Normalizes ICU non-breaking/narrow spaces (e.g. before AM/PM on modern macOS) to regular spaces
    /// so pasted dictation behaves cleanly in plain-text editors and terminals.
    private static func normalizeSpaces(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }
}
