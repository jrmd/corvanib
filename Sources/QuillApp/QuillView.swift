import AppKit
import CorvanibCore
import SwiftUI

// MARK: - Quill Design Tokens

enum QuillUI {
    /// Monochrome obsidian-ink / warm-bone accent surfaces matching Corvanib's core palette.
    static let accentFill = Color(
        light: Color(red: 0.110, green: 0.106, blue: 0.129).opacity(0.10),
        dark: Color.corvanibBone.opacity(0.13)
    )
    static let accentHoverFill = Color(
        light: Color(red: 0.110, green: 0.106, blue: 0.129).opacity(0.16),
        dark: Color.corvanibBone.opacity(0.19)
    )
    static let accentStroke = Color(
        light: Color(red: 0.110, green: 0.106, blue: 0.129).opacity(0.24),
        dark: Color.corvanibBone.opacity(0.26)
    )

    /// Preserved for synced status indicator dot and shared cross-view references.
    static let emerald = Color.corvanibGreen
    static let emeraldFill = Color.corvanibGreen.opacity(0.14)

    static let tooltipFill = Color(
        light: Color(red: 0.992, green: 0.986, blue: 0.978).opacity(0.86),
        dark: Color(red: 0.133, green: 0.133, blue: 0.153).opacity(0.88)
    )
    static let tooltipStroke = Color(
        light: Color.black.opacity(0.11),
        dark: Color.white.opacity(0.16)
    )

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
    @ObservedObject var ipc: QuillIPCClient

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var pendingDelete: NoteSummary?
    @State private var pendingDeleteImageStats: (count: Int, totalBytes: Int64) = (0, 0)
    @FocusState private var sidebarSearchFocused: Bool

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            QuillSidebar(
                controller: controller,
                ipc: ipc,
                searchFocused: $sidebarSearchFocused,
                onDeleteRequest: { summary in
                    pendingDeleteImageStats = controller.removableImageStats(for: summary)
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
                set: {
                    if !$0 {
                        pendingDelete = nil
                        pendingDeleteImageStats = (0, 0)
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            if pendingDeleteImageStats.count > 0 {
                let count = pendingDeleteImageStats.count
                Button(
                    count == 1 ? "Move Note & Image to Trash" : "Move Note & \(count) Images to Trash",
                    role: .destructive
                ) {
                    if let target = pendingDelete {
                        controller.moveToTrash(summary: target, deleteUnreferencedImages: true)
                    }
                    pendingDelete = nil
                    pendingDeleteImageStats = (0, 0)
                }
                Button("Move Note Only (Keep Images)") {
                    if let target = pendingDelete {
                        controller.moveToTrash(summary: target, deleteUnreferencedImages: false)
                    }
                    pendingDelete = nil
                    pendingDeleteImageStats = (0, 0)
                }
            } else {
                Button("Move to Trash", role: .destructive) {
                    if let target = pendingDelete {
                        controller.moveToTrash(summary: target)
                    }
                    pendingDelete = nil
                    pendingDeleteImageStats = (0, 0)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDelete = nil
                pendingDeleteImageStats = (0, 0)
            }
        } message: {
            if let target = pendingDelete {
                if pendingDeleteImageStats.count > 0 {
                    let count = pendingDeleteImageStats.count
                    let sizeLabel = NoteImages.formattedByteSize(pendingDeleteImageStats.totalBytes)
                    Text(
                        count == 1
                            ? "“\(target.displayTitle)” uses 1 image (\(sizeLabel)) that isn’t referenced by any other note. Everything goes to the macOS Trash."
                            : "“\(target.displayTitle)” uses \(count) images (\(sizeLabel)) that aren’t referenced by any other note. Everything goes to the macOS Trash."
                    )
                } else {
                    Text("“\(target.displayTitle)” will be moved to the macOS Trash. You can restore it from Finder at any time.")
                }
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
                        ipc: ipc,
                        document: document,
                        onDeleteRequest: {
                            if let url = document.fileURL {
                                let summary = document.makeSummary(fileURL: url)
                                pendingDeleteImageStats = controller.removableImageStats(for: summary)
                                pendingDelete = summary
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
                .foregroundStyle(Color.corvanibGreen)
            Text(verbatim: message)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(OB.text)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .background(OB.cardFill, in: .capsule)
        .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 0.85))
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    }

    /// Global Quill window keyboard shortcuts (`⌘N`, `⌘⇧N`, `⌘F`, `⌘K`, `⌘[`, `⌘]`, `⌘⇧C`, `⌘⇧O`, `⌘⇧T`).
    private var keyboardShortcutBindings: some View {
        Group {
            Button("") { controller.createNewNote() }
                .keyboardShortcut("n", modifiers: .command)
            Button("") { controller.createNewNote(startDictating: true) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("") { sidebarSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
            Button("") {
                guard controller.activeDocument != nil, !controller.showRawMarkdown else { return }
                controller.applyFormatting(.wikilink)
            }
            .keyboardShortcut("k", modifiers: .command)
            Button("") {
                guard controller.canGoBack else { return }
                controller.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            Button("") {
                guard controller.canGoForward else { return }
                controller.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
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
                      controller.tidierIsAvailable,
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
    @ObservedObject var ipc: QuillIPCClient
    var searchFocused: FocusState<Bool>.Binding
    let onDeleteRequest: (NoteSummary) -> Void

    @State private var isTagFilterPopoverPresented = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                brandHeader
                primaryActionRow
                searchAndTagFilterRow
                if let activeTag = controller.selectedTag {
                    activeTagFilterBar(activeTag)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 12)
            .animation(.easeOut(duration: 0.14), value: controller.selectedTag)

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)
                .padding(.horizontal, 14)

            noteList
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            sidebarFooter
        }
        .onChange(of: controller.allTags.isEmpty) { _, isEmpty in
            if isEmpty {
                isTagFilterPopoverPresented = false
            }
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
        }
        .padding(.horizontal, 2)
    }

    private var primaryActionRow: some View {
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

            QuillVoiceNoteCircleButton(isDisabled: controller.isDictating) {
                controller.createNewNote(startDictating: true)
            }
        }
    }

    private var searchAndTagFilterRow: some View {
        HStack(spacing: 6) {
            searchField

            if !controller.allTags.isEmpty {
                QuillSidebarTagFilterButton(
                    isActive: controller.selectedTag != nil,
                    activeTag: controller.selectedTag,
                    tagCount: controller.allTags.count
                ) {
                    isTagFilterPopoverPresented.toggle()
                }
                .popover(isPresented: $isTagFilterPopoverPresented, arrowEdge: .bottom) {
                    QuillSidebarTagFilterPopover(
                        allTags: controller.allTags,
                        totalNoteCount: controller.notes.count,
                        selectedTag: controller.selectedTag,
                        onSelectAll: {
                            controller.selectTagFilter(nil)
                            isTagFilterPopoverPresented = false
                        },
                        onSelectTag: { tag in
                            controller.toggleTagFilter(tag)
                            isTagFilterPopoverPresented = false
                        }
                    )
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

    private func activeTagFilterBar(_ activeTag: String) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "tag.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.corvanibAccent)
                    .accessibilityHidden(true)

                Text("Filtered:")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(OB.secondary)

                Button {
                    if !controller.allTags.isEmpty {
                        isTagFilterPopoverPresented = true
                    }
                } label: {
                    Text(verbatim: "#\(activeTag)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.corvanibAccent)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Change tag filter", comment: "Tooltip on active sidebar tag filter pill in Quill."))

                Button {
                    controller.selectTagFilter(nil)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(OB.secondary)
                        .frame(width: 15, height: 15)
                        .background(MurderUI.subtleSurface, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Clear #\(activeTag) tag filter", comment: "Accessibility label for clearing the active tag filter in Quill sidebar."))
                .help(String(localized: "Clear tag filter", comment: "Tooltip for clearing the active tag filter in Quill sidebar."))
            }
            .padding(.leading, 9)
            .padding(.trailing, 5)
            .frame(height: 24)
            .background(QuillUI.accentFill, in: Capsule())
            .overlay(Capsule().strokeBorder(QuillUI.accentStroke, lineWidth: 0.85))

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var noteList: some View {
        let sections = controller.groupedNotes
        let isFiltered = !controller.searchQuery.isEmpty || controller.selectedTag != nil
        if sections.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: isFiltered ? "magnifyingglass" : "doc.text")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(OB.tertiary)
                Text(isFiltered ? "No matching notes" : "No notes yet")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(OB.secondary)
                if !isFiltered {
                    Text("Markdown notes saved in your folder appear here automatically.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(OB.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                } else if controller.selectedTag != nil {
                    Button {
                        controller.selectTagFilter(nil)
                    } label: {
                        Text("Clear tag filter")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.corvanibAccent)
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(QuillUI.accentFill, in: .capsule)
                            .overlay(Capsule().strokeBorder(QuillUI.accentStroke, lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.notes) { note in
                                QuillSidebarNoteRow(
                                    note: note,
                                    isSelected: controller.selectedNoteID == note.id,
                                    activeTagFilter: controller.selectedTag,
                                    onSelect: { controller.selectNote(note.id) },
                                    onTogglePin: { controller.togglePin(for: note) },
                                    onDuplicate: { controller.duplicate(summary: note) },
                                    onCopyMarkdown: { _ = controller.copyMarkdown(for: note) },
                                    onReveal: { controller.revealInFinder(for: note) },
                                    onDelete: { onDeleteRequest(note) }
                                )
                            }
                        } header: {
                            Text(verbatim: QuillUI.localizedGroupTitle(for: section.group))
                                .textCase(.uppercase)
                                .font(.system(size: 10.5, weight: .semibold))
                                .tracking(0.65)
                                .foregroundStyle(OB.tertiary)
                                .padding(.horizontal, 10)
                                .padding(.top, section.id == sections.first?.id ? 0 : 10)
                                .padding(.bottom, 2)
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

                if ipc.gitSyncState.isEnabled {
                    RemoteGitSyncSidebarButton(
                        state: ipc.gitSyncState,
                        onSyncNow: { ipc.requestSyncNow() }
                    )
                }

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
                    Divider()
                    if ipc.gitSyncState.isEnabled {
                        Button {
                            ipc.requestSyncNow()
                        } label: {
                            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(ipc.gitSyncState.isSyncing)
                        Button {
                            ipc.requestOpenSyncSettings()
                        } label: {
                            Label("Git Sync Settings…", systemImage: "gearshape")
                        }
                    } else {
                        Button {
                            ipc.requestOpenSyncSettings()
                        } label: {
                            Label("Set up Git Sync…", systemImage: "arrow.triangle.2.circlepath")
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
    var isDisabled: Bool = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "mic.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(OB.text)
                .frame(width: 36, height: 36)
                .glassEffect(.regular.interactive(), in: Circle())
                .background(isHovered && !isDisabled ? MurderUI.surfaceHover : OB.cardFill, in: Circle())
                .overlay(Circle().strokeBorder(OB.cardStroke, lineWidth: 0.85))
                .clipShape(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.42 : 1)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help("New Voice Note (⌘⇧N)")
        .accessibilityLabel("New Voice Note")
    }
}

private struct QuillSidebarTagFilterButton: View {
    let isActive: Bool
    let activeTag: String?
    let tagCount: Int
    let action: () -> Void

    @State private var isHovered = false

    private var helpText: String {
        if let activeTag {
            return String(
                localized: "Filtered by #\(activeTag) — click to change tag",
                comment: "Tooltip on sidebar tag filter button when a tag filter is active."
            )
        }
        return tagCount == 1
            ? String(localized: "Filter by tag (1 tag)", comment: "Tooltip on sidebar tag filter button with 1 tag.")
            : String(localized: "Filter by tag (\(tagCount) tags)", comment: "Tooltip on sidebar tag filter button with multiple tags.")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            Image(systemName: isActive ? "tag.fill" : "tag")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isActive ? Color.corvanibAccent : (isHovered ? OB.text : OB.secondary))
                .frame(width: 31, height: 31)
                .background {
                    if isActive {
                        shape.fill(isHovered ? QuillUI.accentHoverFill : QuillUI.accentFill)
                    } else if isHovered {
                        shape.fill(MurderUI.rowHover)
                    } else {
                        shape.fill(MurderUI.subtleSurface)
                    }
                }
                .overlay(
                    shape.strokeBorder(
                        isActive ? QuillUI.accentStroke : MurderUI.hairline,
                        lineWidth: 1
                    )
                )
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(helpText)
        .accessibilityLabel(String(localized: "Filter by tag", comment: "Accessibility label for sidebar tag filter button in Quill."))
    }
}

private struct QuillSidebarTagFilterPopover: View {
    let allTags: [NoteTagCount]
    let totalNoteCount: Int
    let selectedTag: String?
    let onSelectAll: () -> Void
    let onSelectTag: (String) -> Void

    @State private var query: String = ""
    @FocusState private var searchFocused: Bool

    private var matchingTags: [NoteTagCount] {
        let cleaned = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard !cleaned.isEmpty else { return allTags }
        return allTags.filter { $0.tag.localizedCaseInsensitiveContains(cleaned) }
    }

    var body: some View {
        let filtered = matchingTags
        let listHeight: CGFloat = filtered.isEmpty ? 42 : min(CGFloat(filtered.count) * 30 + 10, 206)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(OB.tertiary)
                    .accessibilityHidden(true)

                TextField("Filter tags…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(OB.text)
                    .focused($searchFocused)
                    .onSubmit {
                        if let first = filtered.first {
                            onSelectTag(first.tag)
                        }
                    }

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(OB.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear tag search")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(MurderUI.subtleSurface, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .strokeBorder(MurderUI.hairline, lineWidth: 0.9)
            )
            .padding(.horizontal, 9)
            .padding(.vertical, 8)

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            QuillTagPopoverRow(
                label: String(localized: "All Notes", comment: "Tag filter popover row to clear tag filtering and show all notes."),
                count: totalNoteCount,
                isActive: selectedTag == nil,
                systemImage: "doc.text",
                action: onSelectAll
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 5)

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            if filtered.isEmpty {
                Text("No matching tags")
                    .font(.system(size: 11.5))
                    .foregroundStyle(OB.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .frame(height: listHeight)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered) { item in
                            let isActive = selectedTag?.caseInsensitiveCompare(item.tag) == .orderedSame
                            QuillTagPopoverRow(
                                label: "#\(item.tag)",
                                count: item.count,
                                isActive: isActive,
                                systemImage: nil
                            ) {
                                onSelectTag(item.tag)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                }
                .scrollIndicators(.automatic)
                .frame(height: listHeight)
            }
        }
        .frame(width: 244)
        .onAppear {
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
    }
}

private struct QuillTagPopoverRow: View {
    let label: String
    let count: Int
    let isActive: Bool
    let systemImage: String?
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isActive ? Color.corvanibAccent : OB.tertiary)
                        .frame(width: 13)
                }

                Text(verbatim: label)
                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(OB.text)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                Text(verbatim: "\(count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(isActive ? OB.secondary : OB.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        isActive ? QuillUI.accentFill : MurderUI.subtleSurface,
                        in: Capsule()
                    )

                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.corvanibAccent)
                    .opacity(isActive ? 1 : 0)
                    .frame(width: 12)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background {
                if isActive {
                    shape.fill(QuillUI.accentFill)
                } else if isHovered {
                    shape.fill(MurderUI.rowHover)
                }
            }
            .overlay(
                shape.strokeBorder(isActive ? QuillUI.accentStroke : .clear, lineWidth: 0.75)
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.1), value: isHovered)
    }
}

private struct QuillSidebarNoteRow: View {
    let note: NoteSummary
    let isSelected: Bool
    let activeTagFilter: String?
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
                            .foregroundStyle(isSelected ? Color.corvanibAccent : OB.secondary)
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

                if !note.tags.isEmpty {
                    let visibleTags = Array(note.tags.prefix(3))
                    let overflowCount = max(0, note.tags.count - visibleTags.count)
                    HStack(spacing: 4) {
                        ForEach(visibleTags, id: \.self) { tag in
                            let isHighlighted = activeTagFilter?.caseInsensitiveCompare(tag) == .orderedSame
                            Text(verbatim: "#\(tag)")
                                .font(.system(size: 10, weight: isHighlighted ? .semibold : .medium))
                                .foregroundStyle(isHighlighted ? Color.corvanibAccent : OB.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    isHighlighted ? QuillUI.accentFill : MurderUI.subtleSurface,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        isHighlighted ? QuillUI.accentStroke : MurderUI.hairline,
                                        lineWidth: 0.65
                                    )
                                )
                        }
                        if overflowCount > 0 {
                            Text(verbatim: "+\(overflowCount)")
                                .font(.system(size: 10, weight: .medium).monospacedDigit())
                                .foregroundStyle(OB.tertiary)
                                .padding(.leading, 1)
                        }
                    }
                    .padding(.top, 1)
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
    @ObservedObject var ipc: QuillIPCClient
    let document: NoteDocument
    let onDeleteRequest: () -> Void

    @FocusState private var titleFocused: Bool
    @State private var titleDraft: String = ""
    @State private var isBacklinksExpanded: Bool = true
    @State private var isImagesPopoverPresented: Bool = false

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

    private var hasNonWhitespaceBody: Bool {
        document.body.contains(where: { !$0.isWhitespace })
    }

    private var canTidy: Bool {
        controller.tidierIsAvailable
            && !controller.isTidyingMarkdown
            && !controller.isDictating
            && hasNonWhitespaceBody
    }

    private var tidyPopoverTitle: String {
        if controller.isTidyingMarkdown {
            return String(localized: "Tidying into Markdown…", comment: "Hover popover title while Markdown tidy is running in Quill.")
        }
        if controller.hasTextSelection {
            return String(localized: "Tidy Selection into Markdown", comment: "Hover popover title for tidying selected text into Markdown in Quill.")
        }
        return String(localized: "Tidy into Markdown", comment: "Hover popover title for tidying a note into Markdown in Quill.")
    }

    private var tidyPopoverDetail: String {
        if controller.isTidyingMarkdown {
            return String(localized: "Formatting with Apple Intelligence", comment: "Hover popover detail while Markdown tidy is running in Quill.")
        }
        if !controller.tidierIsAvailable {
            return controller.tidierAvailabilityReason
        }
        if controller.isDictating {
            return String(localized: "Finish dictation to tidy note", comment: "Hover popover detail when Tidy is disabled during dictation in Quill.")
        }
        if !hasNonWhitespaceBody {
            return String(localized: "Add some text to tidy into Markdown", comment: "Hover popover detail when Tidy is disabled on an empty note in Quill.")
        }
        if controller.hasTextSelection {
            return String(localized: "Clean up selection with Apple Intelligence", comment: "Hover popover detail for tidying selected text in Quill.")
        }
        return String(localized: "Structure note with Apple Intelligence", comment: "Hover popover detail for tidying a note in Quill.")
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 28)
                .padding(.top, 6)
                .padding(.bottom, 14)
                .zIndex(100)

            if let undoBanner = controller.undoTidyBanner, undoBanner.noteID == document.id {
                undoTidyStrip(isSelection: undoBanner.isSelectionTidy)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(10)
            }

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            if let conflict = ipc.syncConflicts.first {
                syncConflictStrip(conflict, extraCount: max(0, ipc.syncConflicts.count - 1))
                    .padding(.horizontal, 28)
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(9)
            }

            if controller.showRawMarkdown {
                rawMarkdownView
            } else {
                GeometryReader { editorGeo in
                    ZStack(alignment: .topLeading) {
                        QuillMarkdownEditor(
                            noteID: document.id,
                            text: document.body,
                            reloadToken: controller.editorReloadToken,
                            isDictating: controller.isDictating,
                            wikilinkResolutionSignature: controller.wikilinkResolutionSignature,
                            controller: controller
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if let autocomplete = controller.wikilinkAutocomplete {
                            QuillWikilinkAutocompletePopover(
                                controller: controller,
                                state: autocomplete,
                                containerSize: editorGeo.size
                            )
                            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
                            .zIndex(50)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.easeOut(duration: 0.12), value: controller.wikilinkAutocomplete != nil)

                if !controller.activeBacklinks.isEmpty {
                    QuillBacklinksFooter(
                        backlinks: controller.activeBacklinks,
                        isExpanded: $isBacklinksExpanded,
                        onOpenNote: { noteID in
                            controller.openBacklink(noteID)
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                QuillFormattingBar(
                    controller: controller,
                    dictationShortcutLabel: controller.dictationShortcutLabel
                )
            }
        }
        .animation(.easeOut(duration: 0.16), value: controller.undoTidyBanner)
        .animation(.easeOut(duration: 0.16), value: ipc.syncConflicts.first?.id)
        .animation(.easeOut(duration: 0.16), value: controller.showRawMarkdown)
        .animation(.easeOut(duration: 0.16), value: controller.activeBacklinks.isEmpty)
        .onAppear {
            titleDraft = document.title
            isBacklinksExpanded = controller.activeBacklinks.count <= 3
        }
        .onChange(of: document.id) { _, _ in
            titleDraft = document.title
            isBacklinksExpanded = controller.activeBacklinks.count <= 3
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
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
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
                    if !controller.activeNoteImages.isEmpty {
                        let imageCount = controller.activeNoteImages.count
                        Text(verbatim: "·")
                        Button {
                            isImagesPopoverPresented.toggle()
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "photo")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(imageCount == 1 ? "1 image" : "\(imageCount) images")
                                    .monospacedDigit()
                            }
                            .foregroundStyle(isImagesPopoverPresented ? OB.text : OB.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                isImagesPopoverPresented ? MurderUI.rowHover : .clear,
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Manage images in this note", comment: "Tooltip on the note image count metadata pill in Quill."))
                    }
                    Text(verbatim: "·")
                    Text(verbatim: savedStatusText)
                }
                .font(.system(size: 12))
                .foregroundStyle(OB.secondary)
                .lineLimit(1)
                .popover(isPresented: $isImagesPopoverPresented, arrowEdge: .bottom) {
                    QuillNoteImagesPopover(controller: controller)
                }

                QuillNoteTagStrip(controller: controller, tags: document.tags)
                    .padding(.top, 3)
            }

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    if controller.canGoBack || controller.canGoForward {
                        HStack(spacing: 6) {
                            QuillHeaderCircleButton(
                                systemImage: "chevron.left",
                                isDisabled: !controller.canGoBack || controller.isDictating,
                                tooltipTitle: String(localized: "Back", comment: "Hover popover title for navigating back to the previous Quill note."),
                                tooltipShortcut: "⌘[",
                                tooltipAlignment: .leading,
                                accessibilityLabel: String(localized: "Back", comment: "Accessibility label for navigating back to the previous Quill note.")
                            ) {
                                controller.goBack()
                            }

                            QuillHeaderCircleButton(
                                systemImage: "chevron.right",
                                isDisabled: !controller.canGoForward || controller.isDictating,
                                tooltipTitle: String(localized: "Forward", comment: "Hover popover title for navigating forward to the next Quill note."),
                                tooltipShortcut: "⌘]",
                                tooltipAlignment: .leading,
                                accessibilityLabel: String(localized: "Forward", comment: "Accessibility label for navigating forward to the next Quill note.")
                            ) {
                                controller.goForward()
                            }
                        }
                        .transition(.scale(scale: 0.85).combined(with: .opacity))

                        Rectangle()
                            .fill(MurderUI.hairline)
                            .frame(width: 1, height: 16)
                            .padding(.horizontal, 1)
                            .transition(.opacity)
                    }

                    dictateControl

                    if controller.isRecordingDictation {
                        QuillHeaderCircleButton(
                            systemImage: "xmark",
                            tooltipTitle: String(localized: "Cancel dictation", comment: "Hover popover title for canceling live dictation in Quill."),
                            tooltipShortcut: "Esc",
                            tooltipAlignment: .leading,
                            accessibilityLabel: String(localized: "Cancel dictation", comment: "Accessibility label for canceling live dictation in Quill.")
                        ) {
                            controller.cancelDictation()
                        }
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                    }

                    tidyButton

                    Spacer(minLength: 8)

                    QuillHeaderCircleButton(
                        systemImage: document.isPinned ? "pin.fill" : "pin",
                        isActive: document.isPinned,
                        tooltipTitle: document.isPinned
                            ? String(localized: "Unpin note", comment: "Hover popover title for unpinning the active note in Quill.")
                            : String(localized: "Pin note", comment: "Hover popover title for pinning the active note in Quill."),
                        tooltipAlignment: .trailing,
                        accessibilityLabel: document.isPinned
                            ? String(localized: "Unpin note", comment: "Accessibility label for unpinning the active note in Quill.")
                            : String(localized: "Pin note", comment: "Accessibility label for pinning the active note in Quill.")
                    ) {
                        controller.togglePinActive()
                    }

                    QuillOverflowMenu(
                        tooltipTitle: String(localized: "More actions", comment: "Hover popover title for the note overflow menu in Quill.")
                    ) {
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

                        if controller.tidierIsAvailable {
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

                        Button {
                            isImagesPopoverPresented = true
                        } label: {
                            let count = controller.activeNoteImages.count
                            Label(
                                count > 0 ? "Manage Images (\(count))…" : "Manage Images…",
                                systemImage: "photo.on.rectangle.angled"
                            )
                        }

                        Divider()

                        Button(role: .destructive, action: onDeleteRequest) {
                            Label("Move to Trash", systemImage: "trash")
                        }
                    }
                }
                .animation(.spring(response: 0.28, dampingFraction: 0.84), value: controller.dictationPhase)
                .animation(.easeOut(duration: 0.16), value: controller.canGoBack || controller.canGoForward)
            }
            .zIndex(100)
        }
    }

    @ViewBuilder
    private var dictateControl: some View {
        switch controller.dictationPhase {
        case .idle:
            QuillHeaderCircleButton(
                systemImage: "mic.fill",
                isDisabled: controller.isTidyingMarkdown,
                tooltipTitle: String(localized: "Dictate", comment: "Hover popover title for the Dictate icon button in Quill."),
                tooltipDetail: controller.isTidyingMarkdown
                    ? String(localized: "Wait for Markdown tidy to finish", comment: "Hover popover detail when Dictate is disabled during tidying.")
                    : String(localized: "Transcribe voice into note", comment: "Hover popover detail for the Dictate icon button in Quill."),
                tooltipShortcut: controller.dictationShortcutLabel.isEmpty ? nil : controller.dictationShortcutLabel,
                tooltipAlignment: .leading,
                accessibilityLabel: String(localized: "Dictate", comment: "Accessibility label for the Dictate button in Quill.")
            ) {
                controller.startDictation()
            }

        case .recording:
            Button {
                controller.stopDictation()
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(MurderUI.crimson)
                        .frame(width: 7, height: 7)

                    DitheredAudioWave(
                        levelProvider: { ipc.audioLevel },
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
            .contentShape(.capsule)
            .quillHoverTooltip(
                String(localized: "Stop dictation", comment: "Hover popover title for stopping live dictation in Quill."),
                detail: String(localized: "Insert final transcript", comment: "Hover popover detail for stopping live dictation in Quill."),
                alignment: .leading
            )
            .accessibilityLabel(String(localized: "Stop dictation", comment: "Accessibility label for stopping live dictation in Quill."))

        case .transcribing:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 30, height: 30)
                .glassEffect(.regular, in: Circle())
                .background(OB.cardFill, in: Circle())
                .overlay(Circle().strokeBorder(OB.cardStroke, lineWidth: 0.85))
                .clipShape(Circle())
                .contentShape(Circle())
                .quillHoverTooltip(
                    String(localized: "Finishing dictation…", comment: "Hover popover title while dictation is finalizing in Quill."),
                    detail: String(localized: "Inserting transcript into note", comment: "Hover popover detail while dictation is finalizing in Quill."),
                    alignment: .leading
                )
                .accessibilityLabel(String(localized: "Finishing dictation", comment: "Accessibility label while dictation is finalizing in Quill."))
        }
    }

    private var tidyButton: some View {
        QuillHeaderCircleButton(
            systemImage: "sparkles",
            iconTint: canTidy ? OB.text : OB.secondary,
            isLoading: controller.isTidyingMarkdown,
            isDisabled: !canTidy,
            tooltipTitle: tidyPopoverTitle,
            tooltipDetail: tidyPopoverDetail,
            tooltipShortcut: canTidy && !controller.isTidyingMarkdown ? "⌘⇧T" : nil,
            tooltipAlignment: .leading,
            accessibilityLabel: tidyPopoverTitle
        ) {
            controller.tidyMarkdown()
        }
    }

    private func undoTidyStrip(isSelection: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.corvanibAccent)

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
        .background(QuillUI.accentFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(QuillUI.accentStroke, lineWidth: 0.85)
        )
    }

    private func syncConflictStrip(_ conflict: GitSyncConflictRecord, extraCount: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(OB.amberText)

            HStack(spacing: 6) {
                Text("Sync conflict copy created for “\(conflict.originalTitle)”")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(OB.text)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if extraCount > 0 {
                    Text("+\(extraCount) more")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(OB.amberText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.corvanibAmber.opacity(0.16), in: Capsule())
                }
            }

            Spacer(minLength: 8)

            Button("Open Conflict Copy") {
                ipc.requestOpenConflict(conflict)
            }
            .buttonStyle(GlassCapsuleStyle(small: true))

            Button {
                ipc.requestDismissConflict(conflict)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(OB.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss sync conflict banner")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.corvanibAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.corvanibAmber.opacity(0.32), lineWidth: 0.85)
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
                    formatDivider
                    FormatIconButton(symbol: "link", tooltip: "Link Note (⌘K)") {
                        controller.applyFormatting(.wikilink)
                    }
                }
                .disabled(isFormattingDisabled)

                Spacer(minLength: 8)

                if controller.isRecordingDictation {
                    Text("Esc to cancel")
                        .font(.system(size: 11))
                        .foregroundStyle(OB.tertiary)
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
        ZStack {
            DitheredBackdrop()
                .ignoresSafeArea()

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
}

// MARK: - Header Chrome Helpers (matching Conspiracy's 30pt Liquid Glass controls)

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

// MARK: - Floating AppKit Hover Popover Tooltip

private final class QuillTooltipNSPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class QuillTooltipAnchorBox {
    weak var view: NSView?
}

private final class QuillTooltipAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct QuillTooltipAnchorView: NSViewRepresentable {
    let box: QuillTooltipAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = QuillTooltipAnchorNSView()
        view.wantsLayer = false
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

@MainActor
private final class QuillTooltipPanel {
    static let shared = QuillTooltipPanel()

    private static let shadowInsets = NSEdgeInsets(top: 14, left: 18, bottom: 22, right: 18)
    private static let anchorGap: CGFloat = 8
    private static let screenMargin: CGFloat = 10
    private static let hoverDelay: Duration = .milliseconds(160)

    private lazy var panel: QuillTooltipNSPanel = {
        let panel = QuillTooltipNSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        return panel
    }()

    private var activeOwnerID: UUID?
    private var pendingOwnerID: UUID?
    private var pendingTask: Task<Void, Never>?
    private var mouseMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []
    private weak var observedWindow: NSWindow?

    private init() {}

    func beginHover(
        ownerID: UUID,
        anchorBox: QuillTooltipAnchorBox,
        title: String,
        detail: String?,
        shortcut: String?,
        alignment: HorizontalAlignment
    ) {
        pendingTask?.cancel()
        pendingTask = nil
        pendingOwnerID = ownerID

        if activeOwnerID != nil && activeOwnerID != ownerID {
            panel.orderOut(nil)
            activeOwnerID = nil
        }

        installMouseMonitorIfNeeded()
        if let window = anchorBox.view?.window {
            observeWindowIfNeeded(window)
        }

        pendingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hoverDelay)
            guard let self, !Task.isCancelled, self.pendingOwnerID == ownerID else { return }
            self.pendingTask = nil
            self.pendingOwnerID = nil
            guard let anchorView = anchorBox.view else {
                self.cleanupMonitorsIfIdle()
                return
            }
            self.present(
                ownerID: ownerID,
                anchorView: anchorView,
                title: title,
                detail: detail,
                shortcut: shortcut,
                alignment: alignment,
                animate: true
            )
        }
    }

    func updateIfActive(
        ownerID: UUID,
        anchorBox: QuillTooltipAnchorBox,
        title: String,
        detail: String?,
        shortcut: String?,
        alignment: HorizontalAlignment
    ) {
        if pendingOwnerID == ownerID {
            beginHover(
                ownerID: ownerID,
                anchorBox: anchorBox,
                title: title,
                detail: detail,
                shortcut: shortcut,
                alignment: alignment
            )
            return
        }
        guard activeOwnerID == ownerID, panel.isVisible, let anchorView = anchorBox.view else { return }
        present(
            ownerID: ownerID,
            anchorView: anchorView,
            title: title,
            detail: detail,
            shortcut: shortcut,
            alignment: alignment,
            animate: false
        )
    }

    func endHover(ownerID: UUID) {
        if pendingOwnerID == ownerID {
            pendingTask?.cancel()
            pendingTask = nil
            pendingOwnerID = nil
        }
        if activeOwnerID == ownerID {
            panel.orderOut(nil)
            panel.contentView = nil
            activeOwnerID = nil
        }
        cleanupMonitorsIfIdle()
    }

    func dismissAll() {
        pendingTask?.cancel()
        pendingTask = nil
        pendingOwnerID = nil
        if activeOwnerID != nil || panel.isVisible {
            panel.orderOut(nil)
            panel.contentView = nil
            activeOwnerID = nil
        }
        teardownMonitors()
    }

    private func present(
        ownerID: UUID,
        anchorView: NSView,
        title: String,
        detail: String?,
        shortcut: String?,
        alignment: HorizontalAlignment,
        animate: Bool
    ) {
        guard let window = anchorView.window,
              window.isVisible,
              NSApp.isActive,
              anchorView.bounds.width > 0,
              anchorView.bounds.height > 0 else {
            dismissAll()
            return
        }

        let buttonRectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let buttonRect = window.convertToScreen(buttonRectInWindow)

        let appearance = window.effectiveAppearance
        panel.appearance = appearance

        let rootView = QuillHoverPopoverBubble(
            title: title,
            detail: detail,
            shortcut: shortcut
        )
        .padding(.top, Self.shadowInsets.top)
        .padding(.leading, Self.shadowInsets.left)
        .padding(.bottom, Self.shadowInsets.bottom)
        .padding(.trailing, Self.shadowInsets.right)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.appearance = appearance
        let panelSize = hostingView.fittingSize
        guard panelSize.width > 0, panelSize.height > 0 else { return }

        let bubbleWidth = max(1, panelSize.width - Self.shadowInsets.left - Self.shadowInsets.right)
        let bubbleHeight = max(1, panelSize.height - Self.shadowInsets.top - Self.shadowInsets.bottom)

        let screenFrame = (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let belowBubbleMinY = buttonRect.minY - Self.anchorGap - bubbleHeight
        let aboveBubbleMinY = buttonRect.maxY + Self.anchorGap
        let bubbleMinY: CGFloat
        if belowBubbleMinY >= screenFrame.minY + Self.screenMargin {
            bubbleMinY = belowBubbleMinY
        } else if aboveBubbleMinY + bubbleHeight <= screenFrame.maxY - Self.screenMargin {
            bubbleMinY = aboveBubbleMinY
        } else {
            let maxBubbleMinY = max(screenFrame.minY + Self.screenMargin, screenFrame.maxY - Self.screenMargin - bubbleHeight)
            bubbleMinY = min(max(belowBubbleMinY, screenFrame.minY + Self.screenMargin), maxBubbleMinY)
        }

        let rawBubbleMinX: CGFloat = switch alignment {
        case .leading:
            buttonRect.minX
        case .trailing:
            buttonRect.maxX - bubbleWidth
        default:
            buttonRect.midX - bubbleWidth / 2
        }
        let maxBubbleMinX = max(screenFrame.minX + Self.screenMargin, screenFrame.maxX - Self.screenMargin - bubbleWidth)
        let clampedBubbleMinX = min(max(rawBubbleMinX, screenFrame.minX + Self.screenMargin), maxBubbleMinX)

        let panelFrame = NSRect(
            x: round(clampedBubbleMinX - Self.shadowInsets.left),
            y: round(bubbleMinY - Self.shadowInsets.bottom),
            width: ceil(panelSize.width),
            height: ceil(panelSize.height)
        )

        hostingView.frame = NSRect(origin: .zero, size: panelFrame.size)
        panel.contentView = hostingView
        panel.setFrame(panelFrame, display: true)

        observeWindowIfNeeded(window)
        installMouseMonitorIfNeeded()

        let wasVisibleForOwner = (activeOwnerID == ownerID && panel.isVisible)
        activeOwnerID = ownerID

        if animate && !wasVisibleForOwner {
            panel.alphaValue = 0
            panel.orderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.alphaValue = 1
            panel.orderFront(nil)
        }
    }

    private func installMouseMonitorIfNeeded() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.dismissAll()
            }
            return event
        }
    }

    private func observeWindowIfNeeded(_ window: NSWindow) {
        if observedWindow === window && !windowObservers.isEmpty {
            return
        }
        clearWindowObservers()
        observedWindow = window

        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.dismissAll()
                }
            }
            windowObservers.append(token)
        }
        let appToken = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dismissAll()
            }
        }
        windowObservers.append(appToken)
    }

    private func cleanupMonitorsIfIdle() {
        guard activeOwnerID == nil, pendingOwnerID == nil else { return }
        teardownMonitors()
    }

    private func teardownMonitors() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        clearWindowObservers()
    }

    private func clearWindowObservers() {
        let center = NotificationCenter.default
        for token in windowObservers {
            center.removeObserver(token)
        }
        windowObservers.removeAll()
        observedWindow = nil
    }
}

private struct QuillHoverTooltipModifier: ViewModifier {
    let title: String
    let detail: String?
    let shortcut: String?
    let alignment: HorizontalAlignment

    @State private var ownerID = UUID()
    @State private var anchorBox = QuillTooltipAnchorBox()
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(QuillTooltipAnchorView(box: anchorBox))
            .onHover { hovering in
                isHovered = hovering
                if hovering {
                    QuillTooltipPanel.shared.beginHover(
                        ownerID: ownerID,
                        anchorBox: anchorBox,
                        title: title,
                        detail: detail,
                        shortcut: shortcut,
                        alignment: alignment
                    )
                } else {
                    QuillTooltipPanel.shared.endHover(ownerID: ownerID)
                }
            }
            .onChange(of: title) { _, _ in refreshIfVisible() }
            .onChange(of: detail) { _, _ in refreshIfVisible() }
            .onChange(of: shortcut) { _, _ in refreshIfVisible() }
            .onDisappear {
                isHovered = false
                QuillTooltipPanel.shared.endHover(ownerID: ownerID)
            }
    }

    private func refreshIfVisible() {
        guard isHovered else { return }
        QuillTooltipPanel.shared.updateIfActive(
            ownerID: ownerID,
            anchorBox: anchorBox,
            title: title,
            detail: detail,
            shortcut: shortcut,
            alignment: alignment
        )
    }
}

private struct QuillHoverPopoverBubble: View {
    let title: String
    let detail: String?
    let shortcut: String?

    @Environment(\.colorScheme) private var colorScheme

    private var hasDetail: Bool {
        guard let detail else { return false }
        return !detail.isEmpty
    }

    private var wrapsDetail: Bool {
        (detail?.count ?? 0) > 44
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 6) {
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(OB.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if let shortcut, !shortcut.isEmpty {
                    Text(verbatim: shortcut)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(OB.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(MurderUI.subtleSurface, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .strokeBorder(MurderUI.hairline, lineWidth: 0.65)
                        )
                }
            }

            if let detail, !detail.isEmpty {
                if wrapsDetail {
                    Text(verbatim: detail)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(OB.secondary)
                        .lineSpacing(1.5)
                        .multilineTextAlignment(.leading)
                        .frame(width: 224, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(verbatim: detail)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(OB.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, hasDetail ? 7.5 : 6)
        .fixedSize(horizontal: true, vertical: true)
        .background(.regularMaterial, in: shape)
        .background(QuillUI.tooltipFill, in: shape)
        .overlay(shape.strokeBorder(QuillUI.tooltipStroke, lineWidth: 0.85))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.38 : 0.14), radius: 12, y: 5)
    }
}

extension View {
    func quillHoverTooltip(
        _ title: String,
        detail: String? = nil,
        shortcut: String? = nil,
        alignment: HorizontalAlignment = .center
    ) -> some View {
        modifier(
            QuillHoverTooltipModifier(
                title: title,
                detail: detail,
                shortcut: shortcut,
                alignment: alignment
            )
        )
    }
}

private struct QuillHeaderCircleButton: View {
    let systemImage: String
    var iconTint: Color? = nil
    var isActive: Bool = false
    var activeColor: Color = .corvanibAccent
    var tintedFill: Color? = nil
    var tintedHoverFill: Color? = nil
    var tintedStroke: Color? = nil
    var isLoading: Bool = false
    var isDisabled: Bool = false
    let tooltipTitle: String
    var tooltipDetail: String? = nil
    var tooltipShortcut: String? = nil
    var tooltipAlignment: HorizontalAlignment = .center
    let accessibilityLabel: String
    let action: () -> Void

    @State private var isHovered = false

    private var iconColor: Color {
        if isActive {
            return OB.primaryForeground
        }
        return iconTint ?? OB.text
    }

    private var backgroundStyle: AnyShapeStyle {
        if isActive {
            return AnyShapeStyle(activeColor)
        }
        if let tintedFill {
            let fill = (isHovered && !isDisabled && !isLoading) ? (tintedHoverFill ?? tintedFill) : tintedFill
            return AnyShapeStyle(fill)
        }
        return AnyShapeStyle(isHovered && !isDisabled && !isLoading ? MurderUI.surfaceHover : OB.cardFill)
    }

    private var strokeColor: Color {
        if isActive {
            return OB.cardStroke
        }
        return tintedStroke ?? OB.cardStroke
    }

    var body: some View {
        Button(action: action) {
            Group {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(iconColor)
                }
            }
            .frame(width: 30, height: 30)
            .glassEffect(.regular.interactive(), in: Circle())
            .background(backgroundStyle, in: Circle())
            .overlay(Circle().strokeBorder(strokeColor, lineWidth: 0.85))
            .clipShape(Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled || isLoading)
        .opacity(isDisabled && !isLoading ? 0.45 : 1)
        .contentShape(Circle())
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .quillHoverTooltip(
            tooltipTitle,
            detail: tooltipDetail,
            shortcut: tooltipShortcut,
            alignment: tooltipAlignment
        )
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
    }
}

private struct QuillOverflowMenu<MenuContent: View>: View {
    let tooltipTitle: String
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
        .contentShape(Circle())
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .quillHoverTooltip(tooltipTitle, alignment: .trailing)
        .accessibilityLabel(Text(verbatim: tooltipTitle))
    }
}

// MARK: - Note Header Tag Strip

private struct QuillNoteTagStrip: View {
    @ObservedObject var controller: QuillController
    let tags: [String]

    @State private var isAddingTag = false
    @State private var tagDraft = ""
    @State private var isAddButtonHovered = false
    @State private var isHoveringSuggestions = false
    @State private var blurDismissTask: Task<Void, Never>?
    @FocusState private var tagInputFocused: Bool

    private static let inlineInputScrollID = "quill-inline-tag-input"

    private var filteredSuggestions: [NoteTagCount] {
        let pool = controller.suggestedTagsForActiveNote
        let cleaned = tagDraft
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard !cleaned.isEmpty else { return Array(pool.prefix(6)) }
        return Array(
            pool.filter { $0.tag.localizedCaseInsensitiveContains(cleaned) }
                .prefix(6)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollViewReader { scrollProxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(tags, id: \.self) { tag in
                            let isActiveFilter = controller.selectedTag?.caseInsensitiveCompare(tag) == .orderedSame
                            QuillHeaderTagPill(
                                tag: tag,
                                isActiveFilter: isActiveFilter,
                                onFilter: { controller.toggleTagFilter(tag) },
                                onRemove: { controller.removeTag(tag) }
                            )
                        }

                        if isAddingTag {
                            inlineTagField
                                .id(Self.inlineInputScrollID)
                                .transition(.scale(scale: 0.92, anchor: .leading).combined(with: .opacity))
                        } else {
                            Button {
                                beginAddingTag()
                            } label: {
                                HStack(spacing: 3.5) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 9, weight: .bold))
                                    Text("Tag")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .foregroundStyle(isAddButtonHovered ? OB.text : OB.tertiary)
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                                .background(
                                    isAddButtonHovered ? MurderUI.rowHover : MurderUI.subtleSurface.opacity(0.75),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(MurderUI.hairline, lineWidth: 0.75)
                                )
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .onHover { isAddButtonHovered = $0 }
                            .accessibilityLabel(String(localized: "Add tag", comment: "Accessibility label for adding a tag to a Quill note."))
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(height: 24)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: tags.count) { _, _ in
                    guard isAddingTag else { return }
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.14)) {
                            scrollProxy.scrollTo(Self.inlineInputScrollID, anchor: .trailing)
                        }
                    }
                }
                .onChange(of: isAddingTag) { _, adding in
                    guard adding else { return }
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.14)) {
                            scrollProxy.scrollTo(Self.inlineInputScrollID, anchor: .trailing)
                        }
                    }
                }
            }

            if isAddingTag && !filteredSuggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        Text("Existing")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(OB.tertiary)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.trailing, 2)

                        ForEach(filteredSuggestions) { suggestion in
                            Button {
                                commitSuggestedTag(suggestion.tag)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(OB.secondary)
                                    Text(verbatim: "#\(suggestion.tag)")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(OB.secondary)
                                        .lineLimit(1)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 7.5)
                                .frame(height: 20)
                                .background(MurderUI.subtleSurface, in: Capsule())
                                .overlay(Capsule().strokeBorder(MurderUI.hairline, lineWidth: 0.7))
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(height: 22)
                    .padding(.vertical, 1)
                }
                .frame(height: 24)
                .fixedSize(horizontal: false, vertical: true)
                .onHover { isHoveringSuggestions = $0 }
                .transition(.opacity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .animation(.easeOut(duration: 0.14), value: isAddingTag)
        .animation(.easeOut(duration: 0.14), value: tags)
        .onChange(of: controller.selectedNoteID) { _, _ in
            cancelAddingTag()
        }
        .onChange(of: tagInputFocused) { _, focused in
            blurDismissTask?.cancel()
            blurDismissTask = nil
            guard isAddingTag, !focused else { return }

            blurDismissTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled, isAddingTag, !tagInputFocused else { return }
                if isHoveringSuggestions && NSEvent.pressedMouseButtons != 0 {
                    while !Task.isCancelled && NSEvent.pressedMouseButtons != 0 {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled, isAddingTag, !tagInputFocused else { return }
                }
                cancelAddingTag()
            }
        }
        .onDisappear {
            blurDismissTask?.cancel()
            blurDismissTask = nil
        }
    }

    private var inlineTagField: some View {
        let placeholder = tags.isEmpty
            ? String(localized: "tag", comment: "Placeholder for first tag entry in Quill note header.")
            : String(localized: "next tag…", comment: "Placeholder for rapid subsequent tag entry in Quill note header.")

        return HStack(spacing: 3) {
            Text(verbatim: "#")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.corvanibAccent)

            TextField(placeholder, text: $tagDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(OB.text)
                .frame(minWidth: 62, idealWidth: 86, maxWidth: 128)
                .focused($tagInputFocused)
                .onSubmit {
                    handleTagSubmit()
                }
                .onKeyPress(.escape) {
                    cancelAddingTag()
                    return .handled
                }
                .onKeyPress(.delete) {
                    if tagDraft.isEmpty, let lastTag = tags.last {
                        controller.removeTag(lastTag)
                        refocusTagInput()
                        return .handled
                    }
                    return .ignored
                }
                .onChange(of: tagDraft) { _, updated in
                    if updated.contains(",") {
                        let segments = updated.split(separator: ",", omittingEmptySubsequences: false)
                        var addedAny = false
                        for segment in segments.dropLast() {
                            let piece = String(segment).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !piece.isEmpty {
                                controller.addTag(piece)
                                addedAny = true
                            }
                        }
                        tagDraft = String(segments.last ?? "")
                        if addedAny {
                            isAddingTag = true
                            refocusTagInput()
                        }
                    }
                }

            Button {
                cancelAddingTag()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(OB.tertiary)
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Cancel adding tag", comment: "Accessibility label for canceling tag entry in Quill."))
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(QuillUI.accentFill, in: Capsule())
        .overlay(Capsule().strokeBorder(QuillUI.accentStroke, lineWidth: 0.9))
    }

    private func beginAddingTag() {
        blurDismissTask?.cancel()
        blurDismissTask = nil
        tagDraft = ""
        isAddingTag = true
        refocusTagInput()
    }

    private func handleTagSubmit() {
        let cleaned = tagDraft
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if cleaned.isEmpty {
            cancelAddingTag()
            return
        }
        controller.addTag(tagDraft)
        tagDraft = ""
        isAddingTag = true
        refocusTagInput()
    }

    private func commitSuggestedTag(_ tag: String) {
        blurDismissTask?.cancel()
        blurDismissTask = nil
        controller.addTag(tag)
        tagDraft = ""
        isAddingTag = true
        refocusTagInput()
    }

    private func refocusTagInput() {
        blurDismissTask?.cancel()
        blurDismissTask = nil
        tagInputFocused = true
        DispatchQueue.main.async {
            guard isAddingTag else { return }
            tagInputFocused = true
        }
    }

    private func cancelAddingTag() {
        blurDismissTask?.cancel()
        blurDismissTask = nil
        isHoveringSuggestions = false
        tagDraft = ""
        tagInputFocused = false
        isAddingTag = false
    }
}

private struct QuillHeaderTagPill: View {
    let tag: String
    let isActiveFilter: Bool
    let onFilter: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onFilter) {
                Text(verbatim: "#\(tag)")
                    .font(.system(size: 11, weight: isActiveFilter ? .semibold : .medium))
                    .foregroundStyle(isActiveFilter ? Color.corvanibAccent : OB.secondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help(
                isActiveFilter
                    ? String(localized: "Clear #\(tag) filter", comment: "Tooltip on an active note header tag pill in Quill.")
                    : String(localized: "Filter sidebar by #\(tag)", comment: "Tooltip on a note header tag pill in Quill.")
            )

            if isHovered {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(isActiveFilter ? OB.text : OB.tertiary)
                        .frame(width: 13, height: 13)
                        .background(
                            (isActiveFilter ? QuillUI.accentHoverFill : MurderUI.rowHover),
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .transition(.scale(scale: 0.7).combined(with: .opacity))
                .accessibilityLabel(String(localized: "Remove tag #\(tag)", comment: "Accessibility label for removing a tag from a Quill note."))
            }
        }
        .padding(.leading, 8.5)
        .padding(.trailing, isHovered ? 5 : 8.5)
        .frame(height: 22)
        .background {
            if isActiveFilter {
                Capsule().fill(QuillUI.accentFill)
            } else if isHovered {
                Capsule().fill(MurderUI.rowHover)
            } else {
                Capsule().fill(MurderUI.subtleSurface)
            }
        }
        .overlay(
            Capsule().strokeBorder(
                isActiveFilter ? QuillUI.accentStroke : MurderUI.hairline,
                lineWidth: 0.8
            )
        )
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

// MARK: - Live `[[` Wikilink Autocomplete Popover

private struct QuillWikilinkAutocompletePopover: View {
    @ObservedObject var controller: QuillController
    let state: QuillWikilinkAutocompleteState
    let containerSize: CGSize

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let suggestions = controller.wikilinkSuggestions
        let createCandidate = controller.wikilinkCreateCandidate
        let popoverWidth = min(296, max(210, containerSize.width - 24))
        let visibleSuggestionCount = min(suggestions.count, 6)
        let rowHeight: CGFloat = 32
        let listHeight = CGFloat(visibleSuggestionCount) * rowHeight
        let createHeight: CGFloat = createCandidate != nil ? (suggestions.isEmpty ? 34 : 42) : 0
        let emptyHeight: CGFloat = (suggestions.isEmpty && createCandidate == nil) ? 34 : 0
        let estimatedHeight = 32 + listHeight + createHeight + emptyHeight + 10

        let spaceBelow = containerSize.height - state.caretRect.maxY - 10
        let placeAbove = spaceBelow < estimatedHeight && state.caretRect.minY > estimatedHeight + 10
        let rawY = placeAbove ? (state.caretRect.minY - estimatedHeight - 6) : (state.caretRect.maxY + 6)
        let clampedY = min(max(8, rawY), max(8, containerSize.height - estimatedHeight - 8))
        let clampedX = min(max(12, state.caretRect.minX), max(12, containerSize.width - popoverWidth - 12))
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "link")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.corvanibAccent)

                Text("Link Note")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(OB.secondary)

                Spacer(minLength: 6)

                Text(verbatim: "↑↓  ↵  Esc")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(OB.tertiary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            if suggestions.isEmpty && createCandidate == nil {
                Text("Type a note title to create a link…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(OB.tertiary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, note in
                                let isSelected = state.selectedIndex == index
                                Button {
                                    controller.commitWikilinkAutocomplete(targetTitle: note.displayTitle)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(isSelected ? Color.corvanibAccent : OB.tertiary)
                                            .frame(width: 14)

                                        Text(verbatim: note.displayTitle)
                                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                            .foregroundStyle(OB.text)
                                            .lineLimit(1)
                                            .truncationMode(.tail)

                                        Spacer(minLength: 6)

                                        Text(verbatim: MurderUI.formatSidebarTime(note.updatedAt))
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(OB.tertiary)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(height: 30)
                                    .background(
                                        isSelected ? QuillUI.accentFill : .clear,
                                        in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                            .strokeBorder(isSelected ? QuillUI.accentStroke : .clear, lineWidth: 0.75)
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .id(index)
                            }
                        }
                        .padding(5)
                    }
                    .frame(maxHeight: listHeight > 0 ? listHeight + 10 : 0)
                    .onChange(of: state.selectedIndex) { _, newIdx in
                        if newIdx >= 0 && newIdx < suggestions.count {
                            withAnimation(.easeOut(duration: 0.1)) {
                                proxy.scrollTo(newIdx, anchor: .center)
                            }
                        }
                    }
                }

                if let createTitle = createCandidate {
                    let createIndex = suggestions.count
                    let isCreateSelected = state.selectedIndex == createIndex
                    if !suggestions.isEmpty {
                        Rectangle()
                            .fill(MurderUI.hairline)
                            .frame(height: 1)
                            .padding(.horizontal, 8)
                    }

                    Button {
                        controller.commitWikilinkAutocomplete(targetTitle: createTitle)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.corvanibAccent)

                            Text("Create & link “\(createTitle)”")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(OB.text)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 30)
                        .background(
                            isCreateSelected ? QuillUI.accentFill : .clear,
                            in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                .strokeBorder(isCreateSelected ? QuillUI.accentStroke : .clear, lineWidth: 0.75)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(5)
                }
            }
        }
        .frame(width: popoverWidth, alignment: .leading)
        .background(.regularMaterial, in: shape)
        .background(QuillUI.tooltipFill, in: shape)
        .overlay(shape.strokeBorder(QuillUI.tooltipStroke, lineWidth: 0.9))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.42 : 0.16), radius: 16, y: 6)
        .offset(x: clampedX, y: clampedY)
    }
}

// MARK: - Note Images Manager Popover

private struct QuillNoteImagesPopover: View {
    @ObservedObject var controller: QuillController

