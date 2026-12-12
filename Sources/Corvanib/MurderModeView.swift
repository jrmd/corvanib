import AppKit
import CorvanibCore
import SwiftUI

// MARK: - Murder Mode Design Tokens & Speaker Palette

enum MurderUI {
    /// Rich crimson for live recording indicators — tuned for crisp contrast in both Light and Dark glass.
    static let crimson = Color(
        light: Color(red: 0.78, green: 0.14, blue: 0.19),
        dark: Color(red: 0.96, green: 0.34, blue: 0.38)
    )
    static let crimsonFill = crimson.opacity(0.14)
    static let crimsonStroke = crimson.opacity(0.34)

    static let rowHover = OB.text.opacity(0.055)
    static let surfaceHover = Color(light: Color.black.opacity(0.075), dark: Color.white.opacity(0.12))
    static let rowSelected = Color(light: Color.black.opacity(0.085), dark: Color.white.opacity(0.105))
    static let rowSelectedStroke = Color(light: Color.black.opacity(0.11), dark: Color.white.opacity(0.14))
    static let subtleSurface = Color(light: Color.black.opacity(0.045), dark: Color.white.opacity(0.055))
    static let hairline = Color(light: Color.black.opacity(0.085), dark: Color.white.opacity(0.095))
    static let workspaceBackdrop = Color(
        light: Color(red: 0.969, green: 0.961, blue: 0.949).opacity(0.50),
        dark: Color.black.opacity(0.14)
    )

    /// Editorial speaker accent palette harmonized for WCAG-AA readability in both Light and Dark Liquid Glass.
    struct SpeakerStyle {
        let foreground: Color
        let dot: Color
        let background: Color
        let border: Color
    }

    private static let palette: [(light: Color, dark: Color)] = [
        // 0: You (Obsidian ink / Bone parchment)
        (Color(red: 0.110, green: 0.106, blue: 0.129), Color(red: 0.949, green: 0.933, blue: 0.914)),
        // 1: Emerald
        (Color(red: 0.055, green: 0.478, blue: 0.314), Color(red: 0.322, green: 0.839, blue: 0.620)),
        // 2: Warm Amber
        (Color(red: 0.620, green: 0.388, blue: 0.031), Color(red: 0.910, green: 0.745, blue: 0.447)),
        // 3: Slate Blue
        (Color(red: 0.141, green: 0.349, blue: 0.722), Color(red: 0.486, green: 0.659, blue: 0.980)),
        // 4: Terracotta
        (Color(red: 0.722, green: 0.267, blue: 0.153), Color(red: 0.933, green: 0.549, blue: 0.451)),
        // 5: Soft Plum
        (Color(red: 0.471, green: 0.263, blue: 0.659), Color(red: 0.765, green: 0.612, blue: 0.910)),
        // 6: Seafoam
        (Color(red: 0.055, green: 0.471, blue: 0.431), Color(red: 0.361, green: 0.792, blue: 0.753)),
        // 7: Ochre
        (Color(red: 0.541, green: 0.416, blue: 0.118), Color(red: 0.847, green: 0.729, blue: 0.478)),
        // 8: Cool Steel
        (Color(red: 0.282, green: 0.353, blue: 0.447), Color(red: 0.627, green: 0.686, blue: 0.769)),
    ]

    static func speakerStyle(for speaker: MeetingSpeakerID) -> SpeakerStyle {
        let idx: Int
        switch speaker {
        case .you:
            idx = 0
        case .remote(let n):
            let remoteCount = palette.count - 1
            idx = 1 + (abs(n) % remoteCount)
        }
        let pair = palette[idx]
        let color = Color(light: pair.light, dark: pair.dark)
        let isYou = speaker == .you
        return SpeakerStyle(
            foreground: color,
            dot: color,
            background: isYou
                ? Color(light: Color.black.opacity(0.07), dark: Color.white.opacity(0.10))
                : Color(light: pair.light.opacity(0.11), dark: pair.dark.opacity(0.14)),
            border: isYou
                ? Color(light: Color.black.opacity(0.14), dark: Color.white.opacity(0.18))
                : Color(light: pair.light.opacity(0.24), dark: pair.dark.opacity(0.28))
        )
    }

