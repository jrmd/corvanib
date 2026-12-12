import AppKit
import CorvanibCore
import SwiftUI

// MARK: - Quill Design Tokens

enum QuillUI {
    static let emerald = Color(
        light: Color(red: 0.067, green: 0.502, blue: 0.329),
        dark: Color(red: 0.349, green: 0.855, blue: 0.639)
    )
    static let emeraldFill = emerald.opacity(0.14)
    static let emeraldStroke = emerald.opacity(0.32)

    static func localizedGroupTitle(for group: NoteTimeGroup) -> String {
        switch group {
        case .pinned: String(localized: "Pinned", comment: "Sidebar section header for pinned Quill notes.")
        case .today: String(localized: "Today", comment: "Sidebar section header for Quill notes updated today.")
        case .yesterday: String(localized: "Yesterday", comment: "Sidebar section header for Quill notes updated yesterday.")
        case .thisWeek: String(localized: "This Week", comment: "Sidebar section header for Quill notes updated this week.")
        case .earlier: String(localized: "Earlier", comment: "Sidebar section header for older Quill notes.")
        }
    }

    static func formatUpdatedTimestamp(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return String(
                localized: "Today at \(date.formatted(date: .omitted, time: .shortened))",
                comment: "Timestamp in Quill note header when updated today."
            )
        }
        if cal.isDateInYesterday(date) {
            return String(
                localized: "Yesterday at \(date.formatted(date: .omitted, time: .shortened))",
                comment: "Timestamp in Quill note header when updated yesterday."
            )
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: - Main NavigationSplitView Shell

struct QuillView: View {
    @ObservedObject var controller: QuillController
    @ObservedObject var appController: AppController

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var pendingDelete: NoteSummary?
    @FocusState private var sidebarSearchFocused: Bool

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            QuillSidebar(
                controller: controller,
                searchFocused: $sidebarSearchFocused,
                onDeleteRequest: { summary in
                    pendingDelete = summary
                }
            )
            .navigationSplitViewColumnWidth(min: 256, ideal: 288, max: 320)
        } detail: {
            workspace
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MurderUI.workspaceBackdrop)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .tint(.corvanibAccent)
        .onAppear {
            controller.ensureLoaded()
            // Avoid the sidebar search field stealing focus on window open.
            DispatchQueue.main.async {
                sidebarSearchFocused = false
            }
        }
        .background { keyboardShortcutBindings }
        .confirmationDialog(
            "Move note to Trash?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                if let target = pendingDelete {
                    controller.moveToTrash(summary: target)
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            if let target = pendingDelete {
                Text("“\(target.displayTitle)” will be moved to the macOS Trash. You can restore it from Finder at any time.")
            }
        }
    }

