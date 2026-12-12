import CorvanibCore
import SwiftUI

struct QuillIOSNoteDetailView: View {
    @ObservedObject var controller: QuillIOSController
    @ObservedObject var gitSync: QuillIOSGitSyncController
    let document: NoteDocument

    @State private var titleDraft: String = ""
    @State private var isAddingTag = false
    @State private var tagInputDraft = ""
    @State private var isBacklinksExpanded = false
    @State private var showDeleteConfirmation = false
    @State private var showTidierUnavailableAlert = false
    @FocusState private var isTitleFocused: Bool
    @FocusState private var isTagFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let conflict = gitSync.notesConflicts.first {
                syncConflictBanner(conflict)
            }

            if let snapshot = controller.undoTidyBanner, snapshot.noteID == document.id {
                undoTidyBannerView(snapshot)
            }

            noteHeader

            Divider()
                .overlay(QuillTheme.cardStroke)

            editorArea

            if controller.wikilinkAutocomplete != nil {
                wikilinkAutocompleteBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if !controller.activeBacklinks.isEmpty {
                backlinksFooterBar
            }
        }
        .background(QuillTheme.canvasBackground.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if controller.isDictating {
                CorvanibDictationDockBar(
                    phase: controller.dictationPhase,
                    audioLevel: controller.audioLevel,
                    audioLevelProvider: { controller.audioLevel },
                    onCancel: { controller.cancelDictation() },
                    onStop: { controller.stopDictation() }
                )
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: controller.isDictating)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                dictationToolbarControl
                tidyToolbarButton
                pinToolbarButton
                moreMenuButton
            }
        }
        .onAppear {
            titleDraft = document.title
            controller.refreshTidierAvailability()
        }
        .onChange(of: document.id) { _, _ in
            titleDraft = document.title
            isAddingTag = false
            tagInputDraft = ""
            isBacklinksExpanded = false
        }
        .onChange(of: document.title) { _, newTitle in
            if !isTitleFocused && titleDraft != newTitle {
                titleDraft = newTitle
            }
        }
        .onChange(of: controller.focusTitleToken) { _, token in
            guard token != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                isTitleFocused = true
            }
        }
        .confirmationDialog("Delete Note?", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) {
                controller.moveActiveToTrash()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("“\(document.displayTitle)” will be moved to Trash.")
        }
        .alert("Apple Intelligence Unavailable", isPresented: $showTidierUnavailableAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(QuillTheme.iosAvailabilityReason(for: controller.tidierAvailability))
        }
    }

    // MARK: - Note Header (Reference Navigation · Title · Metadata · Rapid Multi-Tag Strip)

    private var previousNoteTitle: String? {
        guard let id = controller.navigationBackStack.last,
              let match = controller.notes.first(where: { $0.id == id }) else {
            return nil
        }
        return match.displayTitle
    }

    private var nextNoteTitle: String? {
        guard let id = controller.navigationForwardStack.last,
              let match = controller.notes.first(where: { $0.id == id }) else {
            return nil
        }
        return match.displayTitle
    }

    private var referenceNavigationStrip: some View {
        HStack(spacing: 10) {
            if controller.canGoBack {
                Button {
                    controller.goBack()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(QuillTheme.emerald)
                        Text(previousNoteTitle ?? "Back")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(QuillTheme.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(QuillTheme.elevatedSurface, in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(QuillTheme.cardStroke, lineWidth: 0.8)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(controller.isDictating)
                .opacity(controller.isDictating ? 0.45 : 1)
                .accessibilityLabel(previousNoteTitle.map { "Back to \($0)" } ?? "Previous Note")
            }

            Spacer(minLength: 0)

            if controller.canGoForward {
                Button {
                    controller.goForward()
                } label: {
                    HStack(spacing: 5) {
                        Text(nextNoteTitle ?? "Forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(QuillTheme.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(QuillTheme.emerald)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(QuillTheme.elevatedSurface, in: Capsule(style: .continuous))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(QuillTheme.cardStroke, lineWidth: 0.8)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(controller.isDictating)
                .opacity(controller.isDictating ? 0.45 : 1)
                .accessibilityLabel(nextNoteTitle.map { "Forward to \($0)" } ?? "Next Note")
            }
        }
        .padding(.bottom, 4)
    }

    private var noteHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            if controller.canGoBack || controller.canGoForward {
                referenceNavigationStrip
            }

            TextField("Untitled Note", text: $titleDraft)
                .font(.title2.weight(.bold))
                .foregroundStyle(QuillTheme.text)
                .focused($isTitleFocused)
                .submitLabel(.next)
                .onChange(of: titleDraft) { _, newValue in
                    controller.updateTitle(newValue)
                }
                .onSubmit {
                    controller.commitTitleEdit()
                    controller.editorBridge?.focusEditor(moveToEnd: false)
                }
                .onChange(of: isTitleFocused) { _, focused in
                    if !focused {
                        controller.commitTitleEdit()
                    }
                }

            HStack(spacing: 6) {
                Text("\(document.wordCount) \(document.wordCount == 1 ? "word" : "words")")
                Text("·")
                Text(QuillTheme.formatUpdatedTimestamp(document.updatedAt))
                if controller.isDirty {
                    Text("· Saving…")
                        .foregroundStyle(QuillTheme.emerald)
                }
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(QuillTheme.tertiaryText)

            rapidTagStrip
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var rapidTagStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(document.tags, id: \.self) { tag in
                        HStack(spacing: 4) {
                            Text("#\(tag)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(QuillTheme.emerald)
                            Button {
                                controller.removeTag(tag)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(QuillTheme.emerald.opacity(0.8))
                                    .padding(2)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove tag \(tag)")
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(QuillTheme.emeraldFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(QuillTheme.emeraldStroke, lineWidth: 0.7))
                    }

                    if isAddingTag {
                        HStack(spacing: 4) {
                            Text("#")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(QuillTheme.emerald)
                            TextField("tag", text: $tagInputDraft)
                                .font(.caption)
                                .foregroundStyle(QuillTheme.text)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .frame(minWidth: 68, maxWidth: 140)
                                .focused($isTagFieldFocused)
                                .submitLabel(.done)
                                .onChange(of: tagInputDraft) { _, newValue in
                                    if newValue.contains(",") {
                                        let parts = newValue.split(separator: ",", omittingEmptySubsequences: false)
                                        for part in parts.dropLast() {
                                            controller.addTag(String(part))
                                        }
                                        tagInputDraft = String(parts.last ?? "")
                                    }
                                }
                                .onSubmit {
                                    let trimmed = tagInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if trimmed.isEmpty {
                                        isAddingTag = false
                                        isTagFieldFocused = false
                                    } else {
                                        controller.addTag(trimmed)
                                        tagInputDraft = ""
                                        // Keep focused for rapid multi-tag entry!
                                        DispatchQueue.main.async {
                                            isTagFieldFocused = true
                                        }
                                    }
                                }

                            Button {
                                if !tagInputDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    controller.addTag(tagInputDraft)
                                    tagInputDraft = ""
                                }
                                isAddingTag = false
                                isTagFieldFocused = false
                            } label: {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(QuillTheme.emerald)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(QuillTheme.elevatedSurface, in: Capsule())
                        .overlay(Capsule().strokeBorder(QuillTheme.emeraldStroke, lineWidth: 0.9))
                    } else {
                        Button {
                            isAddingTag = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                isTagFieldFocused = true
                            }
                        } label: {
                            Label("Tag", systemImage: "plus")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(QuillTheme.secondaryText)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(QuillTheme.pillFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(QuillTheme.cardStroke, lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Existing tag suggestion chips while adding tags
            if isAddingTag {
                let suggestions = filteredTagSuggestions
                if !suggestions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(suggestions.prefix(12)) { item in
                                Button {
                                    controller.addTag(item.tag)
                                    tagInputDraft = ""
                                    isTagFieldFocused = true
                                } label: {
                                    HStack(spacing: 3) {
                                        Text("+\(item.tag)")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(QuillTheme.secondaryText)
                                        Text("\(item.count)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(QuillTheme.tertiaryText)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(QuillTheme.elevatedSurface, in: Capsule())
                                    .overlay(Capsule().strokeBorder(QuillTheme.cardStroke, lineWidth: 0.7))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }

    private var filteredTagSuggestions: [NoteTagCount] {
        let base = controller.suggestedTagsForActiveNote
        let trimmed = tagInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        let clean = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        return base.filter { $0.tag.localizedCaseInsensitiveContains(clean) }
    }

    // MARK: - Editor Area (WYSIWYG or Raw Markdown)

    @ViewBuilder
    private var editorArea: some View {
        if controller.showRawMarkdown {
            TextEditor(text: Binding(
                get: { document.body },
                set: { controller.updateBody($0) }
            ))
            .font(.system(.callout, design: .monospaced))
            .foregroundStyle(QuillTheme.text)
            .scrollContentBackground(.hidden)
            .background(QuillTheme.canvasBackground)
            .padding(.horizontal, 12)
            .padding(.top, 8)
        } else {
            QuillIOSMarkdownEditor(
                noteID: document.id,
                text: document.body,
                reloadToken: controller.editorReloadToken,
                isDictating: controller.isDictating,
                wikilinkResolutionSignature: controller.wikilinkResolutionSignature,
                controller: controller
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Floating `[[` Wikilink Autocomplete Bar

    private var wikilinkAutocompleteBar: some View {
        let suggestions = controller.wikilinkSuggestions
        let createCandidate = controller.wikilinkCreateCandidate

        return VStack(spacing: 0) {
            Divider().overlay(QuillTheme.emeraldStroke)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Image(systemName: "link")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(QuillTheme.emerald)

                    ForEach(suggestions) { note in
                        Button {
                            controller.commitWikilinkAutocomplete(targetTitle: note.displayTitle)
                        } label: {
                            Text(note.displayTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(QuillTheme.text)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(QuillTheme.emeraldFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(QuillTheme.emeraldStroke, lineWidth: 0.8))
                        }
                        .buttonStyle(.plain)
                    }

                    if let candidate = createCandidate {
                        Button {
                            controller.commitWikilinkAutocomplete(targetTitle: candidate)
                        } label: {
                            Label("Create & link “\(candidate)”", systemImage: "plus.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(QuillTheme.emerald)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(QuillTheme.elevatedSurface, in: Capsule())
                                .overlay(Capsule().strokeBorder(QuillTheme.emeraldStroke, lineWidth: 0.8))
                        }
                        .buttonStyle(.plain)
                    }

                    if suggestions.isEmpty && createCandidate == nil {
                        Text("Type a note title to link…")
                            .font(.caption)
                            .foregroundStyle(QuillTheme.tertiaryText)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(QuillTheme.elevatedSurface)
        }
    }

    // MARK: - Toolbar Controls

    private var dictationToolbarControl: some View {
        let phase = controller.dictationPhase
        let isRecording = phase == .recording
        let isBusy = phase == .preparing || phase == .transcribing

        return Button {
            if isRecording {
                controller.stopDictation()
            } else if phase == .idle {
                controller.startDictation()
            }
        } label: {
            Image(systemName: "mic.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(
                    isRecording
                        ? QuillTheme.corvanibIslandRed
                        : (isBusy ? QuillTheme.secondaryText.opacity(0.45) : QuillTheme.emerald)
                )
                .frame(width: 30, height: 30)
                .background(
                    isRecording
                        ? QuillTheme.corvanibIslandRed.opacity(0.18)
                        : (isBusy ? QuillTheme.pillFill : QuillTheme.emeraldFill),
                    in: Circle()
                )
                .overlay(
                    Circle().strokeBorder(
                        isRecording
                            ? QuillTheme.corvanibIslandRed.opacity(0.45)
                            : (isBusy ? QuillTheme.cardStroke : QuillTheme.emeraldStroke),
                        lineWidth: 0.8
                    )
                )
        }
        .disabled(isBusy || controller.isTidyingMarkdown)
        .accessibilityLabel(isRecording ? "Stop Dictation" : "Dictate")
    }

    private var tidyToolbarButton: some View {
        Button {
            controller.refreshTidierAvailability()
            if controller.tidierAvailability.isAvailable {
                controller.tidyMarkdown()
            } else {
                showTidierUnavailableAlert = true
            }
        } label: {
            if controller.isTidyingMarkdown {
                ProgressView()
                    .controlSize(.small)
                    .tint(QuillTheme.emerald)
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(
                        controller.tidierAvailability.isAvailable ? QuillTheme.emerald : QuillTheme.tertiaryText
                    )
            }
        }
        .disabled(controller.isDictating || controller.isTidyingMarkdown)
        .accessibilityLabel(controller.hasTextSelection ? "Tidy Selection into Markdown" : "Tidy Note into Markdown")
    }

    private var pinToolbarButton: some View {
        Button {
            controller.togglePinActive()
        } label: {
            Image(systemName: document.isPinned ? "pin.fill" : "pin")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(document.isPinned ? QuillTheme.emerald : QuillTheme.secondaryText)
        }
        .accessibilityLabel(document.isPinned ? "Unpin Note" : "Pin Note")
    }

    private var moreMenuButton: some View {
        Menu {
            Button {
                _ = controller.copyMarkdown()
            } label: {
                Label("Copy Markdown", systemImage: "doc.on.doc")
            }

            Button {
                controller.showRawMarkdown.toggle()
            } label: {
                Label(
                    controller.showRawMarkdown ? "Show Rich Markdown" : "Show Raw Markdown",
                    systemImage: controller.showRawMarkdown ? "richtext.page" : "chevron.left.forwardslash.chevron.right"
                )
            }

            Toggle(isOn: $controller.autoTidyVoiceNotes) {
                Label("Auto-Tidy Voice Notes", systemImage: "sparkles")
            }
            .disabled(!controller.tidierAvailability.isAvailable)

            Divider()

            Button {
                controller.duplicateActive()
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }

            Button(role: .destructive) {
                showDeleteConfirmation = true
            } label: {
                Label("Delete Note", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(QuillTheme.secondaryText)
        }
        .accessibilityLabel("More Actions")
    }

    // MARK: - Banners (Sync Conflict & Undo Tidy)

    private func syncConflictBanner(_ conflict: GitSyncConflictRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(QuillTheme.amber)
            VStack(alignment: .leading, spacing: 2) {
                Text("Sync conflict saved")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(QuillTheme.text)
                Text("“\(conflict.originalTitle)” had overlapping edits.")
                    .font(.caption2)
                    .foregroundStyle(QuillTheme.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let copyURL = gitSync.conflictCopyURL(for: conflict) {
                Button("Open Copy") {
                    controller.openNote(at: copyURL)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(QuillTheme.amber)
            }
            Button {
                gitSync.dismissConflict(conflict)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(QuillTheme.secondaryText)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss conflict banner")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(QuillTheme.amberFill)
        .overlay(alignment: .bottom) {
            Rectangle().fill(QuillTheme.amber.opacity(0.3)).frame(height: 0.5)
        }
    }

    private func undoTidyBannerView(_ snapshot: QuillIOSController.UndoTidySnapshot) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(QuillTheme.emerald)
            Text(snapshot.isSelectionTidy ? "Selection tidied into Markdown" : "Note tidied into Markdown")
                .font(.caption.weight(.medium))
                .foregroundStyle(QuillTheme.text)
            Spacer()
            Button("Undo") {
                controller.undoLastTidy()
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(QuillTheme.emerald)

            Button {
                controller.dismissUndoTidyBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(QuillTheme.secondaryText)
                    .padding(4)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(QuillTheme.emeraldFill)
        .overlay(alignment: .bottom) {
            Rectangle().fill(QuillTheme.emeraldStroke).frame(height: 0.5)
        }
    }

    // MARK: - Collapsible Backlinks Bar

    private var backlinksFooterBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(QuillTheme.cardStroke)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isBacklinksExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(QuillTheme.emerald)
                    Text("Referenced by \(controller.activeBacklinks.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(QuillTheme.secondaryText)
                    Spacer()
                    Image(systemName: isBacklinksExpanded ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(QuillTheme.tertiaryText)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isBacklinksExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(controller.activeBacklinks) { backlink in
                            Button {
                                controller.selectNote(backlink.source.id, recordHistory: true)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(backlink.source.displayTitle)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(QuillTheme.emerald)
                                        .lineLimit(1)
                                    Text(backlink.contextSnippet)
                                        .font(.caption2)
                                        .foregroundStyle(QuillTheme.secondaryText)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(QuillTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(QuillTheme.cardStroke, lineWidth: 0.7)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
                .frame(maxHeight: 168)
            }
        }
        .background(QuillTheme.sidebarBackground)
    }
}

// MARK: - Bottom Floating Corvanib Dictation Dock Bar (matching macOS FloatingPill)

struct CorvanibDictationDockBar: View {
    let phase: QuillIOSDictationPhase
    let audioLevel: Float
    let audioLevelProvider: @MainActor () -> Float
    let onCancel: () -> Void
    let onStop: () -> Void

    @State private var pulseStatus = false

    private var isRecording: Bool {
        phase == .recording
    }

    private var borderStrokeColor: Color {
        QuillTheme.corvanibBone.opacity(isRecording ? 0.30 : 0.22)
    }

    var body: some View {
        let shape = Capsule(style: .continuous)

        ZStack {
            shape
                .fill(QuillTheme.corvanibObsidian.opacity(0.96))
                .overlay(
                    CorvanibBayerSurface(
                        isListening: isRecording,
                        audioLevel: audioLevel
                    )
                    .clipShape(shape)
                    .allowsHitTesting(false)
                )
                .overlay(
                    shape.fill(
                        LinearGradient(
                            colors: [.white.opacity(0.09), .clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                    .allowsHitTesting(false)
                )
                .overlay(
                    shape.strokeBorder(borderStrokeColor, lineWidth: isRecording ? 1.0 : 0.85)
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.46), radius: 14, y: 5)
                .shadow(
                    color: isRecording ? QuillTheme.corvanibBone.opacity(0.12) : .clear,
                    radius: 10,
                    y: 0
                )

            HStack(spacing: 12) {
                cancelButton
                centerDisplay
                    .frame(maxWidth: .infinity)
                stopButton
            }
            .padding(.horizontal, 9)
        }
        .frame(maxWidth: 420)
        .frame(height: 54)
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.16), value: phase)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulseStatus = true
            }
        }
    }

    private var cancelButton: some View {
        Button(action: onCancel) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(QuillTheme.corvanibBone.opacity(0.86))
                .frame(width: 36, height: 36)
                .background(Color.white.opacity(0.08), in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(QuillTheme.corvanibBone.opacity(0.14), lineWidth: 0.75)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Cancel dictation")
    }

    @ViewBuilder
    private var centerDisplay: some View {
        switch phase {
        case .recording:
            HStack(spacing: 10) {
                Circle()
                    .fill(QuillTheme.corvanibIslandRed)
                    .frame(width: 7, height: 7)
                    .shadow(color: QuillTheme.corvanibIslandRed.opacity(0.65), radius: 3)
                    .accessibilityHidden(true)

                CorvanibDitheredAudioWave(
                    levelProvider: audioLevelProvider,
                    dotPitch: 2.0
                )
                .frame(maxWidth: .infinity)
                .frame(height: 30)
            }
            .padding(.horizontal, 2)

        case .preparing:
            statusIndicator(label: "Preparing…")

        case .transcribing:
            statusIndicator(label: "Finishing…")

        case .idle:
            EmptyView()
        }
    }

    private func statusIndicator(label: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(QuillTheme.corvanibBone)
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(QuillTheme.corvanibBone.opacity(pulseStatus ? 0.92 : 0.56))
                .lineLimit(1)
        }
    }

    private var stopButton: some View {
        Button(action: onStop) {
            Image(systemName: "stop.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(isRecording ? Color.white : QuillTheme.corvanibBone.opacity(0.28))
                .frame(width: 36, height: 36)
                .background(
                    isRecording ? QuillTheme.corvanibIslandRed : Color.white.opacity(0.06),
                    in: Circle()
                )
                .overlay(
                    Circle().strokeBorder(
                        isRecording ? Color.white.opacity(0.18) : QuillTheme.corvanibBone.opacity(0.10),
                        lineWidth: 0.75
                    )
                )
                .shadow(
                    color: isRecording ? QuillTheme.corvanibIslandRed.opacity(0.35) : .clear,
                    radius: 6,
                    y: 1
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isRecording)
        .accessibilityLabel("Stop dictation")
    }
}
