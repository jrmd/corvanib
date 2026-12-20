import CorvanibCore
import SwiftUI

struct QuillIOSSettingsView: View {
    @ObservedObject var controller: QuillIOSController
    @ObservedObject var gitSync: QuillIOSGitSyncController
    @ObservedObject var dictionary: DictionaryStore
    let initialFocus: QuillIOSController.SettingsSectionFocus

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: QuillIOSController.SettingsSectionFocus = .sync

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Settings Section", selection: $selectedTab) {
                    Text("Git Sync").tag(QuillIOSController.SettingsSectionFocus.sync)
                    Text("Voice & Models").tag(QuillIOSController.SettingsSectionFocus.models)
                    Text("Dictionary").tag(QuillIOSController.SettingsSectionFocus.dictionary)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                switch selectedTab {
                case .sync:
                    QuillIOSSyncSettingsForm(controller: controller, gitSync: gitSync)
                case .models:
                    QuillIOSModelsSettingsForm(controller: controller)
                case .dictionary:
                    QuillIOSDictionarySettingsForm(dictionary: dictionary)
                }
            }
            .background(QuillTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("Corvanib Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(QuillTheme.accent)
                }
            }
            .onAppear {
                selectedTab = initialFocus
            }
        }
    }
}

// MARK: - Git Sync Settings

private struct QuillIOSSyncSettingsForm: View {
    @ObservedObject var controller: QuillIOSController
    @ObservedObject var gitSync: QuillIOSGitSyncController
    @Environment(\.dismiss) private var dismiss

    @State private var remoteURLDraft: String = ""
    @State private var branchDraft: String = ""
    @State private var migrateExisting: Bool = true
    @State private var tokenDraft: String = ""
    @State private var tokenError: String?
    @State private var sshError: String?
    @State private var copiedPublicKeyNotice = false
    @State private var showImportKeySheet = false
    @State private var showDeleteKeyAlert = false

