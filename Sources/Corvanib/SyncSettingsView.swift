import AppKit
import CorvanibCore
import SwiftUI

struct SyncSettingsSections: View {
    @ObservedObject var gitSync: GitSyncController
    var conspiracyEnabled: Bool = true
    var quillEnabled: Bool = true
    var expandRepository: Bool = false

    @State private var repoPathDraft: String = ""
    @State private var remoteURLDraft: String = ""
    @State private var branchDraft: String = ""
    @State private var migrateExisting: Bool = true
    @State private var tokenDraft: String = ""
    @State private var tokenErrorMessage: String?
    @State private var isTokenExpanded: Bool = false
    @State private var isConfigureExpanded: Bool = false

    private var showFullSyncConfiguration: Bool {
        gitSync.config.isEnabled
            || conspiracyEnabled
            || quillEnabled
            || isConfigureExpanded
            || !gitSync.unresolvedConflicts.isEmpty
    }

    private var trimmedRemoteDraft: String {
        remoteURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedBranchDraft: String {
        let trimmed = branchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "main" : trimmed
    }

    private var trimmedRepoPathDraft: String {
        let trimmed = repoPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AppStorage.shared.defaultSyncDirectory().path : trimmed
    }

    private var draftIsHTTPS: Bool {
        GitProcessRunner.isHTTPURL(trimmedRemoteDraft)
    }

    private var draftAbbreviatedPath: String {
        let expanded = (trimmedRepoPathDraft as NSString).expandingTildeInPath
        return (expanded as NSString).abbreviatingWithTildeInPath
    }

    private var draftIsDefaultRepoPath: Bool {
        let expanded = (trimmedRepoPathDraft as NSString).expandingTildeInPath
        let draftURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        return draftURL == AppStorage.shared.defaultSyncDirectory().standardizedFileURL
    }

    private var hasUnsavedRepositoryChanges: Bool {
        let currentRepo = URL(fileURLWithPath: (gitSync.config.repositoryPath as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        let draftRepo = URL(fileURLWithPath: (trimmedRepoPathDraft as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        let currentRemote = gitSync.config.remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentBranch = gitSync.config.branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCurrentBranch = currentBranch.isEmpty ? "main" : currentBranch
        return draftRepo != currentRepo
            || trimmedRemoteDraft != currentRemote
            || trimmedBranchDraft != normalizedCurrentBranch
    }

    private var repoPathChangedFromActive: Bool {
        let currentRepo = URL(fileURLWithPath: (gitSync.config.repositoryPath as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        let draftRepo = URL(fileURLWithPath: (trimmedRepoPathDraft as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        return draftRepo != currentRepo
    }

    private func buildDraftConfig() -> GitSyncConfig {
        var next = gitSync.config
        next.repositoryPath = trimmedRepoPathDraft
        next.remoteURL = trimmedRemoteDraft
        next.branch = trimmedBranchDraft
        next.useKeychainToken = gitSync.hasSavedKeychainToken
        return next
    }

    var body: some View {
        Group {
            statusSection
            if showFullSyncConfiguration {
                repositorySection
                contentSection
                scheduleAndConflictsSection
                if !gitSync.unresolvedConflicts.isEmpty {
                    conflictsSection
                }
            }
        }
        .onAppear {
            syncDraftsFromConfig()
            gitSync.pruneDeletedConflicts(persist: true)
            if draftIsHTTPS || gitSync.hasSavedKeychainToken {
                isTokenExpanded = true
            }
            if expandRepository {
                isConfigureExpanded = true
            }
        }
        .onChange(of: expandRepository) { _, expand in
            if expand {
                isConfigureExpanded = true
            }
        }
        .onChange(of: gitSync.config.repositoryPath) { _, newValue in
            if repoPathDraft != newValue { repoPathDraft = newValue }
        }
        .onChange(of: gitSync.config.remoteURL) { _, newValue in
            if remoteURLDraft != newValue { remoteURLDraft = newValue }
        }
        .onChange(of: gitSync.config.branch) { _, newValue in
            if branchDraft != newValue { branchDraft = newValue }
        }
        .onChange(of: remoteURLDraft) { _, newValue in
            if GitProcessRunner.isHTTPURL(newValue) {
                isTokenExpanded = true
            }
        }
    }

    // MARK: - Status & Sync Now

    private var statusSection: some View {
        Section {
            if !gitSync.isGitAvailable {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(OB.amberText)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Git command-line tools not found")
                            .font(.callout.weight(.semibold))
                        Text("Install Xcode Command Line Tools (`xcode-select --install`) or Homebrew Git to enable Git Sync.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Toggle(isOn: Binding(
                get: { gitSync.config.isEnabled },
                set: { enabled in
                    if enabled {
                        Task {
                            await gitSync.enableAndPrepareSync(
                                draftConfig: buildDraftConfig(),
                                migrateExisting: migrateExisting
                            )
                        }
                    } else {
                        gitSync.disableSync(restorePreviousFolders: true)
                    }
                }
            )) {
                SettingLabel(
                    title: "Enable Git Sync",
                    subtitle: "Keep your Markdown notes synced across Macs with your own Git repository."
                )
            }
            .disabled(!gitSync.isGitAvailable || gitSync.isApplyingSetup)

            if showFullSyncConfiguration {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    LabeledContent {
                        HStack(spacing: 8) {
                            Button {
                                gitSync.syncNow()
                            } label: {
                                HStack(spacing: 5) {
                                    if gitSync.isSyncing {
                                        ProgressView()
                                            .controlSize(.mini)
                                    } else {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                    }
                                    Text("Sync Now")
                                }
                            }
                            .controlSize(.small)
                            .disabled(!gitSync.config.isEnabled || gitSync.isSyncing || !gitSync.isGitAvailable)

                            Button("Open Folder") {
                                gitSync.revealRepositoryInFinder()
                            }
                            .controlSize(.small)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            statusIcon
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: statusTitle(at: context.date))
                                    .font(.body)
                                    .foregroundStyle(statusForeground)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let detail = statusSubtitle {
                                    Text(verbatim: detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            } else {
                LabeledContent {
                    Button("Configure…") {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isConfigureExpanded = true
                        }
                    }
                    .controlSize(.small)
                } label: {
                    SettingLabel(
                        title: "Repository & schedule",
                        subtitle: "Syncs Quill notes and optional Conspiracy meetings to a Git repository."
                    )
                }
            }
        } header: {
            Text("Git Sync")
                .id("labs-git-sync")
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch gitSync.activity {
        case .disabled:
            Image(systemName: "circle")
                .foregroundStyle(.secondary)
        case .syncing:
            ProgressView()
                .controlSize(.mini)
        case .offline:
            Image(systemName: "wifi.slash")
                .foregroundStyle(OB.amberText)
        case .pausedForActivity:
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(OB.amberText)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(MurderUI.crimson)
        case .idle:
            if !gitSync.unresolvedConflicts.isEmpty {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(OB.amberText)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(OB.greenText)
            }
        }
    }

    private var statusForeground: Color {
        switch gitSync.activity {
        case .error:
            return MurderUI.crimson
        case .offline, .pausedForActivity:
            return OB.amberText
        case .idle where !gitSync.unresolvedConflicts.isEmpty:
            return OB.amberText
        default:
            return .primary
        }
    }

    private func statusTitle(at date: Date) -> String {
        switch gitSync.activity {
        case .disabled:
            return String(localized: "Git Sync is off", comment: "Git Sync status headline when disabled.")
        case .syncing:
            return String(localized: "Syncing…", comment: "Git Sync status headline while syncing.")
        case .offline:
            return String(localized: "Offline", comment: "Git Sync status headline when offline.")
        case .pausedForActivity:
            return String(localized: "Paused during recording", comment: "Git Sync status headline when paused for recording or dictation.")
        case .error(let message):
            return String(localized: "Sync error: \(message)", comment: "Git Sync status headline on error.")
        case .idle:
            if !gitSync.unresolvedConflicts.isEmpty {
                let count = gitSync.unresolvedConflicts.count
                return count == 1
                    ? String(localized: "1 sync conflict to review", comment: "Git Sync status headline when one unresolved conflict exists.")
                    : String(localized: "\(count) sync conflicts to review", comment: "Git Sync status headline when multiple unresolved conflicts exist.")
            }
            if let rel = gitSync.relativeLastSyncedText(referenceDate: date) {
                return String(localized: "Up to date · \(rel)", comment: "Git Sync status headline when synced recently.")
            }
            return String(localized: "Ready to sync", comment: "Git Sync status headline before first sync.")
        }
    }

    private var statusSubtitle: String? {
        if case .error = gitSync.activity {
            return nil
        }
        if gitSync.isLowPowerMode && gitSync.config.isEnabled && gitSync.config.frequency != .manual {
            let base = gitSync.lastOutcomeSummary
            let note = String(localized: "Low Power Mode active — sync interval doubled", comment: "Subtitle note in Sync settings when macOS Low Power Mode is active.")
            if let base, !base.isEmpty, base != "Up to date" {
                return "\(base) · \(note)"
            }
            return note
        }
        if let summary = gitSync.lastOutcomeSummary, !summary.isEmpty, summary != "Up to date" {
            return summary
        }
        return nil
    }

    // MARK: - Repository Section

    private var repositorySection: some View {
        Section {
            LabeledContent {
                HStack(spacing: 6) {
                    Button("Choose Folder…") {
                        if let picked = gitSync.chooseRepositoryFolder(currentPath: repoPathDraft) {
                            repoPathDraft = picked
                        }
                    }
                    .controlSize(.small)

                    if !draftIsDefaultRepoPath {
                        Button("Reset Default") {
                            repoPathDraft = AppStorage.shared.defaultSyncDirectory().path
                        }
                        .controlSize(.small)
                    }
                }
            } label: {
                SettingLabel(
                    title: "Local repository folder",
                    verbatimSubtitle: draftAbbreviatedPath
                )
            }

            LabeledContent {
                TextField(
                    "",
                    text: $remoteURLDraft,
                    prompt: Text(verbatim: "git@github.com:you/notes.git or https://…")
                )
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .textFieldStyle(.roundedBorder)
                .font(.system(.callout, design: .monospaced))
                .frame(width: 340)
                .accessibilityLabel("Remote URL")
            } label: {
                if trimmedRemoteDraft.isEmpty {
                    SettingLabel(
                        title: "Remote URL",
                        subtitle: "Optional. Leave empty to keep local Git version history without a remote."
                    )
                } else {
                    Text("Remote URL")
                }
            }

            LabeledContent("Branch") {
                HStack(spacing: 8) {
                    TextField(
                        "",
                        text: $branchDraft,
                        prompt: Text(verbatim: "main")
                    )
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Branch")

                    Button {
                        Task {
                            await gitSync.testConnection(remoteURL: trimmedRemoteDraft)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if gitSync.isTestingConnection {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            Text("Test Connection")
                        }
                    }
                    .controlSize(.regular)
                    .disabled(trimmedRemoteDraft.isEmpty || gitSync.isTestingConnection || !gitSync.isGitAvailable)
                }
                .frame(width: 340)
            }

            if let result = gitSync.connectionTestResult {
                connectionTestPill(result)
            }

            DisclosureGroup(isExpanded: $isTokenExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        SecureField(
                            "",
                            text: $tokenDraft,
                            prompt: Text("Personal access token")
                        )
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Personal access token")

                        Button("Save") {
                            saveTokenDraft()
                        }
                        .controlSize(.regular)
                        .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if gitSync.hasSavedKeychainToken {
                        HStack(spacing: 8) {
                            Label("Saved in Keychain", systemImage: "checkmark.shield.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(OB.greenText)
                            Spacer()
                            Button("Remove Token", role: .destructive) {
                                gitSync.clearKeychainToken()
                                tokenDraft = ""
                                tokenErrorMessage = nil
                            }
                            .controlSize(.small)
                        }
                    }

                    if let tokenErrorMessage {
                        Text(verbatim: tokenErrorMessage)
                            .font(.caption)
                            .foregroundStyle(MurderUI.crimson)
                    }

                    Text("SSH remotes automatically use your existing ~/.ssh keys and ssh-agent.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            } label: {
                HStack(spacing: 8) {
                    Text("HTTPS Access Token (Optional)")
                    if gitSync.hasSavedKeychainToken {
                        Text("Saved in Keychain")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(OB.greenText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.corvanibGreen.opacity(0.14), in: Capsule())
                    }
                }
            }

            if !gitSync.config.isEnabled || hasUnsavedRepositoryChanges {
                VStack(alignment: .leading, spacing: 10) {
                    if !gitSync.config.isEnabled || repoPathChangedFromActive {
                        Toggle("Copy existing notes into sync folder", isOn: $migrateExisting)
                            .controlSize(.small)
                    }

                    HStack {
                        Spacer()
                        Button {
                            Task {
                                await gitSync.enableAndPrepareSync(
                                    draftConfig: buildDraftConfig(),
                                    migrateExisting: migrateExisting
                                )
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if gitSync.isApplyingSetup {
                                    ProgressView()
                                        .controlSize(.mini)
                                }
                                Text(gitSync.config.isEnabled ? "Apply Changes" : "Connect & Sync")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(!gitSync.isGitAvailable || gitSync.isApplyingSetup)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Repository")
        } footer: {
            if !isTokenExpanded {
                Text("SSH remotes automatically use your existing ~/.ssh keys and ssh-agent.")
            }
        }
    }

    @ViewBuilder
    private func connectionTestPill(_ result: GitConnectionTestResult) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: result.isReachable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(result.isReachable ? OB.greenText : MurderUI.crimson)
                .font(.callout)

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: result.message)
                    .font(.caption)
                    .foregroundStyle(result.isReachable ? OB.greenText : MurderUI.crimson)
                    .fixedSize(horizontal: false, vertical: true)

                if result.isReachable,
                   let detected = result.detectedBranch,
                   detected != trimmedBranchDraft {
                    Button {
                        branchDraft = detected
                    } label: {
                        Text("Use detected branch ‘\(detected)’")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.link)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(result.isReachable ? Color.corvanibGreen.opacity(0.10) : MurderUI.crimson.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(result.isReachable ? Color.corvanibGreen.opacity(0.28) : MurderUI.crimson.opacity(0.28), lineWidth: 0.75)
        )
    }

    // MARK: - What to Sync

    private var contentSection: some View {
        Section {
            LabeledContent {
                Label(
                    gitSync.config.isEnabled ? "Synced" : "Included",
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(gitSync.config.isEnabled ? OB.greenText : .secondary)
            } label: {
                SettingLabel(
                    title: "Quill Notes",
                    subtitle: "Synced in the notes/ subfolder."
                )
            }

            Toggle(isOn: Binding(
                get: { gitSync.config.syncMeetings },
                set: { enabled in
                    Task {
                        await gitSync.setSyncMeetings(enabled)
                    }
                }
            )) {
                SettingLabel(
                    title: "Conspiracy Meetings",
                    subtitle: gitSync.config.syncMeetings
                        ? "Meeting transcripts synced in the meetings/ subfolder."
                        : "Kept local-only when off (excluded from Git via .gitignore)."
                )
            }
            .disabled(gitSync.isApplyingSetup)
        } header: {
            Text("What to Sync")
        }
    }

    // MARK: - Schedule & Conflicts

    private var scheduleAndConflictsSection: some View {
        Section {
            LabeledContent {
                Picker("Sync frequency", selection: Binding(
                    get: { gitSync.config.frequency },
                    set: { gitSync.updateFrequency($0) }
                )) {
                    ForEach(GitSyncFrequency.allCases) { freq in
                        Text(verbatim: freq.displayName).tag(freq)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            } label: {
                SettingLabel(
                    title: "Sync Frequency",
                    subtitle: "Automatically skips when offline, relaxes in Low Power Mode, and pauses while recording or dictating."
                )
            }

            LabeledContent {
                Picker("Merge conflicts", selection: Binding(
                    get: { gitSync.config.conflictStrategy },
                    set: { gitSync.updateConflictStrategy($0) }
                )) {
                    ForEach(GitConflictStrategy.allCases) { strategy in
                        Text(verbatim: strategy.displayName).tag(strategy)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            } label: {
                SettingLabel(
                    title: "Merge Conflicts",
                    subtitle: conflictStrategySubtitle
                )
            }
        } header: {
            Text("Schedule & Conflicts")
        }
    }

    private var conflictStrategySubtitle: LocalizedStringKey {
        switch gitSync.config.conflictStrategy {
        case .keepBoth:
            return "Saves a separate #sync-conflict copy with a [[Note]] link so neither edit is ever lost."
        case .preferLocal:
            return "Keeps your local edits when the same lines changed on both Macs."
        case .preferRemote:
            return "Keeps the incoming remote version when the same lines changed on both Macs."
        }
    }

    // MARK: - Unresolved Conflicts

    private var conflictsSection: some View {
        Section {
            ForEach(gitSync.unresolvedConflicts) { record in
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "doc.badge.ellipsis")
                        .foregroundStyle(OB.amberText)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: record.originalTitle)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text(record.section == .notes ? "Quill" : "Conspiracy")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                        Text(verbatim: "\(record.occurredAt.formatted(date: .abbreviated, time: .shortened)) · \((record.conflictCopyRelativePath as NSString).lastPathComponent)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    Button(record.section == .notes && quillEnabled ? "Open in Quill" : "Reveal") {
                        gitSync.openConflictInQuill(record)
                    }
                    .controlSize(.small)

                    Button("Dismiss") {
                        gitSync.dismissConflict(record)
                    }
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Sync Conflicts (\(gitSync.unresolvedConflicts.count))")
        }
    }

    // MARK: - Helpers

    private func syncDraftsFromConfig() {
        repoPathDraft = gitSync.config.repositoryPath
        remoteURLDraft = gitSync.config.remoteURL
        branchDraft = gitSync.config.branch
    }

    private func saveTokenDraft() {
        let trimmed = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try gitSync.saveKeychainToken(trimmed)
            tokenDraft = ""
            tokenErrorMessage = nil
        } catch {
            tokenErrorMessage = error.localizedDescription
        }
    }
}

/// Quiet circular Git Sync status & manual trigger button shared by Quill and Conspiracy sidebar footers.
struct GitSyncSidebarButton: View {
    @ObservedObject var gitSync: GitSyncController
    @State private var isHovered = false

    private var dotColor: Color? {
        switch gitSync.activity {
        case .disabled, .syncing:
            return nil
        case .error:
            return MurderUI.crimson
        case .offline, .pausedForActivity:
            return Color.corvanibAmber
        case .idle:
            if !gitSync.unresolvedConflicts.isEmpty {
                return Color.corvanibAmber
            }
            return QuillUI.emerald
        }
    }

    private var iconColor: Color {
        switch gitSync.activity {
        case .error:
            return MurderUI.crimson
        case .syncing:
            return QuillUI.emerald
        default:
            return isHovered ? OB.text : OB.secondary
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let title = tooltipTitle(at: context.date)
            Button {
                gitSync.syncNow()
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(iconColor)
                        .symbolEffect(.rotate, options: .repeating, isActive: gitSync.isSyncing)
                        .frame(width: 26, height: 26)
                        .background(isHovered ? MurderUI.surfaceHover : MurderUI.subtleSurface, in: Circle())
                        .overlay(Circle().strokeBorder(MurderUI.hairline, lineWidth: 0.85))

                    if let dotColor {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor).opacity(0.85), lineWidth: 1))
                            .offset(x: -1, y: 1)
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(gitSync.isSyncing)
            .onHover { isHovered = $0 }
            .quillHoverTooltip(
                title,
                detail: gitSync.tooltipDetail,
                alignment: .trailing
            )
            .accessibilityLabel(title)
        }
    }

    private func tooltipTitle(at date: Date) -> String {
        if case .idle = gitSync.activity, gitSync.unresolvedConflicts.isEmpty,
           let rel = gitSync.relativeLastSyncedText(referenceDate: date) {
            return String(localized: "Git Sync · Synced \(rel)", comment: "Hover tooltip title showing relative last sync time.")
        }
        return gitSync.tooltipTitle
    }
}