    private var noteImages: [NoteImageAsset] {
        controller.activeNoteImages
    }

    private var unusedImages: [NoteDiskImageAsset] {
        controller.unusedDiskImages
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(OB.secondary)

                Text("Images")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(OB.text)

                if !noteImages.isEmpty {
                    let bytes = controller.activeNoteImageTotalBytes
                    if bytes > 0 {
                        Text(verbatim: NoteImages.formattedByteSize(bytes))
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(OB.tertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(MurderUI.subtleSurface, in: Capsule())
                    }
                }

                Spacer(minLength: 8)

                if !noteImages.isEmpty {
                    Button {
                        controller.removeAllImagesFromActiveNote(deleteFromDisk: true)
                    } label: {
                        Text("Remove All")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MurderUI.crimson)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Remove all images from this note and move unreferenced files to Trash", comment: "Tooltip on Remove All button inside Quill Images manager popover."))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            if noteImages.isEmpty && unusedImages.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "photo")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(OB.tertiary)
                    Text("No images yet")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(OB.secondary)
                    Text("Paste or drop an image into your note. Files are saved in assets/ and sync with your notes.")
                        .font(.system(size: 11))
                        .foregroundStyle(OB.tertiary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 22)
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !noteImages.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("IN THIS NOTE")
                                    .font(.system(size: 10, weight: .semibold))
                                    .tracking(0.4)
                                    .foregroundStyle(OB.tertiary)
                                    .padding(.horizontal, 4)

                                ForEach(noteImages) { asset in
                                    let usage = controller.imageUsageCount(forRelativePath: asset.relativePath)
                                    QuillManagedImageRow(
                                        fileURL: asset.fileURL,
                                        filename: asset.filename,
                                        subtitle: imageSubtitle(for: asset, usageCount: usage),
                                        existsOnDisk: asset.existsOnDisk,
                                        onOpen: { controller.openImageAsset(asset) },
                                        onReveal: { controller.revealImageURL(asset.fileURL) },
                                        onUnlink: { controller.removeImageAsset(asset, deleteFromDisk: false) },
                                        onTrash: { controller.removeImageAsset(asset, deleteFromDisk: true) }
                                    )
                                }
                            }
                        }

                        if !unusedImages.isEmpty {
                            if !noteImages.isEmpty {
                                Rectangle()
                                    .fill(MurderUI.hairline)
                                    .frame(height: 1)
                                    .padding(.horizontal, 4)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("UNUSED ON DISK")
                                        .font(.system(size: 10, weight: .semibold))
                                        .tracking(0.4)
                                        .foregroundStyle(OB.tertiary)
                                    Spacer()
                                    Button {
                                        controller.deleteAllUnusedDiskImages()
                                    } label: {
                                        let bytes = controller.unusedDiskImageTotalBytes
                                        Text("Clean Up (\(NoteImages.formattedByteSize(bytes)))")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(MurderUI.crimson)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 4)

                                ForEach(unusedImages) { item in
                                    QuillManagedImageRow(
                                        fileURL: item.fileURL,
                                        filename: item.filename,
                                        subtitle: NoteImages.formattedByteSize(item.fileSizeBytes),
                                        existsOnDisk: true,
                                        onOpen: { NSWorkspace.shared.open(item.fileURL) },
                                        onReveal: { controller.revealImageURL(item.fileURL) },
                                        onUnlink: nil,
                                        onTrash: { controller.deleteUnusedDiskImage(item) }
                                    )
                                }
                            }
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 340)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 344)
        .onAppear {
            controller.refreshActiveNoteImages()
            controller.refreshUnusedDiskImages()
        }
    }

