import AppKit
import CorvanibCore
import SwiftUI

/// A menu-bar popover closes the moment another window takes focus, so quick-add lives in its own small floating panel.
@MainActor
final class QuickDictionaryPresenter: NSObject, NSWindowDelegate {
    static let shared = QuickDictionaryPresenter()
    private var panel: NSPanel?

    func show(controller: AppController) {
        show(dictionary: controller.dictionary, raw: controller.lastResult?.raw, final: controller.lastInserted)
    }

    func show(dictionary: DictionaryStore, raw: String?, final: String?) {
        close()
        let view = QuickDictionarySheet(dictionary: dictionary, rawDictation: raw, finalDictation: final) { [weak self] in self?.close() }
        let hosting = NSHostingView(rootView: view)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
                            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.title = String(localized: "Add to Dictionary", comment: "Title of the quick-add panel, also used as its accessibility title.")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = false
        panel.titlebarSeparatorStyle = .none
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior.insert(.moveToActiveSpace)
        panel.contentView = hosting
        panel.delegate = self
        panel.center()
        self.panel = panel
        MenuBarController.shared.dismiss()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let panel else { return }
        panel.delegate = nil
        panel.orderOut(nil)
        panel.contentView = nil
        self.panel = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSPanel, closing === panel else { return }
        closing.delegate = nil
        closing.contentView = nil
        panel = nil
    }
}

/// Tap the misheard words in the last dictation, type the spelling, press Return.
struct QuickDictionarySheet: View {
    @ObservedObject var dictionary: DictionaryStore
    /// The raw transcript before clean-up (what `DictionaryReplacer` actually matches against).
    let rawDictation: String?
    /// The final pasted text, checked for any extra tokens when clean-up altered the transcript.
    let finalDictation: String?
    let done: () -> Void

    private enum Field { case heard, replacement }
    @State private var heard = ""
    @State private var replacement = ""
    @State private var caseSensitive = false
    @State private var added = false
    @FocusState private var focus: Field?

    /// Raw words first so rules match what speech recognition actually produced, followed by any distinct final words.
    private var words: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for text in [rawDictation, finalDictation].compactMap({ $0 }) {
            for word in DictationWords.tokens(in: text) where seen.insert(word.lowercased()).inserted {
                result.append(word)
            }
        }
        return result
    }
    private var picked: Set<String> { Set(heard.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map { $0.lowercased() }) }
    private var trimmedHeard: String { DictionaryEntry.parseVariations(heard).joined(separator: ", ") }
    private var trimmedReplacement: String { replacement.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool { !trimmedReplacement.isEmpty && !added }
    private var updatesExisting: Bool {
        (!trimmedReplacement.isEmpty && dictionary.entries.contains { !$0.isSnippet && $0.replacement.caseInsensitiveCompare(trimmedReplacement) == .orderedSame })
        || (!trimmedHeard.isEmpty && dictionary.entries.contains { !$0.isSnippet && $0.heard.caseInsensitiveCompare(trimmedHeard) == .orderedSame })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add to Dictionary").font(.title3.weight(.semibold))
            if !words.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Tap what Corvanib misheard").font(.callout).foregroundStyle(.secondary)
                    ScrollView { ChipFlow(spacing: 6) { ForEach(words, id: \.self) { chip($0) } }.frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 110).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                TextField("Word", text: $replacement, prompt: Text("What you meant"))
                    .focused($focus, equals: .replacement).onSubmit { focus = .heard }
                TextField("Heard as", text: $heard, prompt: Text("Optional: variation 1, variation 2"))
                    .focused($focus, equals: .heard).onSubmit(add)
            }
            .textFieldStyle(.roundedBorder)
            Toggle("Match case", isOn: $caseSensitive)
            HStack {
                if added { Label("Added", systemImage: "checkmark").foregroundStyle(Color.corvanibGreen).font(.callout.weight(.medium)) }
                else if updatesExisting { Text("Updates the existing entry").font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button("Add", action: add).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!canAdd)
            }
        }
        .padding(20).frame(width: 380)
        .tint(.corvanibAccent)
        .onAppear { focus = .replacement }
    }

    private func chip(_ word: String) -> some View {
        let on = picked.contains(word.lowercased())
        return Button { toggle(word) } label: {
            Text(verbatim: word).font(.system(size: 13)).padding(.horizontal, 8).padding(.vertical, 4)
                .background(on ? Color.corvanibAccent.opacity(0.22) : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(on ? Color.corvanibAccent : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Adjacent taps build a phrase; tapping a chosen word again drops it.
    private func toggle(_ word: String) {
        var parts = heard.split(whereSeparator: \.isWhitespace).map(String.init)
        if let i = parts.firstIndex(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) { parts.remove(at: i) } else { parts.append(word) }
        heard = parts.joined(separator: " ")
        focus = .replacement
    }

    private func add() {
        guard canAdd, dictionary.upsert(heard: heard, replacement: replacement, caseSensitive: caseSensitive, allowEmptyHeard: true) else { return }
        added = true
        Task { try? await Task.sleep(for: .milliseconds(450)); done() }
    }
}

/// Left-to-right wrapping rows.
private struct ChipFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, origin) in zip(subviews, arrange(width: bounds.width, subviews).origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing; row = max(row, size.height); widest = max(widest, x - spacing)
        }
        return (origins, CGSize(width: widest, height: y + row))
    }
}
