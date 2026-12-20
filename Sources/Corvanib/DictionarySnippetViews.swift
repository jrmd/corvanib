import CorvanibCore
import SwiftUI

enum DictionaryEntryFilter: String, CaseIterable, Identifiable {
    case all, words, snippets
    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .words: "Words"
        case .snippets: "Snippets"
        }
    }

    func matches(_ entry: DictionaryEntry) -> Bool {
        switch self {
        case .all: true
        case .words: !entry.isSnippet
        case .snippets: entry.isSnippet
        }
    }
}

struct DictionaryFilterBar: View {
    @Binding var filter: DictionaryEntryFilter
    let onAddSnippet: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Picker("Filter", selection: $filter) {
                ForEach(DictionaryEntryFilter.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 210)
            Spacer()
            Button(action: onAddSnippet) {
                Label("Add Snippet…", systemImage: "text.badge.plus")
                    .font(.system(size: 12, weight: .medium))
            }
            .controlSize(.small)
            .help("Create a voice snippet with multi-line text or dynamic tokens")
        }
    }
}

struct DictionarySnippetRow: View {
    let entry: DictionaryEntry
    let selected: Bool
    @Binding var heard: String
    @Binding var caseSensitive: Bool
    @Binding var enabled: Bool
    var focused: FocusState<UUID?>.Binding
    let onSelect: () -> Void
    let onEdit: () -> Void

    private var previewText: String {
        let collapsed = entry.replacement
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ↵ ")
        return collapsed.isEmpty ? String(localized: "Empty snippet", comment: "Placeholder shown in a dictionary row when a snippet has no expansion text yet.") : collapsed
    }

    private var accessibilityName: String {
        let labelWord = !entry.heard.isEmpty ? entry.heard : previewText
        return labelWord.isEmpty ? String(localized: "this snippet", comment: "Stands in for a snippet in accessibility labels when empty.") : labelWord
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onEdit) {
                HStack(spacing: 6) {
                    Image(systemName: "text.quote")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.corvanibAccent)
                        .accessibilityHidden(true)
                    Text(verbatim: previewText)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(entry.replacement.isEmpty ? .tertiary : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 2)
                    Image(systemName: "pencil")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 170, alignment: .leading)
            .help("Edit multi-line snippet and dynamic tokens")
            .accessibilityLabel("Edit snippet \(accessibilityName)")

            Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 16)
                .accessibilityHidden(true)

            TextField("", text: $heard, prompt: Text("trigger 1, trigger 2"))
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .focused(focused, equals: entry.id)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Snippet trigger")

            Toggle(isOn: $caseSensitive) { EmptyView() }
                .toggleStyle(.checkbox).labelsHidden().frame(width: 82)
                .accessibilityLabel("Match case for \(accessibilityName)")

            Toggle(isOn: $enabled) { EmptyView() }
                .toggleStyle(.checkbox).labelsHidden().frame(width: 36)
                .accessibilityLabel("Enabled for \(accessibilityName)")
        }
        .padding(.horizontal, 14).frame(height: 30)
        .background(selected ? Color.corvanibAccent.opacity(0.18) : .clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onSelect(); onEdit() }
        .onTapGesture { onSelect() }
        .opacity(entry.enabled ? 1 : 0.6)
    }
}

struct SnippetEditorSheet: View {
    let existing: DictionaryEntry?
    let onSave: (DictionaryEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var heard: String
    @State private var replacement: String
    @State private var caseSensitive: Bool
    @State private var enabled: Bool

    init(existing: DictionaryEntry?, onSave: @escaping (DictionaryEntry) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _heard = State(initialValue: existing?.heard ?? "")
        _replacement = State(initialValue: existing?.replacement ?? "")
        _caseSensitive = State(initialValue: existing?.caseSensitive ?? false)
        _enabled = State(initialValue: existing?.enabled ?? true)
    }

    private var canSave: Bool {
        !DictionaryEntry.parseVariations(heard).isEmpty && !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(existing == nil ? "New Voice Snippet" : "Edit Voice Snippet")
                    .font(.title3.weight(.semibold))
                Text("Speak any trigger phrase to expand it into multi-line text or live date/time tokens.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Trigger phrases").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                TextField("my signature, sign off", text: $heard)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                Text("Separate multiple spoken variations with commas.")
                    .font(.caption).foregroundStyle(.tertiary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Expansion").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                TextEditor(text: $replacement)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 110, maxHeight: 170)
                    .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(OB.cardStroke, lineWidth: 1))
                SnippetTokenBar { token in
                    replacement.append(token.placeholder)
                }
            }

            if !replacement.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Live preview").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    ScrollView {
                        Text(verbatim: SnippetExpander.expand(replacement))
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 84)
                    .padding(8)
                    .background(.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(OB.cardStroke.opacity(0.7), lineWidth: 1))
                }
            }

            HStack(spacing: 16) {
                Toggle("Match case", isOn: $caseSensitive)
                Toggle("Enabled", isOn: $enabled)
                Spacer()
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(existing == nil ? "Add Snippet" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 480)
        .tint(.corvanibAccent)
    }

    private func save() {
        let normalizedHeard = DictionaryEntry.parseVariations(heard).joined(separator: ", ")
        let entry = DictionaryEntry(
            id: existing?.id ?? UUID(),
            heard: normalizedHeard,
            replacement: replacement,
            caseSensitive: caseSensitive,
            enabled: enabled,
            kind: .snippet
        )
        onSave(entry)
        dismiss()
    }
}

struct SnippetTokenBar: View {
    let onInsert: (SnippetExpander.Token) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text("Tokens:")
                .font(.caption)
                .foregroundStyle(.tertiary)
            ForEach(SnippetExpander.Token.allCases) { token in
                Button {
                    onInsert(token)
                } label: {
                    Text(verbatim: token.placeholder)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("\(token.displayName) — e.g. \(token.resolve())")
                .accessibilityLabel("Insert \(token.displayName) token \(token.placeholder)")
            }
            Spacer(minLength: 0)
        }
    }
}

struct FuzzyMatchingToggleRow: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Phonetic & fuzzy matching")
                    .font(.callout.weight(.medium))
                Text("Catches close mishearings of dictionary names and jargon automatically. Skips short and common English words.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(OB.cardStroke, lineWidth: 1))
    }
}
