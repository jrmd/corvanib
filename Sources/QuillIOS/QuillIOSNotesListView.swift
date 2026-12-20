import CorvanibCore
import SwiftUI

struct QuillIOSNotesListView: View {
    @ObservedObject var controller: QuillIOSController
    @ObservedObject var gitSync: QuillIOSGitSyncController
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var showTagFilterSheet = false
    @State private var pendingDelete: NoteSummary?

    var body: some View {
        VStack(spacing: 0) {
            searchAndFilterHeader
            notesListBody
            bottomSyncFooter
        }
        .background(QuillTheme.sidebarBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                HStack(spacing: 8) {
                    CorvanibBrandMarkIcon(size: 24)
                    Text("Corvanib")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(QuillTheme.text)
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    controller.createNewNote(startDictating: true)
                } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(QuillTheme.accent)
                        .frame(width: 30, height: 30)
                        .background(QuillTheme.accentFill, in: Circle())
                        .overlay(Circle().strokeBorder(QuillTheme.accentStroke, lineWidth: 0.8))
                }
                .accessibilityLabel("New Voice Note")

                Button {
                    controller.createNewNote()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(QuillTheme.text)
                }
                .accessibilityLabel("New Note")
            }
        }
        .sheet(isPresented: $showTagFilterSheet) {
            QuillIOSTagFilterSheet(controller: controller)
                .preferredColorScheme(.dark)
        }
        .confirmationDialog(
            "Delete Note?",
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
            Button("Cancel", role: .cancel) {
                pendingDelete = nil
            }
        } message: {
            if let target = pendingDelete {
                Text("“\(target.displayTitle)” will be moved to Trash.")
            }
        }
    }

    // MARK: - Search & Tag Filter Bar

    private var searchAndFilterHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(QuillTheme.tertiaryText)
                    TextField("Search notes or #tags…", text: $controller.searchQuery)
                        .font(.subheadline)
                        .foregroundStyle(QuillTheme.text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !controller.searchQuery.isEmpty {
                        Button {
                            controller.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(QuillTheme.tertiaryText)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(QuillTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(QuillTheme.cardStroke, lineWidth: 0.8)
                )

                Button {
                    showTagFilterSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "tag")
                            .font(.caption.weight(.semibold))
                        if !controller.allTags.isEmpty {
                            Text("\(controller.allTags.count)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                        }
                    }
                    .foregroundStyle(controller.selectedTag != nil ? QuillTheme.accent : QuillTheme.secondaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(
                        controller.selectedTag != nil ? QuillTheme.accentFill : QuillTheme.elevatedSurface,
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(
                                controller.selectedTag != nil ? QuillTheme.accentStroke : QuillTheme.cardStroke,
                                lineWidth: 0.8
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Filter by Tag")
            }

            if let activeTag = controller.selectedTag {
                HStack(spacing: 6) {
                    Text("Filtered:")
                        .font(.caption)
                        .foregroundStyle(QuillTheme.secondaryText)
                    HStack(spacing: 5) {
                        Text("#\(activeTag)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(QuillTheme.accent)
                        Button {
                            controller.selectTagFilter(nil)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(QuillTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear tag filter")
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(QuillTheme.accentFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(QuillTheme.accentStroke, lineWidth: 0.75))
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    // MARK: - Grouped Notes List

    @ViewBuilder
    private var notesListBody: some View {
        let sections = controller.groupedNotes
        if sections.isEmpty {
            emptyListPlaceholder
        } else {
            List(selection: Binding(
                get: { controller.selectedNoteID },
                set: { newID in
                    guard newID != controller.selectedNoteID else { return }
                    if let newID {
                        controller.selectNote(newID)
                    } else if horizontalSizeClass == .compact {
                        if controller.preferredCompactColumn == .sidebar {
                            controller.handleCompactReturnedToSidebar()
                        }
                    } else {
                        controller.selectNote(nil)
                    }
                }
            )) {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.notes) { note in
                            NavigationLink(value: note.id) {
                                noteRowContent(note)
                            }
                                .listRowBackground(
                                    controller.selectedNoteID == note.id
                                        ? QuillTheme.selectedRowFill
                                        : QuillTheme.sidebarBackground
                                )
                                .listRowSeparatorTint(QuillTheme.cardStroke)
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    Button {
                                        controller.togglePin(for: note)
                                    } label: {
                                        Label(
                                            note.isPinned ? "Unpin" : "Pin",
                                            systemImage: note.isPinned ? "pin.slash.fill" : "pin.fill"
                                        )
                                    }
                                    .tint(QuillTheme.swipeActionTint)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        pendingDelete = note
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                        }
                    } header: {
                        HStack(spacing: 5) {
                            if section.group == .pinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption2)
                                    .foregroundStyle(QuillTheme.secondaryText)
                            }
                            Text(QuillTheme.groupTitle(for: section.group))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(QuillTheme.tertiaryText)
                                .textCase(.uppercase)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable {
                if gitSync.config.isEnabled {
                    await gitSync.performSync(manual: true)
                } else {
                    await controller.reloadFromDisk(selectFirstIfNeeded: false)
                }
            }
        }
    }

    private func noteRowContent(_ note: NoteSummary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if note.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(QuillTheme.secondaryText)
                }
                Text(note.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(QuillTheme.text)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(QuillTheme.formatCompactDate(note.updatedAt))
                    .font(.caption2)
                    .foregroundStyle(QuillTheme.tertiaryText)
            }

            if !note.snippet.isEmpty {
                Text(note.snippet)
                    .font(.caption)
                    .foregroundStyle(QuillTheme.secondaryText)
                    .lineLimit(2)
            }

            if !note.tags.isEmpty {
                HStack(spacing: 5) {
                    ForEach(note.tags.prefix(3), id: \.self) { tag in
                        Text("#\(tag)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(QuillTheme.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(QuillTheme.pillFill, in: Capsule())
                    }
                    if note.tags.count > 3 {
                        Text("+\(note.tags.count - 3)")
                            .font(.caption2)
                            .foregroundStyle(QuillTheme.tertiaryText)
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var emptyListPlaceholder: some View {
        VStack(spacing: 14) {
            Spacer()
            CorvanibBrandMarkIcon(size: 44)
                .opacity(0.90)
            if !controller.searchQuery.isEmpty || controller.selectedTag != nil {
                Text("No matching notes")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(QuillTheme.text)
                Button("Clear Filters") {
                    controller.searchQuery = ""
                    controller.selectTagFilter(nil)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(QuillTheme.accent)
            } else {
                Text("No notes yet")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(QuillTheme.text)
                Text("Write in Markdown or tap the mic for private voice notes.")
                    .font(.caption)
                    .foregroundStyle(QuillTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 220)
                HStack(spacing: 10) {
                    Button {
                        controller.createNewNote()
                    } label: {
                        Label("New Note", systemImage: "square.and.pencil")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)

                    Button {
                        controller.createNewNote(startDictating: true)
                    } label: {
                        Label("Voice Note", systemImage: "mic.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(QuillTheme.accent)
                    .foregroundStyle(QuillTheme.accentForeground)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
    }

    // MARK: - Quiet Bottom Sync Status Pill & Settings

    private var bottomSyncFooter: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            HStack(spacing: 10) {
                Button {
                    if gitSync.config.isEnabled {
                        gitSync.syncNow()
                    } else {
                        controller.openSettings(focus: .sync)
                    }
                } label: {
                    HStack(spacing: 7) {
                        syncStatusIndicator
                        Text(gitSync.statusTitle(at: context.date))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(QuillTheme.secondaryText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(QuillTheme.elevatedSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(QuillTheme.cardStroke, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .disabled(gitSync.isSyncing)

                Spacer()

                Button {
                    controller.openSettings(focus: .sync)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(QuillTheme.secondaryText)
                        .frame(width: 34, height: 34)
                        .background(QuillTheme.elevatedSurface, in: Circle())
                        .overlay(Circle().strokeBorder(QuillTheme.cardStroke, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(QuillTheme.sidebarBackground)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(QuillTheme.cardStroke)
                    .frame(height: 0.5)
            }
        }
    }

    @ViewBuilder
    private var syncStatusIndicator: some View {
        switch gitSync.activity {
        case .disabled:
            Circle()
                .fill(QuillTheme.tertiaryText)
                .frame(width: 7, height: 7)
        case .syncing:
            ProgressView()
                .controlSize(.mini)
                .tint(QuillTheme.accent)
        case .offline, .pausedForActivity:
            Circle()
                .fill(QuillTheme.amber)
                .frame(width: 7, height: 7)
        case .error:
            Circle()
                .fill(QuillTheme.crimson)
                .frame(width: 7, height: 7)
        case .idle:
            Circle()
                .fill(gitSync.notesConflicts.isEmpty ? QuillTheme.statusGreen : QuillTheme.amber)
                .frame(width: 7, height: 7)
        }
    }
}

// MARK: - Searchable Tag Filter Sheet (scales cleanly to 400+ tags)

private struct QuillIOSTagFilterSheet: View {
    @ObservedObject var controller: QuillIOSController
    @Environment(\.dismiss) private var dismiss
    @State private var tagQuery: String = ""

    private var filteredTags: [NoteTagCount] {
        let trimmed = tagQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return controller.allTags }
        let cleaned = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        return controller.allTags.filter {
            $0.tag.localizedCaseInsensitiveContains(cleaned)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        controller.selectTagFilter(nil)
                        dismiss()
                    } label: {
                        HStack {
                            Label("All Notes", systemImage: "doc.text")
                                .foregroundStyle(QuillTheme.text)
                            Spacer()
                            Text("\(controller.notes.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(QuillTheme.secondaryText)
                            if controller.selectedTag == nil {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(QuillTheme.accent)
                            }
                        }
                    }
                }

                Section {
                    if filteredTags.isEmpty {
                        Text(controller.allTags.isEmpty ? "No tags yet. Add #tags inside any note." : "No tags match “\(tagQuery)”")
                            .font(.subheadline)
                            .foregroundStyle(QuillTheme.secondaryText)
                    } else {
                        ForEach(filteredTags) { item in
                            let isSelected = controller.selectedTag?.caseInsensitiveCompare(item.tag) == .orderedSame
                            Button {
                                controller.selectTagFilter(item.tag)
                                dismiss()
                            } label: {
                                HStack {
                                    Text("#\(item.tag)")
                                        .font(.body.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? QuillTheme.accent : QuillTheme.text)
                                    Spacer()
                                    Text("\(item.count)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(QuillTheme.secondaryText)
                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(QuillTheme.accent)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("Tags (\(controller.allTags.count))")
                }
            }
            .scrollContentBackground(.hidden)
            .background(QuillTheme.canvasBackground)
            .searchable(text: $tagQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter tags…")
            .navigationTitle("Filter by Tag")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(QuillTheme.accent)
                }
            }
        }
    }
}