    private func imageSubtitle(for asset: NoteImageAsset, usageCount: Int) -> String {
        guard asset.existsOnDisk else {
            return String(localized: "Missing on disk", comment: "Subtitle for a broken local image link inside Quill Images popover.")
        }
        var parts: [String] = []
        if let bytes = asset.fileSizeBytes {
            parts.append(NoteImages.formattedByteSize(bytes))
        }
        if usageCount > 1 {
            parts.append(String(localized: "Used in \(usageCount) notes", comment: "Usage badge when an image asset is referenced by multiple Quill notes."))
        }
        return parts.joined(separator: " · ")
    }
}

private struct QuillManagedImageRow: View {
    let fileURL: URL
    let filename: String
    let subtitle: String
    let existsOnDisk: Bool
    let onOpen: () -> Void
    let onReveal: () -> Void
    let onUnlink: (() -> Void)?
    let onTrash: () -> Void

    @State private var isHovered = false
    @State private var thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 9) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: existsOnDisk ? "photo" : "photo.badge.exclamationmark")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(OB.tertiary)
                }
            }
            .frame(width: 34, height: 34)
            .background(MurderUI.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(MurderUI.hairline, lineWidth: 0.7)
            )
            .onTapGesture {
                if existsOnDisk { onOpen() }
            }

            VStack(alignment: .leading, spacing: 1.5) {
                Text(verbatim: filename)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(existsOnDisk ? OB.text : OB.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(existsOnDisk ? OB.tertiary : OB.amberText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 2) {
                if existsOnDisk {
                    QuillImageRowIconButton(systemImage: "folder", tooltip: "Reveal in Finder", action: onReveal)
                }
                if let onUnlink {
                    QuillImageRowIconButton(systemImage: "minus.circle", tooltip: "Remove Link Only (Keep File)", action: onUnlink)
                }
                QuillImageRowIconButton(
                    systemImage: "trash",
                    tooltip: onUnlink != nil ? "Remove & Move File to Trash" : "Move Unused File to Trash",
                    isDestructive: true,
                    action: onTrash
                )
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5.5)
        .background(
            isHovered ? MurderUI.rowHover : MurderUI.subtleSurface.opacity(0.45),
            in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        )
        .onHover { isHovered = $0 }
        .onAppear {
            if existsOnDisk, thumbnail == nil {
                thumbnail = NSImage(contentsOf: fileURL)
            }
        }
    }
}