    static func formatCompactDuration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        if total < 60 { return "\(max(1, total))s" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    static func formatSidebarTime(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) || cal.isDateInYesterday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

// MARK: - Main NavigationSplitView Shell

struct MurderModeView: View {
    @ObservedObject var controller: MurderModeController
    @ObservedObject var appController: AppController

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var isTranscriptSearchVisible = false
    @State private var renamingSummary: MeetingSummary?
    @State private var renameDraft = ""
    @State private var pendingDelete: MeetingSummary?
    @FocusState private var sidebarSearchFocused: Bool

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MurderModeSidebar(
                controller: controller,
                searchFocused: $sidebarSearchFocused,
                onRenameRequest: { summary in
                    renameDraft = summary.title
                    renamingSummary = summary
                },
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
            // Prevent the sidebar search field from stealing first-responder focus on window open.
            DispatchQueue.main.async {
                sidebarSearchFocused = false
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
        .background { keyboardShortcutBindings }
        .overlay {
            CorvidFlockTransitionOverlay(
                triggerToken: controller.flockTransitionToken,
                species: appController.corvidSpecies
            )
        }
        .alert("Rename Meeting", isPresented: Binding(
            get: { renamingSummary != nil },
            set: { if !$0 { renamingSummary = nil } }
        )) {
            TextField("Meeting title", text: $renameDraft)
            Button("Cancel", role: .cancel) { renamingSummary = nil }
            Button("Rename") {
                if let target = renamingSummary {
                    controller.renameTitle(of: target, to: renameDraft)
                }
                renamingSummary = nil
            }
        } message: {
            Text("Updates the title inside the Markdown file and its filename on disk.")
        }
        .confirmationDialog(
            "Move meeting to Trash?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                if let target = pendingDelete {
                    controller.deleteMeeting(target)
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            if let target = pendingDelete {
                Text("“\(target.title)” will be moved to the macOS Trash. You can restore it from Finder at any time.")
            }
        }
    }

    @ViewBuilder
    private var workspace: some View {
        ZStack(alignment: .top) {
            Group {
                if controller.showSetupView {
                    MurderModeSetupView(controller: controller, appController: appController)
                } else if controller.isViewingLiveSession {
                    MurderModeLiveStudioView(controller: controller)
                } else if let document = controller.activeDocument {
                    MurderModeTranscriptReaderView(
                        controller: controller,
                        document: document,
                        isSearchVisible: $isTranscriptSearchVisible,
                        onDeleteRequest: {
                            if let summary = controller.meetings.first(where: { $0.id == document.id }) {
                                pendingDelete = summary
                            }
                        }
                    )
                } else {
                    MurderModeEmptyView(controller: controller, appController: appController)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let error = controller.errorMessage, !error.isEmpty {
                errorToast(error)
                    .padding(.top, 14)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: controller.errorMessage)
        .animation(.easeOut(duration: 0.18), value: controller.isViewingLiveSession)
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

    /// Global window keyboard shortcuts (`⌘N`, `⌘F`, `⌘⇧C`, `⌘⇧O`).
    private var keyboardShortcutBindings: some View {
        Group {
            Button("") { controller.startMeeting() }
                .keyboardShortcut("n", modifiers: .command)
            Button("") {
                if controller.activeDocument != nil && !controller.isViewingLiveSession && !controller.showSetupView {
                    withAnimation(.easeOut(duration: 0.16)) { isTranscriptSearchVisible = true }
                } else {
                    sidebarSearchFocused = true
                }
            }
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
        }
        .labelsHidden()
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

// MARK: - Sidebar

private struct MurderModeSidebar: View {
    @ObservedObject var controller: MurderModeController
    var searchFocused: FocusState<Bool>.Binding
    let onRenameRequest: (MeetingSummary) -> Void
    let onDeleteRequest: (MeetingSummary) -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Conspiracy brand header + primary controls sit cleanly below the traffic-light safe area.
            VStack(spacing: 10) {
                brandHeader
                primaryActionPill
                searchField
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 12)

            Rectangle()
                .fill(MurderUI.hairline)
                .frame(height: 1)
                .padding(.horizontal, 14)

            meetingList
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            sidebarFooter
        }
    }

    private var brandHeader: some View {
        HStack(spacing: 8) {
            Image("MurderModeIcon")
                .resizable()
                .interpolation(.none)
                .aspectRatio(contentMode: .fit)
                .frame(width: 22, height: 22)
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)

            Text("Conspiracy")
                .font(.system(size: 14.5, weight: .bold))
                .tracking(-0.3)
                .foregroundStyle(OB.text)
                .lineLimit(1)

            Spacer(minLength: 6)

            activeSectionPill
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var activeSectionPill: some View {
        if controller.isRecording {
            Button {
                controller.returnToLiveMeeting()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(controller.recordingState == .paused ? Color.corvanibAmber : MurderUI.crimson)
                        .frame(width: 6, height: 6)
                    Text(controller.recordingState == .paused ? "Paused" : "Live")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(controller.recordingState == .paused ? OB.amberText : MurderUI.crimson)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    controller.recordingState == .paused ? Color.corvanibAmber.opacity(0.14) : MurderUI.crimsonFill,
                    in: .capsule
                )
                .overlay(
                    Capsule().strokeBorder(
                        controller.recordingState == .paused ? Color.corvanibAmber.opacity(0.32) : MurderUI.crimsonStroke,
                        lineWidth: 0.85
                    )
                )
            }
            .buttonStyle(.plain)
            .help("Show active recording")
        } else if controller.showSetupView {
            Button {
                if !controller.meetings.isEmpty {
                    controller.showSetupView = false
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.corvanibAmber)
                        .frame(width: 5.5, height: 5.5)
                    Text("Setup")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(OB.amberText)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(Color.corvanibAmber.opacity(0.14), in: .capsule)
                .overlay(Capsule().strokeBorder(Color.corvanibAmber.opacity(0.32), lineWidth: 0.85))
            }
            .buttonStyle(.plain)
            .disabled(controller.meetings.isEmpty)
        } else {
            Button {
                if controller.needsSetup {
                    controller.showSetupView = true
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(controller.needsSetup ? Color.corvanibAmber : Color.corvanibGreen)
                        .frame(width: 5.5, height: 5.5)
                    Text(controller.needsSetup ? "Setup Needed" : "Meetings")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(controller.needsSetup ? OB.amberText : OB.secondary)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    controller.needsSetup ? Color.corvanibAmber.opacity(0.12) : MurderUI.subtleSurface,
                    in: .capsule
                )
                .overlay(
                    Capsule().strokeBorder(
                        controller.needsSetup ? Color.corvanibAmber.opacity(0.30) : MurderUI.hairline,
                        lineWidth: 0.85
                    )
                )
            }
            .buttonStyle(.plain)
            .disabled(!controller.needsSetup)
            .help(controller.needsSetup ? "Finish Conspiracy permissions & diarizer setup" : "Active section: Conspiracy")
        }
    }

    @ViewBuilder
    private var primaryActionPill: some View {
        if controller.isRecording {
            LiveRecordingSidebarPill(
                state: controller.recordingState,
                elapsed: controller.formattedElapsed,
                isViewingLive: controller.isViewingLiveSession,
                action: { controller.returnToLiveMeeting() }
            )
        } else {
            Button { controller.startMeeting() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "record.circle")
                        .font(.system(size: 13.5, weight: .semibold))
                        .accessibilityHidden(true)
                    Text("New Meeting")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer(minLength: 4)
                    Text(verbatim: "⌘N")
                        .font(.system(size: 11, weight: .medium))
                        .opacity(0.65)
                }
                .foregroundStyle(OB.primaryForeground)
                .padding(.horizontal, 16)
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
                .shadow(color: .black.opacity(0.24), radius: 7, y: 3)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Starts a new on-device meeting recording")
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(OB.tertiary)
                .accessibilityHidden(true)
            TextField("Search meetings…", text: $controller.searchQuery)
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
    private var meetingList: some View {
        let sections = controller.groupedMeetings
        if sections.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: controller.searchQuery.isEmpty ? "text.document" : "magnifyingglass")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(OB.tertiary)
                Text(controller.searchQuery.isEmpty ? "No meetings yet" : "No matching meetings")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(OB.secondary)
                if controller.searchQuery.isEmpty {
                    Text("Saved Markdown transcripts appear here automatically.")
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
                            Text(verbatim: section.group.localizedTitle)
                                .textCase(.uppercase)
                                .font(.system(size: 10.5, weight: .semibold))
                                .tracking(0.65)
                                .foregroundStyle(OB.tertiary)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 2)

                            ForEach(section.meetings) { meeting in
                                SidebarMeetingRow(
                                    meeting: meeting,
                                    isSelected: controller.selectedMeetingID == meeting.id && !controller.showSetupView,
                                    onSelect: { controller.selectMeeting(meeting.id) },
                                    onRename: { onRenameRequest(meeting) },
                                    onCopyMarkdown: { _ = controller.copyMarkdown(for: meeting) },
                                    onCopyPath: { _ = controller.copyFilePath(for: meeting) },
                                    onReveal: { controller.revealInFinder(for: meeting) },
                                    onDelete: { onDeleteRequest(meeting) }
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
                Button { controller.revealMeetingsFolder() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "folder")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(OB.tertiary)
                        Text(verbatim: controller.abbreviatedFolderPath)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(OB.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Reveal meetings folder in Finder")

                Menu {
                    Button {
                        controller.revealMeetingsFolder()
                    } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                    }
                    Button {
                        controller.chooseMeetingsFolder()
                    } label: {
                        Label("Change Folder…", systemImage: "folder.badge.gearshape")
                    }
                    if controller.isUsingCustomFolder {
                        Button {
                            controller.resetMeetingsFolder()
                        } label: {
                            Label("Reset to Default Folder", systemImage: "arrow.counterclockwise")
                        }
                    }
                    Divider()
                    Button {
                        controller.showSetupView.toggle()
                    } label: {
                        Label("Setup & Permissions…", systemImage: "checkmark.shield")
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
                .help("Meetings folder options")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}

private struct LiveRecordingSidebarPill: View {
    let state: MeetingState
    let elapsed: String
    let isViewingLive: Bool
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    private var label: String {
        switch state {
        case .preparing: String(localized: "Preparing…", comment: "Sidebar live pill while meeting capture initializes.")
        case .paused: String(localized: "Paused · \(elapsed)", comment: "Sidebar live pill when a meeting recording is paused.")
        case .finalizing: String(localized: "Saving…", comment: "Sidebar live pill while a meeting transcript is being finalized.")
        default: String(localized: "Recording · \(elapsed)", comment: "Sidebar live pill showing active meeting recording elapsed time.")
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    if state == .recording && !reduceMotion {
                        Circle()
                            .fill(MurderUI.crimson.opacity(pulse ? 0.08 : 0.36))
                            .frame(width: 14, height: 14)
                            .scaleEffect(pulse ? 1.35 : 0.85)
                    }
                    Circle()
                        .fill(state == .paused ? Color.corvanibAmber : MurderUI.crimson)
                        .frame(width: 8, height: 8)
                }
                .frame(width: 14, height: 14)

                Text(verbatim: label)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(OB.text)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if !isViewingLive {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(OB.secondary)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(
                (state == .paused ? Color.corvanibAmber.opacity(0.14) : MurderUI.crimsonFill),
                in: .capsule
            )
            .overlay(
                Capsule().strokeBorder(
                    state == .paused ? Color.corvanibAmber.opacity(0.35) : MurderUI.crimsonStroke,
                    lineWidth: 1
                )
            )
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .help("Return to the active recording")
    }
}

private struct SidebarMeetingRow: View {
    let meeting: MeetingSummary
    let isSelected: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onCopyMarkdown: () -> Void
    let onCopyPath: () -> Void
    let onReveal: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: meeting.title)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(OB.text)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 6) {
                    Text(verbatim: "\(MurderUI.formatSidebarTime(meeting.date)) · \(MurderUI.formatCompactDuration(meeting.durationSeconds))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(OB.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if meeting.participantCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "person.2")
                                .font(.system(size: 9.5, weight: .medium))
                            Text(verbatim: "\(meeting.participantCount)")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                        }
                        .foregroundStyle(OB.tertiary)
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
            Button("Rename…", action: onRename)
            Divider()
            Button("Copy Markdown", action: onCopyMarkdown)
            Button("Copy File Path", action: onCopyPath)
            Button("Reveal in Finder", action: onReveal)
            Divider()
            Button("Move to Trash", role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Inline Setup View

struct MurderModeSetupView: View {
    @ObservedObject var controller: MurderModeController
    @ObservedObject var appController: AppController

    private var overallPill: PillKind {
        controller.needsSetup ? .needed : .ready
    }

    private var systemAudioPill: PillKind {
        if controller.systemAudioGranted { return .granted }
        if controller.systemAudioDenied { return .denied }
        return .needed
    }

    private var diarizerPill: PillKind {
        if controller.isPreparingDiarizer { return .downloading }
        return controller.isDiarizerInstalled ? .ready : .notDownloaded
    }

    var body: some View {
        ZStack {
            DitheredBackdrop()
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    StepHeader(
                        symbol: "waveform.and.person.filled",
                        customIcon: AnyView(
                            Image("MurderModeIcon")
                                .resizable()
                                .interpolation(.none)
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 44, height: 44)
                        ),
                        eyebrow: "Conspiracy Setup",
                        title: "Ready for local meetings",
                        pill: overallPill
                    )

                    Lead("Record your microphone and system audio together with on-device speaker separation. Everything stays on your Mac as plain Markdown.")

                    VStack(spacing: 12) {
                        systemAudioCard
                        diarizerCard
                        folderCard
                    }
                    .padding(.top, 4)

                    HStack(alignment: .center, spacing: 14) {
                        HStack(spacing: 7) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(OB.greenText)
                            Text("100% on-device. Temporary audio deletes automatically once Markdown is saved.")
                                .font(.system(size: 12))
                                .foregroundStyle(OB.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 12)

                        if !controller.meetings.isEmpty {
                            Button("Later") {
                                controller.showSetupView = false
                            }
                            .buttonStyle(GlassCapsuleStyle(small: false))
                        }

                        PrimaryButton(
                            title: "Start Meeting",
                            symbol: "record.circle",
                            enabled: !controller.needsSetup
                        ) {
                            controller.showSetupView = false
                            controller.startMeeting()
                        }
                    }
                    .padding(.top, 6)
                }
                .frame(maxWidth: 620, alignment: .leading)
                .padding(.horizontal, 36)
                .padding(.top, 40)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var systemAudioCard: some View {
        HStack(alignment: .center, spacing: 14) {
            IconChip(symbol: "speaker.wave.2.fill", size: 38, radius: 11)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("System Audio Permission")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(OB.text)
                    StatusPill(kind: systemAudioPill)
                }
                Text("Captures remote participants from Zoom, Meet, or any app using Apple’s native Core Audio Process Tap.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(OB.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            if !controller.systemAudioGranted {
                if controller.systemAudioDenied {
                    Button("Open Settings") {
                        controller.openSystemAudioSettings()
                    }
                    .buttonStyle(GlassCapsuleStyle(small: true))
                } else {
                    Button("Allow") {
                        controller.requestSystemAudioAccess()
                    }
                    .buttonStyle(GlassCapsuleStyle(small: true))
                }
            }
        }
        .padding(18)
        .obCard(radius: 18)
    }

    private var diarizerCard: some View {
        let model = controller.diarizationModel
        let sizeLabel = ByteCountFormatter.string(
            fromByteCount: model.isInstalled && model.installedBytes > 0 ? model.installedBytes : model.approximateBytes,
            countStyle: .file
        )

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                IconChip(symbol: "person.2.wave.2.fill", size: 38, radius: 11)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(verbatim: model.shortName)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(OB.text)
                        StatusPill(kind: diarizerPill)
                    }
                    Text(verbatim: "\(model.detail) · ~\(sizeLabel)")
                        .font(.system(size: 12.5))
                        .foregroundStyle(OB.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                if controller.isPreparingDiarizer {
                    Button("Cancel") {
                        controller.cancelDiarizerDownload()
                    }
                    .buttonStyle(GlassCapsuleStyle(small: true))
                } else if !controller.isDiarizerInstalled {
                    Button("Download") {
                        controller.downloadDiarizerModel(model)
                    }
                    .buttonStyle(GlassCapsuleStyle(small: true))
                }
            }

            if controller.isPreparingDiarizer {
                let fraction = controller.diarizerDownloadProgress ?? 0
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Downloading Nemotron 3 from Hugging Face…")
                            .font(.system(size: 12))
                            .foregroundStyle(OB.secondary)
                        Spacer()
                        Text(verbatim: "\(Int((fraction * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(OB.text)
                    }
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(OB.track)
                            Capsule()
                                .fill(OB.progressGradient)
                                .frame(width: max(8, proxy.size.width * CGFloat(fraction)))
                        }
                    }
                    .frame(height: 5)
                }
                .padding(.leading, 52)
            }

            if let error = controller.diarizerErrorMessage, !controller.isPreparingDiarizer {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                    Text(verbatim: error)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(OB.amberText)
                .padding(.leading, 52)
            }
        }
        .padding(18)
        .obCard(radius: 18)
    }

    private var folderCard: some View {
        HStack(alignment: .center, spacing: 14) {
            IconChip(symbol: "folder.fill", size: 38, radius: 11)

            VStack(alignment: .leading, spacing: 3) {
                Text("Transcript Folder")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(OB.text)
                Text(verbatim: controller.abbreviatedFolderPath)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(OB.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Point this at an Obsidian vault or workspace so AI agents can read transcripts directly.")
                    .font(.system(size: 12))
                    .foregroundStyle(OB.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            Button("Change…") {
                controller.chooseMeetingsFolder()
            }
            .buttonStyle(GlassCapsuleStyle(small: true))
        }
        .padding(18)
        .obCard(radius: 18)
    }
}

// MARK: - Ready / Empty Hero View

struct MurderModeEmptyView: View {
    @ObservedObject var controller: MurderModeController
    @ObservedObject var appController: AppController

    var body: some View {
        ZStack {
            DitheredBackdrop()
                .ignoresSafeArea()

            VStack(spacing: 22) {
                Spacer(minLength: 24)

                Image("MurderModeIcon")
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 80, height: 80)
                    .shadow(color: .black.opacity(0.26), radius: 10, y: 4)

                VStack(spacing: 8) {
                    Text("Conspiracy")
                        .font(.system(size: 28, weight: .bold))
                        .tracking(-0.6)
                        .foregroundStyle(OB.text)

                    Text("On-device meeting transcription with live speaker separation and agent-ready Markdown.")
                        .font(.system(size: 15))
                        .foregroundStyle(OB.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .frame(maxWidth: 460)
                }

                VStack(spacing: 10) {
                    PrimaryButton(title: "Start Meeting", symbol: "record.circle") {
                        controller.startMeeting()
                    }
                    .padding(.top, 4)

                    if controller.needsSetup {
                        Button {
                            controller.showSetupView = true
                        } label: {
                            Text("Review permissions & diarizer setup…")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(OB.secondary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text("Press ⌘N anytime to start · Select a meeting on the left to review")
                            .font(.system(size: 12))
                            .foregroundStyle(OB.tertiary)
                    }
                }

                Spacer(minLength: 32)
            }
            .padding(.horizontal, 36)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