    private var trimmedRemote: String {
        remoteURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedBranch: String {
        let b = branchDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return b.isEmpty ? "main" : b
    }

    private var hasUnsavedRepoChanges: Bool {
        let currentRemote = gitSync.config.remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentBranch = gitSync.config.branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let normBranch = currentBranch.isEmpty ? "main" : currentBranch
        return trimmedRemote != currentRemote || trimmedBranch != normBranch
    }

    private func buildDraftConfig() -> GitSyncConfig {
        var next = gitSync.config
        next.remoteURL = trimmedRemote
        next.branch = trimmedBranch
        next.useKeychainToken = gitSync.hasSavedKeychainToken
        return next
    }

    var body: some View {
        Form {
            statusSection
            repositorySection
            sshKeySection
            httpsTokenSection
            scheduleAndConflictsSection
            if !gitSync.notesConflicts.isEmpty {
                conflictsSection
            }
        }
        .scrollContentBackground(.hidden)
        .background(QuillTheme.canvasBackground)
        .onAppear {
            remoteURLDraft = gitSync.config.remoteURL
            branchDraft = gitSync.config.branch.isEmpty ? "main" : gitSync.config.branch
            gitSync.pruneDeletedConflicts(persist: true)
        }
        .sheet(isPresented: $showImportKeySheet) {
            QuillIOSImportSSHKeySheet(gitSync: gitSync)
                .preferredColorScheme(.dark)
        }
        .alert("Delete SSH Key?", isPresented: $showDeleteKeyAlert) {
            Button("Delete", role: .destructive) {
                gitSync.deleteSSHKeyPair()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removing this key from Keychain will stop SSH authentication until you generate or import another key.")
        }
    }

    // MARK: Status Section

    private var statusSection: some View {
        Section {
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
                        gitSync.disableSync()
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Git Sync")
                        .font(.body.weight(.medium))
                    Text("Two-way Markdown note sync compatible with macOS Corvanib.")
                        .font(.caption)
                        .foregroundStyle(QuillTheme.secondaryText)
                }
            }
            .tint(QuillTheme.toggleTint)
            .disabled(gitSync.isApplyingSetup)

            TimelineView(.periodic(from: .now, by: 30)) { context in
                HStack(spacing: 10) {
                    statusIcon
                    VStack(alignment: .leading, spacing: 2) {
                        Text(gitSync.statusTitle(at: context.date))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(statusColor)
                        if let detail = statusDetail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(QuillTheme.secondaryText)
                                .lineLimit(3)
                        }
                    }
                    Spacer()
                    Button {
                        gitSync.syncNow()
                    } label: {
                        if gitSync.isSyncing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Sync Now")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(QuillTheme.accent)
                    .disabled(!gitSync.config.isEnabled || gitSync.isSyncing)
                }
            }
        } header: {
            Text("Status")
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch gitSync.activity {
        case .disabled:
            Image(systemName: "circle")
                .foregroundStyle(QuillTheme.tertiaryText)
        case .syncing:
            ProgressView()
                .controlSize(.small)
                .tint(QuillTheme.accent)
        case .offline:
            Image(systemName: "wifi.slash")
                .foregroundStyle(QuillTheme.amber)
        case .pausedForActivity:
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(QuillTheme.amber)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(QuillTheme.crimson)
        case .idle:
            Image(systemName: gitSync.notesConflicts.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(gitSync.notesConflicts.isEmpty ? QuillTheme.statusGreen : QuillTheme.amber)
        }
    }

    private var statusColor: Color {
        switch gitSync.activity {
        case .error: QuillTheme.crimson
        case .offline, .pausedForActivity: QuillTheme.amber
        case .idle where !gitSync.notesConflicts.isEmpty: QuillTheme.amber
        default: QuillTheme.text
        }
    }

    private var statusDetail: String? {
        if case .error(let msg) = gitSync.activity {
            return msg
        }
        if gitSync.isLowPowerMode && gitSync.config.isEnabled && gitSync.config.frequency != .manual {
            return "Low Power Mode active — sync interval doubled"
        }
        if let summary = gitSync.lastOutcomeSummary, !summary.isEmpty, summary != "Up to date" {
            return summary
        }
        return nil
    }

    // MARK: Repository Section

    private var repositorySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Remote URL")
                    .font(.caption)
                    .foregroundStyle(QuillTheme.secondaryText)
                TextField("git@github.com:you/notes.git or https://…", text: $remoteURLDraft)
                    .font(.system(.callout, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }

            HStack {
                Text("Branch")
                Spacer()
                TextField("main", text: $branchDraft)
                    .font(.system(.callout, design: .monospaced))
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(maxWidth: 160)
            }

            if !gitSync.config.isEnabled {
                Toggle("Migrate existing notes into sync folder", isOn: $migrateExisting)
                    .tint(QuillTheme.toggleTint)
            }

            HStack {
                Button {
                    Task {
                        await gitSync.testConnection(remoteURL: trimmedRemote)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if gitSync.isTestingConnection {
                            ProgressView().controlSize(.small)
                        }
                        Text("Test Connection")
                    }
                }
                .disabled(trimmedRemote.isEmpty || gitSync.isTestingConnection)

                Spacer()

                if gitSync.config.isEnabled && hasUnsavedRepoChanges {
                    Button("Apply") {
                        Task {
                            await gitSync.enableAndPrepareSync(
                                draftConfig: buildDraftConfig(),
                                migrateExisting: false
                            )
                        }
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(QuillTheme.accent)
                    .disabled(gitSync.isApplyingSetup)
                }
            }

            if let result = gitSync.connectionTestResult {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: result.isReachable ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(result.isReachable ? QuillTheme.statusGreen : QuillTheme.crimson)
                        Text(result.message)
                            .font(.caption)
                            .foregroundStyle(result.isReachable ? QuillTheme.secondaryText : QuillTheme.crimson)
                    }
                    if result.isReachable,
                       let detected = result.detectedBranch,
                       detected != trimmedBranch {
                        Button("Use detected branch “\(detected)”") {
                            branchDraft = detected
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(QuillTheme.accent)
                    }
                }
            }
        } header: {
            Text("Repository")
        } footer: {
            Text("Only the `notes/` folder is staged and synced; any `meetings/` folder from macOS Corvanib is preserved untouched.")
        }
    }

    // MARK: SSH Key Section

    private var sshKeySection: some View {
        Section {
            if let keyPair = gitSync.sshKeyPair {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("SSH Key Ready", systemImage: "key.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(QuillTheme.text)
                        Spacer()
                        if !keyPair.publicKey.isEmpty {
                            Button(copiedPublicKeyNotice ? "Copied!" : "Copy Public Key") {
                                if gitSync.copySSHPublicKey() {
                                    copiedPublicKeyNotice = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                        copiedPublicKeyNotice = false
                                    }
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .tint(QuillTheme.accent)
                        }
                    }

                    if !keyPair.fingerprintSHA256.isEmpty {
                        Text(keyPair.fingerprintSHA256)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(QuillTheme.secondaryText)
                            .textSelection(.enabled)
                    }
                }

                Button("Import Different Private Key…") {
                    showImportKeySheet = true
                }

                Button("Delete SSH Key", role: .destructive) {
                    showDeleteKeyAlert = true
                }
            } else {
                Button {
                    do {
                        _ = try gitSync.generateSSHKeyPair()
                        sshError = nil
                    } catch {
                        sshError = error.localizedDescription
                    }
                } label: {
                    Label("Generate Ed25519 Key", systemImage: "key.badge.plus")
                        .foregroundStyle(QuillTheme.accent)
                }

                Button {
                    showImportKeySheet = true
                } label: {
                    Label("Import Private Key…", systemImage: "square.and.arrow.down")
                }
            }

            if let sshError {
                Text(sshError)
                    .font(.caption)
                    .foregroundStyle(QuillTheme.crimson)
            }

            Button("Reset Trusted SSH Host Keys") {
                gitSync.clearKnownHostKeys()
                controller.showStatusNotice("Cleared trusted SSH hosts")
            }
            .font(.footnote)
            .foregroundStyle(QuillTheme.secondaryText)
        } header: {
            Text("SSH Key")
        } footer: {
            Text("Add the copied public key as a Deploy Key (with write access) or SSH Key on GitHub, GitLab, or your Git server.")
        }
    }

    // MARK: HTTPS PAT Section

    private var httpsTokenSection: some View {
        Section {
            HStack(spacing: 8) {
                SecureField("Personal access token", text: $tokenDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save") {
                    do {
                        try gitSync.saveKeychainToken(tokenDraft)
                        tokenDraft = ""
                        tokenError = nil
                    } catch {
                        tokenError = error.localizedDescription
                    }
                }
                .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .foregroundStyle(QuillTheme.accent)
            }

            if gitSync.hasSavedKeychainToken {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundStyle(QuillTheme.statusGreen)
                        Text("Token saved in Keychain")
                            .foregroundStyle(QuillTheme.secondaryText)
                    }
                    .font(.caption.weight(.semibold))
                    Spacer()
                    Button("Remove Token", role: .destructive) {
                        gitSync.clearKeychainToken()
                        tokenDraft = ""
                        tokenError = nil
                    }
                    .font(.caption.weight(.semibold))
                }
            }

            if let tokenError {
                Text(tokenError)
                    .font(.caption)
                    .foregroundStyle(QuillTheme.crimson)
            }
        } header: {
            Text("HTTPS Personal Access Token")
        } footer: {
            Text("Optional. Required only for private `https://` remotes.")
        }
    }

    // MARK: Schedule & Conflict Strategy

    private var scheduleAndConflictsSection: some View {
        Section {
            Picker("Sync Frequency", selection: Binding(
                get: { gitSync.config.frequency },
                set: { gitSync.updateFrequency($0) }
            )) {
                ForEach(GitSyncFrequency.allCases) { freq in
                    Text(freq.displayName).tag(freq)
                }
            }

            Picker("Merge Conflicts", selection: Binding(
                get: { gitSync.config.conflictStrategy },
                set: { gitSync.updateConflictStrategy($0) }
            )) {
                ForEach(GitConflictStrategy.allCases) { strategy in
                    Text(strategy.displayName).tag(strategy)
                }
            }
        } header: {
            Text("Schedule & Conflicts")
        }
    }

    // MARK: Unresolved Conflicts

    private var conflictsSection: some View {
        Section {
            ForEach(gitSync.notesConflicts) { record in
                VStack(alignment: .leading, spacing: 6) {
                    Text(record.originalTitle)
                        .font(.subheadline.weight(.semibold))
                    Text(record.conflictCopyRelativePath)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(QuillTheme.secondaryText)
                    HStack(spacing: 12) {
                        if let copyURL = gitSync.conflictCopyURL(for: record) {
                            Button("Open Conflict Copy") {
                                controller.openNote(at: copyURL)
                                dismiss()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(QuillTheme.accent)
                        }
                        Button("Dismiss") {
                            gitSync.dismissConflict(record)
                        }
                        .font(.caption)
                        .foregroundStyle(QuillTheme.secondaryText)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Unresolved Conflicts (\(gitSync.notesConflicts.count))")
        }
    }
}

// MARK: - Import SSH Private Key Sheet

private struct QuillIOSImportSSHKeySheet: View {
    @ObservedObject var gitSync: QuillIOSGitSyncController
    @Environment(\.dismiss) private var dismiss

    @State private var privateKeyPEM = ""
    @State private var publicKey = ""
    @State private var passphrase = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $privateKeyPEM)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 150)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Private Key (PEM)")
                } footer: {
                    Text("Paste your `-----BEGIN OPENSSH PRIVATE KEY-----` block. Stored securely in iOS Keychain.")
                }

                Section {
                    TextField("Optional ssh-ed25519 AAAA…", text: $publicKey)
                        .font(.system(.caption, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Passphrase (if encrypted)", text: $passphrase)
                } header: {
                    Text("Optional")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(QuillTheme.crimson)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(QuillTheme.canvasBackground)
            .navigationTitle("Import SSH Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        do {
                            _ = try gitSync.importSSHPrivateKey(
                                privateKeyPEM,
                                publicKey: publicKey.isEmpty ? nil : publicKey,
                                passphrase: passphrase.isEmpty ? nil : passphrase
                            )
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(QuillTheme.accent)
                    .disabled(privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - Voice & Models Settings

private struct QuillIOSModelsSettingsForm: View {
    @ObservedObject var controller: QuillIOSController

    var body: some View {
        let _ = controller.modelRevision
        Form {
            Section {
                ForEach(controller.supportedSpeechModels) { model in
                    speechModelRow(model)
                }
            } header: {
                Text("Speech Recognition")
            } footer: {
                Text("All speech models run 100% locally on your device. No audio leaves your iPhone or iPad.")
            }

            Section {
                Button {
                    controller.setCleanupSelection(nil)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Off")
                                .font(.body.weight(.medium))
                                .foregroundStyle(QuillTheme.text)
                            Text("Keep transcripts straight from the speech model.")
                                .font(.caption)
                                .foregroundStyle(QuillTheme.secondaryText)
                        }
                        Spacer()
                        if !controller.cleanupEnabled {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.bold))
                                .foregroundStyle(QuillTheme.accent)
                        }
                    }
                }

                ForEach(controller.supportedCleanupModels) { model in
                    cleanupModelRow(model)
                }
            } header: {
                Text("Dictation Cleanup Tagger")
            } footer: {
                Text("Core ML sequence taggers strip filler words and self-corrections in milliseconds without hallucinating words.")
            }

            Section {
                Toggle(isOn: $controller.autoTidyVoiceNotes) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-Tidy Voice Notes")
                        Text("Automatically format dictated passages into Markdown using Apple Intelligence.")
                            .font(.caption)
                            .foregroundStyle(QuillTheme.secondaryText)
                    }
                }
                .tint(QuillTheme.toggleTint)
                .disabled(!controller.tidierAvailability.isAvailable)

                if !controller.tidierAvailability.isAvailable {
                    Text(QuillTheme.iosAvailabilityReason(for: controller.tidierAvailability))
                        .font(.caption)
                        .foregroundStyle(QuillTheme.secondaryText)
                }
            } header: {
                Text("Apple Intelligence")
            }

            Section {
                HStack {
                    Text("On-Device Model Storage")
                    Spacer()
                    Text(QuillTheme.formatBytes(ModelStorage.totalBytesUsed))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(QuillTheme.secondaryText)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(QuillTheme.canvasBackground)
    }

    private func speechModelRow(_ model: SpeechModel) -> some View {
        let isInstalled = model.isInstalled
        let isActive = controller.selectedSpeechModel == model
        let isDownloading = controller.downloadingSpeechModel == model

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    if isInstalled {
                        controller.selectSpeechModel(model)
                    } else if controller.downloadingSpeechModel == nil && controller.downloadingCleanupModel == nil {
                        controller.downloadSpeechModel(model)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(model.displayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(QuillTheme.text)
                            if isActive && isInstalled {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(QuillTheme.accent)
                            }
                        }
                        Text(model.detail)
                            .font(.caption)
                            .foregroundStyle(QuillTheme.secondaryText)
                        Text(isInstalled ? QuillTheme.formatBytes(model.installedBytes) : "~\(QuillTheme.formatBytes(model.approximateBytes))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(QuillTheme.tertiaryText)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                if isDownloading {
                    Button("Cancel") {
                        controller.cancelModelDownload()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(QuillTheme.amber)
                } else if isInstalled {
                    Button(role: .destructive) {
                        controller.deleteSpeechModel(model)
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .foregroundStyle(QuillTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(model.displayName)")
                } else {
                    Button {
                        controller.downloadSpeechModel(model)
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(QuillTheme.accent)
                    .disabled(controller.downloadingSpeechModel != nil || controller.downloadingCleanupModel != nil)
                }
            }

            if isDownloading {
                VStack(alignment: .leading, spacing: 4) {
                    if let progress = controller.modelDownloadProgress {
                        ProgressView(value: progress)
                            .tint(QuillTheme.accent)
                    } else {
                        ProgressView()
                            .tint(QuillTheme.accent)
                    }
                    if let status = controller.modelDownloadStatus {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(QuillTheme.secondaryText)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func cleanupModelRow(_ model: CleanupModel) -> some View {
        let isInstalled = model.isInstalled
        let isActive = controller.cleanupEnabled && controller.selectedCleanupModel == model
        let isDownloading = controller.downloadingCleanupModel == model

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    if isInstalled {
                        controller.setCleanupSelection(model)
                    } else if controller.downloadingSpeechModel == nil && controller.downloadingCleanupModel == nil {
                        controller.downloadCleanupModel(model)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(model.displayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(QuillTheme.text)
                            if isActive && isInstalled {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(QuillTheme.accent)
                            }
                        }
                        Text(model.detail)
                            .font(.caption)
                            .foregroundStyle(QuillTheme.secondaryText)
                        Text(isInstalled ? QuillTheme.formatBytes(model.installedBytes) : "~\(QuillTheme.formatBytes(model.approximateBytes))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(QuillTheme.tertiaryText)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                if isDownloading {
                    Button("Cancel") {
                        controller.cancelModelDownload()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(QuillTheme.amber)
                } else if isInstalled {
                    Button(role: .destructive) {
                        controller.deleteCleanupModel(model)
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .foregroundStyle(QuillTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(model.displayName)")
                } else {
                    Button {
                        controller.downloadCleanupModel(model)
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(QuillTheme.accent)
                    .disabled(controller.downloadingSpeechModel != nil || controller.downloadingCleanupModel != nil)
                }
            }

            if isDownloading {
                VStack(alignment: .leading, spacing: 4) {
                    if let progress = controller.modelDownloadProgress {
                        ProgressView(value: progress)
                            .tint(QuillTheme.accent)
                    } else {
                        ProgressView()
                            .tint(QuillTheme.accent)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Personal Dictionary Settings

private struct QuillIOSDictionarySettingsForm: View {
    @ObservedObject var dictionary: DictionaryStore

    @State private var heardDraft = ""
    @State private var replacementDraft = ""
    @State private var caseSensitiveDraft = false

    private var canAdd: Bool {
        !heardDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section {
                TextField("Heard as (e.g. corva nib, murmur)", text: $heardDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Replace with (e.g. Corvanib)", text: $replacementDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("Case sensitive", isOn: $caseSensitiveDraft)
                    .tint(QuillTheme.toggleTint)
                Button {
                    let replacement = replacementDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let effectiveReplacement = replacement.isEmpty ? heardDraft.trimmingCharacters(in: .whitespacesAndNewlines) : replacement
                    if dictionary.upsert(
                        heard: heardDraft,
                        replacement: effectiveReplacement,
                        caseSensitive: caseSensitiveDraft,
                        kind: .spelling
                    ) {
                        heardDraft = ""
                        replacementDraft = ""
                        caseSensitiveDraft = false
                    }
                } label: {
                    Label("Add Entry", systemImage: "plus.circle.fill")
                        .fontWeight(.semibold)
                        .foregroundStyle(canAdd ? QuillTheme.accent : QuillTheme.tertiaryText)
                }
                .disabled(!canAdd)
            } header: {
                Text("Add Custom Word or Replacement")
            } footer: {
                Text("Separate multiple misheard spellings with commas. Entries apply automatically during voice dictation.")
            }

            Section {
                if dictionary.entries.isEmpty {
                    Text("No custom dictionary entries yet.")
                        .font(.subheadline)
                        .foregroundStyle(QuillTheme.secondaryText)
                } else {
                    ForEach(dictionary.entries) { entry in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.replacement.isEmpty ? entry.heard : entry.replacement)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(entry.enabled ? QuillTheme.text : QuillTheme.tertiaryText)
                                if entry.heard != entry.replacement {
                                    Text("from: \(entry.heard)")
                                        .font(.caption)
                                        .foregroundStyle(QuillTheme.secondaryText)
                                }
                            }
                            Spacer()
                            if entry.caseSensitive {
                                Text("Aa")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(QuillTheme.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(QuillTheme.accentFill, in: Capsule())
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                dictionary.remove(entry)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            } header: {
                Text("Saved Entries (\(dictionary.persistedCount))")
            }
        }
        .scrollContentBackground(.hidden)
        .background(QuillTheme.canvasBackground)
    }
}