private struct QuillImageRowIconButton: View {
    let systemImage: String
    let tooltip: String
    var isDestructive: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isDestructive ? MurderUI.crimson : (isHovered ? OB.text : OB.secondary))
                .frame(width: 24, height: 24)
                .background(
                    isHovered ? MurderUI.rowSelected : .clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Backlinks Footer

private struct QuillBacklinksFooter: View {
    let backlinks: [NoteBacklink]
    @Binding var isExpanded: Bool
    let onOpenNote: (UUID) -> Void

    @State private var headerHovered = false

    private var headerTitle: String {
        String(
            localized: "Referenced by \(backlinks.count)",
            comment: "Collapsible backlinks footer header in Quill showing how many notes link to the active note."
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)

            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.turn.down.left")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(headerHovered ? OB.text : OB.secondary)

                    Text(verbatim: headerTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(headerHovered ? OB.text : OB.secondary)

                    Spacer(minLength: 8)

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(OB.tertiary)
                }
                .padding(.horizontal, 22)
                .frame(height: 30)
                .background(headerHovered ? MurderUI.rowHover.opacity(0.6) : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { headerHovered = $0 }

            if isExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(backlinks) { item in
                            QuillBacklinkRow(backlink: item) {
                                onOpenNote(item.source.id)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
                .frame(maxHeight: min(CGFloat(backlinks.count) * 44 + 8, 136))
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .background(MurderUI.subtleSurface.opacity(0.42))
    }
}

private struct QuillBacklinkRow: View {
    let backlink: NoteBacklink
    let onOpen: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "doc.text")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isHovered ? Color.corvanibAccent : OB.tertiary)
                    .frame(width: 14)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(verbatim: backlink.source.displayTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(OB.text)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if !backlink.contextSnippet.isEmpty {
                        Text(verbatim: backlink.contextSnippet)
                            .font(.system(size: 11))
                            .foregroundStyle(OB.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 6)

                if isHovered {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.corvanibAccent)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(
                isHovered ? MurderUI.rowHover : .clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.1), value: isHovered)
    }
}