    @ViewBuilder
    private var workspace: some View {
        ZStack(alignment: .top) {
            Group {
                if let document = controller.activeDocument {
                    QuillNoteDetailView(
                        controller: controller,
                        appController: appController,
                        document: document,
                        onDeleteRequest: {
                            if let url = document.fileURL {
                                pendingDelete = document.makeSummary(fileURL: url)
                            }
                        }
                    )
                } else {
                    QuillEmptyWorkspaceView(controller: controller)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let error = controller.errorMessage, !error.isEmpty {
                errorToast(error)
                    .padding(.top, 14)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if let notice = controller.statusNotice, !notice.isEmpty {
                statusNoticeToast(notice)
                    .padding(.top, 14)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: controller.errorMessage)
        .animation(.easeOut(duration: 0.18), value: controller.statusNotice)
    }

    private func errorToast(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(OB.amberText)
            Text(verbatim: message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(OB.text)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button {
                controller.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(OB.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 560)
        .obCard(radius: 14, tint: .corvanibAmber.opacity(0.16))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
    }

    private func statusNoticeToast(_ message: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(QuillUI.emerald)
            Text(verbatim: message)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(OB.text)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .background(QuillUI.emeraldFill, in: .capsule)
        .overlay(Capsule().strokeBorder(QuillUI.emeraldStroke, lineWidth: 0.85))
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    }

    /// Global Quill window keyboard shortcuts (`⌘N`, `⌘⇧N`, `⌘F`, `⌘⇧C`, `⌘⇧O`, `⌘⇧T`).
    private var keyboardShortcutBindings: some View {
        Group {
            Button("") { controller.createNewNote() }
                .keyboardShortcut("n", modifiers: .command)
            Button("") { controller.createNewNote(startDictating: true) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("") { sidebarSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
            Button("") {
                guard controller.activeDocument != nil else { return }
                _ = controller.copyMarkdown()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("") {
                guard controller.activeDocument != nil else { return }
                controller.revealInFinder()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("") {
                guard controller.activeDocument != nil,
                      controller.tidierAvailability.isAvailable,
                      !controller.isDictating,
                      !controller.isTidyingMarkdown else { return }
                controller.tidyMarkdown()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
        }
        .labelsHidden()
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

// MARK: - Sidebar

private struct QuillSidebar: View {
    @ObservedObject var controller: QuillController
    var searchFocused: FocusState<Bool>.Binding
    let onDeleteRequest: (NoteSummary) -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                brandHeader
                primaryActionRow
                searchField
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 12)

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)
                .padding(.horizontal, 14)

            noteList
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            sidebarFooter
        }
    }

    private var brandHeader: some View {
        HStack(spacing: 8) {
            PixelQuillIcon(size: 22)
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)

            Text("Quill")
                .font(.system(size: 14.5, weight: .bold))
                .tracking(-0.3)
                .foregroundStyle(OB.text)
                .lineLimit(1)

            Spacer(minLength: 6)

            headerStatusPill
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var headerStatusPill: some View {
        if controller.isDictating {
            HStack(spacing: 5) {
                Circle()
                    .fill(MurderUI.crimson)
                    .frame(width: 6, height: 6)
                Text(controller.isTranscribingDictation ? "Finishing" : "Listening")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MurderUI.crimson)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(MurderUI.crimsonFill, in: .capsule)
            .overlay(Capsule().strokeBorder(MurderUI.crimsonStroke, lineWidth: 0.85))
        } else {
            let count = controller.notes.count
            let countLabel = count == 1
                ? String(localized: "1 note", comment: "Sidebar note count pill for a single note.")
                : String(localized: "\(count) notes", comment: "Sidebar note count pill for multiple notes.")
            HStack(spacing: 5) {
                Circle()
                    .fill(QuillUI.emerald)
                    .frame(width: 5.5, height: 5.5)
                Text(verbatim: countLabel)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(OB.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(MurderUI.subtleSurface, in: .capsule)
            .overlay(Capsule().strokeBorder(MurderUI.hairline, lineWidth: 0.85))
        }
    }

    @ViewBuilder
    private var primaryActionRow: some View {
        if controller.isRecordingDictation {
            Button {
                controller.stopDictation()
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(MurderUI.crimson)
                        .frame(width: 8, height: 8)
                    Text("Dictating…")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(OB.text)
                    Spacer(minLength: 4)
                    Text("Stop")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MurderUI.crimson)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(MurderUI.crimsonFill, in: .capsule)
                .overlay(Capsule().strokeBorder(MurderUI.crimsonStroke, lineWidth: 1))
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help("Stop live dictation and commit text")
        } else {
            HStack(spacing: 8) {
                Button {
                    controller.createNewNote()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13, weight: .semibold))
                            .accessibilityHidden(true)
                        Text("New Note")
                            .font(.system(size: 13.5, weight: .semibold))
                        Spacer(minLength: 4)
                        Text(verbatim: "⌘N")
                            .font(.system(size: 11, weight: .medium))
                            .opacity(0.65)
                    }
                    .foregroundStyle(OB.primaryForeground)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background {
                        Capsule().fill(OB.primaryGradient)
                            .overlay(
                                Capsule()
                                    .strokeBorder(.white.opacity(0.22), lineWidth: 0.75)
                                    .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                            )
                    }
                    .shadow(color: .black.opacity(0.22), radius: 7, y: 3)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .help("Create a new Markdown note (⌘N)")

                QuillVoiceNoteCircleButton {
                    controller.createNewNote(startDictating: true)
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(OB.tertiary)
                .accessibilityHidden(true)
            TextField("Search notes…", text: $controller.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(OB.text)
                .focused(searchFocused)
            if !controller.searchQuery.isEmpty {
                Button {
                    controller.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(OB.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 31)
        .background(MurderUI.subtleSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(MurderUI.hairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var noteList: some View {
        let sections = controller.groupedNotes
        if sections.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: controller.searchQuery.isEmpty ? "doc.text" : "magnifyingglass")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(OB.tertiary)
                Text(controller.searchQuery.isEmpty ? "No notes yet" : "No matching notes")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(OB.secondary)
                if controller.searchQuery.isEmpty {
                    Text("Markdown notes saved in your folder appear here automatically.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(OB.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: QuillUI.localizedGroupTitle(for: section.group))
                                .textCase(.uppercase)
                                .font(.system(size: 10.5, weight: .semibold))
                                .tracking(0.65)
                                .foregroundStyle(OB.tertiary)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 2)

                            ForEach(section.notes) { note in
                                QuillSidebarNoteRow(
                                    note: note,
                                    isSelected: controller.selectedNoteID == note.id,
                                    onSelect: { controller.selectNote(note.id) },
                                    onTogglePin: { controller.togglePin(for: note) },
                                    onDuplicate: { controller.duplicate(summary: note) },
                                    onCopyMarkdown: { _ = controller.copyMarkdown(for: note) },
                                    onReveal: { controller.revealInFinder(for: note) },
                                    onDelete: { onDeleteRequest(note) }
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
            }
            .scrollIndicators(.automatic)
        }
    }

    private var sidebarFooter: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            HStack(spacing: 8) {
                Button { controller.revealNotesFolder() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "folder")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(OB.tertiary)
                        Text(verbatim: controller.folderDisplayName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(OB.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(controller.abbreviatedFolderPath)

                Menu {
                    Button {
                        controller.revealNotesFolder()
                    } label: {
                        Label("Reveal Notes Folder", systemImage: "folder")
                    }
                    Button {
                        controller.chooseNotesFolder()
                    } label: {
                        Label("Choose Notes Folder…", systemImage: "folder.badge.gearshape")
                    }
                    if controller.isUsingCustomFolder {
                        Divider()
                        Button {
                            controller.resetNotesFolder()
                        } label: {
                            Label("Reset to Default Folder", systemImage: "arrow.counterclockwise")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(OB.secondary)
                        .frame(width: 26, height: 26)
                        .background(MurderUI.subtleSurface, in: Circle())
                        .overlay(Circle().strokeBorder(MurderUI.hairline, lineWidth: 0.85))
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Notes folder options")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}

private struct QuillVoiceNoteCircleButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "mic.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(QuillUI.emerald)
                .frame(width: 36, height: 36)
                .glassEffect(.regular.interactive(), in: Circle())
                .background(isHovered ? QuillUI.emerald.opacity(0.20) : QuillUI.emeraldFill, in: Circle())
                .overlay(Circle().strokeBorder(QuillUI.emeraldStroke, lineWidth: 0.9))
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help("New Voice Note (⌘⇧N)")
        .accessibilityLabel("New Voice Note")
    }
}

private struct QuillSidebarNoteRow: View {
    let note: NoteSummary
    let isSelected: Bool
    let onSelect: () -> Void
    let onTogglePin: () -> Void
    let onDuplicate: () -> Void
    let onCopyMarkdown: () -> Void
    let onReveal: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: note.displayTitle)
                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(OB.text)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if note.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(QuillUI.emerald)
                            .rotationEffect(.degrees(35))
                            .accessibilityLabel("Pinned")
                    }
                }

                if !note.snippet.isEmpty {
                    Text(verbatim: note.snippet)
                        .font(.system(size: 11.5))
                        .foregroundStyle(OB.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                } else {
                    Text("No additional text")
                        .font(.system(size: 11.5))
                        .foregroundStyle(OB.tertiary)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    Text(verbatim: MurderUI.formatSidebarTime(note.updatedAt))
                        .font(.system(size: 11))
                        .foregroundStyle(OB.tertiary)
                        .lineLimit(1)

                    if note.wordCount > 0 {
                        Text(verbatim: "·")
                            .font(.system(size: 11))
                            .foregroundStyle(OB.tertiary)
                        Text(note.wordCount == 1 ? "1 word" : "\(note.wordCount) words")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(OB.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(MurderUI.rowSelected)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(MurderUI.rowSelectedStroke, lineWidth: 1)
                        )
                } else if hovering {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(MurderUI.rowHover)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .contextMenu {
            Button(note.isPinned ? "Unpin Note" : "Pin Note", action: onTogglePin)
            Button("Duplicate", action: onDuplicate)
            Divider()
            Button("Copy Markdown", action: onCopyMarkdown)
            Button("Reveal in Finder", action: onReveal)
            Divider()
            Button("Move to Trash", role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Detail Workspace

private struct QuillNoteDetailView: View {
    @ObservedObject var controller: QuillController
    @ObservedObject var appController: AppController
    let document: NoteDocument
    let onDeleteRequest: () -> Void

    @FocusState private var titleFocused: Bool
    @State private var titleDraft: String = ""

    private var wordCountLabel: String {
        let count = document.wordCount
        return count == 1
            ? String(localized: "1 word", comment: "Singular word count in Quill note header.")
            : String(localized: "\(count) words", comment: "Plural word count in Quill note header.")
    }

    private var savedStatusText: String {
        if controller.isDirty {
            return String(localized: "Saving…", comment: "Auto-save status in Quill note header while a write is pending.")
        }
        if let savedAt = controller.lastSavedAt {
            return QuillUI.formatUpdatedTimestamp(savedAt)
        }
        return QuillUI.formatUpdatedTimestamp(document.updatedAt)
    }

    private var canTidy: Bool {
        controller.tidierAvailability.isAvailable
            && !controller.isTidyingMarkdown
            && !controller.isDictating
            && !document.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var tidyTooltip: String {
        if !controller.tidierAvailability.isAvailable {
            return controller.tidierAvailability.userFacingReason
        }
        if controller.hasTextSelection {
            return String(localized: "Tidy selected text into clean Markdown with Apple Intelligence (⌘⇧T)", comment: "Tooltip for the Tidy Selection button in Quill.")
        }
        return String(localized: "Tidy this note into structured Markdown with Apple Intelligence (⌘⇧T)", comment: "Tooltip for the Tidy into Markdown button in Quill.")
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 28)
                .padding(.top, 14)
                .padding(.bottom, 14)

            if let undoBanner = controller.undoTidyBanner, undoBanner.noteID == document.id {
                undoTidyStrip(isSelection: undoBanner.isSelectionTidy)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            if controller.showRawMarkdown {
                rawMarkdownView
            } else {
                QuillMarkdownEditor(
                    noteID: document.id,
                    text: document.body,
                    reloadToken: controller.editorReloadToken,
                    isDictating: controller.isDictating,
                    controller: controller
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                QuillFormattingBar(
                    controller: controller,
                    dictationShortcutLabel: controller.dictationShortcutLabel
                )
            }
        }
        .animation(.easeOut(duration: 0.16), value: controller.undoTidyBanner)
        .animation(.easeOut(duration: 0.16), value: controller.showRawMarkdown)
        .onAppear {
            titleDraft = document.title
        }
        .onChange(of: document.id) { _, _ in
            titleDraft = document.title
        }
        .onChange(of: document.title) { _, updated in
            if !titleFocused && titleDraft != updated {
                titleDraft = updated
            }
        }
        .onChange(of: controller.focusTitleToken) { _, token in
            guard token != nil else { return }
            DispatchQueue.main.async {
                titleFocused = true
            }
        }
        .onChange(of: titleFocused) { _, focused in
            if !focused {
                controller.commitTitleEdit()
            }
        }
    }

    // MARK: Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    QuillSectionBadge(isDictating: controller.isDictating)
                    if document.isPinned {
                        HStack(spacing: 3.5) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                                .rotationEffect(.degrees(35))
                            Text("Pinned")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(QuillUI.emerald)
                        .padding(.horizontal, 7)
                        .frame(height: 18)
                        .background(QuillUI.emeraldFill, in: .capsule)
                    }
                }

                TextField("Untitled Note", text: $titleDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 24, weight: .bold))
                    .tracking(-0.45)
                    .foregroundStyle(OB.text)
                    .focused($titleFocused)
                    .onChange(of: titleDraft) { _, newValue in
                        if newValue != document.title {
                            controller.updateTitle(newValue)
                        }
                    }
                    .onSubmit {
                        controller.commitTitleEdit()
                        titleFocused = false
                        controller.editorBridge?.focusEditor(moveToEnd: false)
                    }

                HStack(spacing: 6) {
                    Text(verbatim: wordCountLabel)
                    Text(verbatim: "·")
                    Text(verbatim: savedStatusText)
                }
                .font(.system(size: 12))
                .foregroundStyle(OB.secondary)
                .lineLimit(1)
            }

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    dictateControl

                    if controller.isRecordingDictation {
                        QuillHeaderCircleButton(
                            systemImage: "xmark",
                            isActive: false,
                            tooltip: "Cancel dictation (Esc)",
                            accessibilityLabel: "Cancel dictation"
                        ) {
                            controller.cancelDictation()
                        }
                    }

                    tidyButton

                    Spacer(minLength: 8)

                    QuillHeaderCircleButton(
                        systemImage: document.isPinned ? "pin.fill" : "pin",
                        isActive: document.isPinned,
                        activeColor: QuillUI.emerald,
                        tooltip: document.isPinned ? "Unpin note" : "Pin note",
                        accessibilityLabel: document.isPinned ? "Unpin note" : "Pin note"
                    ) {
                        controller.togglePinActive()
                    }

                    QuillOverflowMenu(tooltip: "More note actions") {
                        Button {
                            _ = controller.copyMarkdown()
                        } label: {
                            Label("Copy Markdown", systemImage: "doc.on.clipboard")
                        }

                        Button {
                            controller.showRawMarkdown.toggle()
                        } label: {
                            Label(
                                controller.showRawMarkdown ? "Show Formatted Editor" : "Show Raw Markdown",
                                systemImage: controller.showRawMarkdown ? "doc.richtext" : "chevron.left.forwardslash.chevron.right"
                            )
                        }

                        if controller.tidierAvailability.isAvailable {
                            Toggle(isOn: $controller.autoTidyVoiceNotes) {
                                Label("Auto-Tidy Voice into Markdown", systemImage: "sparkles")
                            }
                        }

                        Divider()

                        Button {
                            controller.togglePinActive()
                        } label: {
                            Label(document.isPinned ? "Unpin Note" : "Pin Note", systemImage: document.isPinned ? "pin.slash" : "pin")
                        }

                        Button {
                            controller.duplicateActive()
                        } label: {
                            Label("Duplicate", systemImage: "plus.square.on.square")
                        }

                        Button {
                            controller.revealInFinder()
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                        }

                        Divider()

                        Button(role: .destructive, action: onDeleteRequest) {
                            Label("Move to Trash", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var dictateControl: some View {
        switch controller.dictationPhase {
        case .idle:
            let shortcutSuffix = controller.dictationShortcutLabel.isEmpty ? "" : " (\(controller.dictationShortcutLabel))"
            Button {
                controller.startDictation()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("Dictate")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .buttonStyle(QuillPrimaryCapsuleStyle(height: 30, horizontalPadding: 14))
            .disabled(controller.isTidyingMarkdown)
            .help(String(localized: "Dictate live into this note\(shortcutSuffix)", comment: "Tooltip for the Dictate button in Quill."))

        case .recording:
            Button {
                controller.stopDictation()
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(MurderUI.crimson)
                        .frame(width: 7, height: 7)

                    DitheredAudioWave(
                        levelProvider: { appController.audioLevel },
                        dotPitch: 2.0,
                        adaptiveAppearance: true
                    )
                    .frame(width: 54, height: 18)

                    Text("Stop")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MurderUI.crimson)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 13)
                .frame(height: 30)
                .glassEffect(.regular.interactive(), in: .capsule)
                .background(MurderUI.crimsonFill, in: .capsule)
                .overlay(Capsule().strokeBorder(MurderUI.crimsonStroke, lineWidth: 1))
                .clipShape(Capsule())
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help("Stop dictating and insert final transcript (Esc to cancel)")

        case .transcribing:
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.mini)
                Text("Transcribing…")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(OB.text)
                    .lineLimit(1)
            }
            .padding(.horizontal, 13)
            .frame(height: 30)
            .glassEffect(.regular, in: .capsule)
            .background(OB.cardFill, in: .capsule)
            .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 0.85))
        }
    }

    private var tidyButton: some View {
        QuillGlassActionButton(
            title: controller.isTidyingMarkdown
                ? "Tidying…"
                : (controller.hasTextSelection ? "Tidy Selection" : "Tidy into Markdown"),
            systemImage: "sparkles",
            isLoading: controller.isTidyingMarkdown,
            isDisabled: !canTidy,
            accentTint: canTidy ? QuillUI.emerald : nil
        ) {
            controller.tidyMarkdown()
        }
        .help(tidyTooltip)
    }

    private func undoTidyStrip(isSelection: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(QuillUI.emerald)

            Text(isSelection ? "Selection tidied into Markdown." : "Note tidied into Markdown with Apple Intelligence.")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(OB.text)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button {
                controller.undoLastTidy()
            } label: {
                Text("Undo")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(OB.text)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(MurderUI.subtleSurface, in: .capsule)
                    .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 0.85))
            }
            .buttonStyle(.plain)
            .disabled(controller.isDictating || controller.isTidyingMarkdown)
            .opacity(controller.isDictating || controller.isTidyingMarkdown ? 0.45 : 1)

            Button {
                controller.dismissUndoTidyBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(OB.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss banner")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(QuillUI.emeraldFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(QuillUI.emeraldStroke, lineWidth: 0.85)
        )
    }

    private var rawMarkdownView: some View {
        let encoded = NoteMarkdownCodec.encode(document)
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Raw Markdown (including YAML frontmatter)")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(OB.secondary)
                        Spacer()
                        Button("Back to Editor") {
                            controller.showRawMarkdown = false
                        }
                        .buttonStyle(GlassCapsuleStyle(small: true))
                    }

                    Text(verbatim: encoded)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(OB.text)
                        .lineSpacing(4.5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                        .obCard(radius: 16)
                }
                .frame(maxWidth: 780, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

// MARK: - Compact Formatting Toolbar

private struct QuillFormattingBar: View {
    @ObservedObject var controller: QuillController
    let dictationShortcutLabel: String

    private var isFormattingDisabled: Bool {
        controller.isDictating || controller.isTidyingMarkdown
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            HStack(spacing: 2) {
                Group {
                    FormatButton(label: "H", tooltip: "Cycle Heading (H1 / H2 / H3)") {
                        controller.applyFormatting(.headingCycle)
                    }
                    formatDivider
                    FormatIconButton(symbol: "bold", tooltip: "Bold (⌘B)") {
                        controller.applyFormatting(.bold)
                    }
                    FormatIconButton(symbol: "italic", tooltip: "Italic (⌘I)") {
                        controller.applyFormatting(.italic)
                    }
                    FormatIconButton(symbol: "strikethrough", tooltip: "Strikethrough") {
                        controller.applyFormatting(.strikethrough)
                    }
                    FormatIconButton(symbol: "chevron.left.forwardslash.chevron.right", tooltip: "Inline Code (⌘E)") {
                        controller.applyFormatting(.inlineCode)
                    }
                    FormatIconButton(symbol: "curlybraces.square", tooltip: "Code Block") {
                        controller.applyFormatting(.codeBlock)
                    }
                    formatDivider
                    FormatIconButton(symbol: "list.bullet", tooltip: "Bullet List (⌘⇧8)") {
                        controller.applyFormatting(.bulletList)
                    }
                    FormatIconButton(symbol: "list.number", tooltip: "Numbered List (⌘⇧7)") {
                        controller.applyFormatting(.numberedList)
                    }
                    FormatIconButton(symbol: "checklist", tooltip: "Task Checklist (⌘⇧X)") {
                        controller.applyFormatting(.checklist)
                    }
                    formatDivider
                    FormatIconButton(symbol: "text.quote", tooltip: "Blockquote (⌘⇧.)") {
                        controller.applyFormatting(.blockquote)
                    }
                    FormatIconButton(symbol: "minus", tooltip: "Horizontal Divider") {
                        controller.applyFormatting(.divider)
                    }
                }
                .disabled(isFormattingDisabled)

                Spacer(minLength: 8)

                if controller.isRecordingDictation {
                    Text("Esc to cancel")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MurderUI.crimson.opacity(0.85))
                        .lineLimit(1)
                } else if !dictationShortcutLabel.isEmpty {
                    Text("\(dictationShortcutLabel) to dictate")
                        .font(.system(size: 11))
                        .foregroundStyle(OB.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 36)
        }
    }

    private var formatDivider: some View {
        Rectangle()
            .fill(MurderUI.hairline)
            .frame(width: 1, height: 14)
            .padding(.horizontal, 4)
    }
}

private struct FormatButton: View {
    let label: String
    let tooltip: LocalizedStringKey
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(hovering && isEnabled ? OB.text : OB.secondary)
                .frame(width: 26, height: 24)
                .background(hovering && isEnabled ? MurderUI.rowHover : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .help(tooltip)
    }
}

private struct FormatIconButton: View {
    let symbol: String
    let tooltip: LocalizedStringKey
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering && isEnabled ? OB.text : OB.secondary)
                .frame(width: 26, height: 24)
                .background(hovering && isEnabled ? MurderUI.rowHover : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .help(tooltip)
    }
}

// MARK: - Empty Workspace

private struct QuillEmptyWorkspaceView: View {
    @ObservedObject var controller: QuillController

    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            PixelQuillIcon(size: 56)
                .shadow(color: .black.opacity(0.18), radius: 8, y: 4)

            VStack(spacing: 6) {
                Text("Voice-ready Markdown notes")
                    .font(.system(size: 20, weight: .bold))
                    .tracking(-0.35)
                    .foregroundStyle(OB.text)

                Text("Write in live Markdown or speak directly into a note. Everything saves locally as plain .md files in your notes folder.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(OB.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2.5)
                    .frame(maxWidth: 420)
            }

            HStack(spacing: 10) {
                Button {
                    controller.createNewNote()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13, weight: .semibold))
                        Text("New Note")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                }
                .buttonStyle(QuillPrimaryCapsuleStyle(height: 36, horizontalPadding: 18))

                Button {
                    controller.createNewNote(startDictating: true)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(QuillUI.emerald)
                        Text("New Voice Note")
                    }
                }
                .buttonStyle(GlassCapsuleStyle(small: false))
            }
            .padding(.top, 4)

            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Header Chrome Helpers (matching Conspiracy's 30pt Liquid Glass controls)

private struct QuillSectionBadge: View {
    let isDictating: Bool

    var body: some View {
        HStack(spacing: 6) {
            PixelQuillIcon(size: 15)

            Text("Quill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(OB.text.opacity(0.84))

            Text(verbatim: "·")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(OB.tertiary)

            HStack(spacing: 4.5) {
                if isDictating {
                    Circle()
                        .fill(MurderUI.crimson)
                        .frame(width: 5.5, height: 5.5)
                }
                Text(isDictating ? "Dictating" : "Note")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isDictating ? MurderUI.crimson : OB.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct QuillPrimaryCapsuleStyle: ButtonStyle {
    var height: CGFloat = 30
    var horizontalPadding: CGFloat = 14

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(OB.primaryForeground)
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background {
                Capsule()
                    .fill(OB.primaryGradient)
                    .overlay(
                        Capsule()
                            .strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                            .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                    )
            }
            .shadow(color: .black.opacity(isEnabled ? 0.22 : 0), radius: 7, y: 2.5)
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.45)
            .brightness(configuration.isPressed ? -0.05 : 0)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct QuillGlassActionButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var isLoading: Bool = false
    let isDisabled: Bool
    var accentTint: Color? = nil
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accentTint ?? OB.text)
                }
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(OB.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 13)
            .frame(height: 30)
            .glassEffect(.regular.interactive(), in: .capsule)
            .background(isHovered && !isDisabled ? MurderUI.surfaceHover : OB.cardFill, in: .capsule)
            .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 0.85))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

private struct QuillHeaderCircleButton: View {
    let systemImage: String
    let isActive: Bool
    var activeColor: Color = .corvanibAccent
    let tooltip: LocalizedStringKey
    let accessibilityLabel: LocalizedStringKey
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isActive ? .white : OB.text)
                .frame(width: 30, height: 30)
                .glassEffect(.regular.interactive(), in: Circle())
                .background(
                    isActive
                        ? AnyShapeStyle(activeColor)
                        : AnyShapeStyle(isHovered ? MurderUI.surfaceHover : OB.cardFill),
                    in: Circle()
                )
                .overlay(Circle().strokeBorder(OB.cardStroke, lineWidth: 0.85))
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct QuillOverflowMenu<MenuContent: View>: View {
    let tooltip: LocalizedStringKey
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var isHovered = false

    var body: some View {
        Menu {
            menuContent()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(OB.text)
                .frame(width: 30, height: 30)
                .glassEffect(.regular.interactive(), in: Circle())
                .background(isHovered ? MurderUI.surfaceHover : OB.cardFill, in: Circle())
                .overlay(Circle().strokeBorder(OB.cardStroke, lineWidth: 0.85))
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 30, height: 30)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(tooltip)
    }
}
