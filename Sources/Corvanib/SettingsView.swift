import AppKit
import SwiftUI
import CorvanibCore
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var updates: UpdateController
    @State private var tab: Int = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-obTab"), args.indices.contains(i + 1), let n = Int(args[i + 1]) { return n }
        #endif
        return 0
    }()

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings(controller: controller)
                .tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general.rawValue)
            ModelsSettings(controller: controller)
                .tabItem { Label("Models", systemImage: "cpu") }.tag(SettingsTab.models.rawValue)
            DictionarySettings(controller: controller, store: controller.dictionary)
                .tabItem { Label("Dictionary", systemImage: "character.book.closed") }.tag(SettingsTab.dictionary.rawValue)
            ModulesSettings(controller: controller)
                .tabItem { Label("Modules", systemImage: "puzzlepiece.extension") }.tag(SettingsTab.modules.rawValue)
            LabsSettings(controller: controller, murderMode: controller.murderMode)
                .tabItem { Label("Labs", systemImage: "flask") }.tag(SettingsTab.labs.rawValue)
            AboutSettings(updates: updates)
                .tabItem { Label("About", systemImage: "info.circle") }.tag(SettingsTab.about.rawValue)
        }
        .tint(.corvanibAccent)
        .frame(width: 640)
        .background(SettingsDockPresenceBridge())
        .onAppear {
            applyRequestedTabIfNeeded()
        }
        .onChange(of: controller.requestedSettingsTab) { _, _ in
            applyRequestedTabIfNeeded()
        }
    }

    private func applyRequestedTabIfNeeded() {
        guard let requested = controller.requestedSettingsTab else { return }
        tab = requested.rawValue
        controller.requestedSettingsTab = nil
    }
}

/// Hooks into the SwiftUI `Settings` NSWindow so Corvanib stays in the Dock while Settings is open
/// (including across close/reopen cycles) and drops back to menu-bar-only once closed.
private struct SettingsDockPresenceBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> ObserverView { ObserverView() }
    func updateNSView(_ nsView: ObserverView, context: Context) {}

    final class ObserverView: NSView {
        private var observers: [NSObjectProtocol] = []
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== observedWindow else { return }
            clearObservers()
            observedWindow = window
            guard let window else { return }
            Task { @MainActor in
                if window.isVisible { DockPresence.retain(.settings) }
            }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { _ in
                Task { @MainActor in DockPresence.retain(.settings) }
            })
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated {
                    DockPresence.release(.settings, closingWindow: window)
                }
            })
        }

        private func clearObservers() {
            for token in observers { NotificationCenter.default.removeObserver(token) }
            observers.removeAll()
        }

        deinit { clearObservers() }
    }
}

// MARK: - Shared pieces

struct SettingLabel: View {
    let title: LocalizedStringKey
    var subtitle: Text?

    init(title: LocalizedStringKey, subtitle: LocalizedStringKey? = nil) {
        self.title = title
        self.subtitle = subtitle.map { Text($0) }
    }

    /// For a value that must not be looked up, such as a folder path.
    init(title: LocalizedStringKey, verbatimSubtitle: String) {
        self.title = title
        self.subtitle = Text(verbatim: verbatimSubtitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let subtitle { subtitle.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

private struct StatusText: View {
    var body: some View {
        Label("Granted", systemImage: "circle.fill")
            .labelStyle(DotLabelStyle())
            .font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.greenText)
    }
}

private struct DotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            Circle().fill(Color.corvanibGreen).frame(width: 7, height: 7)
            configuration.title
        }
    }
}

private func openPane(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
}

// MARK: - General

private struct GeneralSettings: View {
    private enum CaptureTarget { case primary, alternate, paste, pasteRaw, rewrite, murderMode, screenshot, quill }

    @ObservedObject var controller: AppController
    @State private var capturing: CaptureTarget?
    @State private var pasteHint: LocalizedStringKey?
    @State private var pasteRawHint: LocalizedStringKey?
    @State private var launchAtLogin = false

    private func captureBinding(_ target: CaptureTarget) -> Binding<Bool> {
        Binding(
            get: { capturing == target },
            set: { active in
                if active { capturing = target }
                else if capturing == target { capturing = nil }
            }
        )
    }

    private var unavailableMicrophone: Bool {
        controller.preferredInputDeviceUID.map { saved in !controller.inputDevices.contains { $0.uid == saved } } ?? false
    }

    private var modeSubtitle: LocalizedStringKey {
        switch controller.mode {
        case .hold: "Hold the key while you speak, let go to paste."
        case .toggle: "Press once to start, again to stop."
        case .hybrid: "Hold while you speak, or tap once to start and tap again to stop."
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        ShortcutField(controller: controller, capturing: captureBinding(.primary), shortcut: $controller.hotkey)
                        ResetShortcutButton(title: "Reset to fn") {
                            if capturing == .primary { capturing = nil }
                            controller.hotkey = AppController.defaultHotkey
                        }
                    }
                } label: {
                    SettingLabel(title: "Dictation shortcut", subtitle: "Starts and stops dictation.")
                }
                ModifierSideRow(shortcut: $controller.hotkey)
                LabeledContent {
                    HStack(spacing: 8) {
                        ShortcutField(controller: controller, capturing: captureBinding(.alternate), shortcut: $controller.alternateHotkey)
                        ResetShortcutButton(title: "Clear alternative shortcut", symbol: "xmark") {
                            if capturing == .alternate { capturing = nil }
                            controller.alternateHotkey = Shortcut()
                        }
                        .disabled(controller.alternateHotkey.isEmpty)
                    }
                } label: {
                    SettingLabel(title: "Alternative shortcut", subtitle: "Optional. Does the same as the shortcut above.")
                }
                ModifierSideRow(shortcut: $controller.alternateHotkey)
                LabeledContent {
                    Picker("Mode", selection: $controller.mode) {
                        Text("Hold to dictate").tag(DictationMode.hold)
                        Text("Press to toggle").tag(DictationMode.toggle)
                        Text("Hybrid").tag(DictationMode.hybrid)
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                } label: {
                    SettingLabel(title: "Mode", subtitle: modeSubtitle)
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        ShortcutField(controller: controller, capturing: captureBinding(.paste), shortcut: $controller.pasteLast,
                                      validate: ShortcutLabel.isValidPasteShortcut,
                                      onRejected: { pasteHint = "Hold ⌘, ⌥ or ⌃ with another key." })
                        ResetShortcutButton(title: "Reset to ⌥⇧V") {
                            if capturing == .paste { capturing = nil }
                            controller.pasteLast = AppController.defaultPasteLast(keyCode: Int(PasteKeyCode.current()))
                        }
                    }
                } label: {
                    SettingLabel(title: "Paste last dictation", subtitle: pasteHint ?? "Pastes your last dictation again, without recording.")
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        ShortcutField(controller: controller, capturing: captureBinding(.pasteRaw), shortcut: $controller.pasteRawLast,
                                      validate: ShortcutLabel.isValidPasteShortcut,
                                      onRejected: { pasteRawHint = "Hold ⌘, ⌥ or ⌃ with another key." })
                        ResetShortcutButton(title: "Clear paste raw shortcut", symbol: "xmark") {
                            if capturing == .pasteRaw { capturing = nil }
                            controller.pasteRawLast = Shortcut()
                        }
                        .disabled(controller.pasteRawLast.isEmpty)
                    }
                } label: {
                    SettingLabel(title: "Paste raw last dictation", subtitle: pasteRawHint ?? "Optional. Pastes the uncleaned raw transcript of your last dictation.")
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        ShortcutField(controller: controller, capturing: captureBinding(.rewrite), shortcut: $controller.rewriteHotkey)
                        ResetShortcutButton(title: "Clear rewrite shortcut", symbol: "xmark") {
                            if capturing == .rewrite { capturing = nil }
                            controller.rewriteHotkey = Shortcut()
                        }
                        .disabled(controller.rewriteHotkey.isEmpty)
                    }
                } label: {
                    SettingLabel(
                        title: "Voice rewrite",
                        subtitle: !controller.rewriteHotkey.isEmpty && !controller.hasRewriteModel
                            ? "Requires Apple Intelligence or a custom model in Models."
                            : "Optional. Select text, then speak an instruction to rewrite it in place."
                    )
                }
                ModifierSideRow(shortcut: $controller.rewriteHotkey)
                if controller.conspiracyEnabled {
                    LabeledContent {
                        HStack(spacing: 8) {
                            ShortcutField(controller: controller, capturing: captureBinding(.murderMode), shortcut: $controller.murderModeHotkey)
                            ResetShortcutButton(title: "Clear Conspiracy shortcut", symbol: "xmark") {
                                if capturing == .murderMode { capturing = nil }
                                controller.murderModeHotkey = Shortcut()
                            }
                            .disabled(controller.murderModeHotkey.isEmpty)
                        }
                    } label: {
                        SettingLabel(
                            title: "Conspiracy",
                            subtitle: "Optional. Opens or focuses the standalone Conspiracy meeting window."
                        )
                    }
                    ModifierSideRow(shortcut: $controller.murderModeHotkey)
                }
                if controller.talonEnabled {
                    LabeledContent {
                        HStack(spacing: 8) {
                            ShortcutField(controller: controller, capturing: captureBinding(.screenshot), shortcut: $controller.screenshotHotkey)
                            ResetShortcutButton(title: "Clear Talon shortcut", symbol: "xmark") {
                                if capturing == .screenshot { capturing = nil }
                                controller.screenshotHotkey = Shortcut()
                            }
                            .disabled(controller.screenshotHotkey.isEmpty)
                        }
                    } label: {
                        SettingLabel(
                            title: "Talon",
                            subtitle: "Capture & annotate screenshots"
                        )
                    }
                    ModifierSideRow(shortcut: $controller.screenshotHotkey)
                }
                if controller.quillEnabled {
                    LabeledContent {
                        HStack(spacing: 8) {
                            ShortcutField(controller: controller, capturing: captureBinding(.quill), shortcut: $controller.quillHotkey)
                            ResetShortcutButton(title: "Clear Quill shortcut", symbol: "xmark") {
                                if capturing == .quill { capturing = nil }
                                controller.quillHotkey = Shortcut()
                            }
                            .disabled(controller.quillHotkey.isEmpty)
                        }
                    } label: {
                        SettingLabel(
                            title: "Quill",
                            subtitle: "Optional. Opens or focuses the standalone Quill Markdown notes window."
                        )
                    }
                    ModifierSideRow(shortcut: $controller.quillHotkey)
                }
            } header: { Text("Shortcut") } footer: {
                Text("Changes save automatically. Corvanib listens for the shortcut even when it’s in the background.")
            }

            Section {
                LabeledContent {
                    Picker("Microphone", selection: $controller.preferredInputDeviceUID) {
                        Text("System Default").tag(String?.none)
                        ForEach(controller.inputDevices) { device in Text(device.name).tag(String?.some(device.uid)) }
                        if let saved = controller.preferredInputDeviceUID, !controller.inputDevices.contains(where: { $0.uid == saved }) {
                            Text("Unavailable microphone").tag(String?.some(saved))
                        }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                } label: {
                    SettingLabel(title: "Microphone", subtitle: unavailableMicrophone ? "The chosen microphone isn’t connected, so Corvanib uses the system default." : "Pick one to stop a Bluetooth headset switching to phone quality while you dictate.")
                }
                Toggle(isOn: $controller.voiceIsolationEnabled) {
                    SettingLabel(
                        title: "Voice isolation (Whisper mode)",
                        subtitle: "Reduces background noise and boosts quiet speech on supported microphones. Falls back safely on Bluetooth and multi-channel inputs."
                    )
                }
            } header: { Text("Input") }

            Section("Overlay") {
                LabeledContent {
                    Picker("Overlay style", selection: $controller.overlayStyle) {
                        ForEach(OverlayStyle.allCases) { style in
                            Text(verbatim: style.localizedName).tag(style)
                        }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                } label: {
                    SettingLabel(
                        title: "Style",
                        subtitle: {
                            switch controller.overlayStyle {
                            case .notch: "Expands from the top notch of the screen while you dictate."
                            case .compactNotch: "A slim audio visualization that drops straight down underneath the notch."
                            case .floater: "A perched pixel corvid companion you can click to dictate or drag to any edge or corner."
                            case .bottomCapsule: "A compact capsule permanently centered at the bottom of the screen that appears only while you dictate."
                            }
                        }()
                    )
                }
                VStack(alignment: .leading, spacing: 10) {
                    SettingLabel(
                        title: "Companion",
                        subtitle: "Pick any of the 8 UK corvid species for your floating companion and Conspiracy flock."
                    )
                    CorvidCompanionPicker(selection: $controller.corvidSpecies)
                }
                if controller.overlayStyle == .floater {
                    LabeledContent {
                        Picker("Companion size", selection: $controller.floaterSize) {
                            ForEach(FloaterSize.allCases) { option in
                                Text(verbatim: option.localizedName).tag(option)
                            }
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
                    } label: {
                        SettingLabel(
                            title: "Size",
                            subtitle: "Choose how big your perched pixel companion sits on your desktop."
                        )
                    }
                    LabeledContent {
                        Button("Reset to Bottom Center") { controller.resetFloaterPosition() }
                            .controlSize(.small)
                            .disabled(!controller.hasCustomFloaterPosition)
                    } label: {
                        SettingLabel(
                            title: "Position",
                            subtitle: controller.hasCustomFloaterPosition
                                ? "Pinned where you dragged it. Snaps to edges and center when moved."
                                : "Anchored at bottom center above the Dock."
                        )
                    }
                }
                Toggle(isOn: $controller.showLivePreview) {
                    SettingLabel(
                        title: "Live transcript preview",
                        subtitle: "Shows a subtle live preview line in the overlay as phrases finish transcribing."
                    )
                }
            }

            Section("Output") {
                Toggle(isOn: $controller.cleanupEnabled) { SettingLabel(title: "Clean up dictation", subtitle: "Removes filler words and fixes punctuation, on your Mac.") }
                Toggle(isOn: $controller.smartSpacingAndCasing) { SettingLabel(title: "Smart spacing and casing", subtitle: "Matches surrounding text when pasting mid-sentence.") }
                Toggle(isOn: $controller.liveTextStreamingEnabled) {
                    SettingLabel(
                        title: "Live type into focused field (Beta)",
                        subtitle: "Streams words directly into the active text box and visibly fixes them as you speak. Works in native apps, browsers and Electron; terminals and password fields use standard paste."
                    )
                }
                .disabled(controller.outputMode == .copy)
                LabeledContent("After dictating") {
                    Picker("After dictating", selection: $controller.outputMode) {
                        Text("Paste into the active app").tag(OutputMode.paste)
                        Text("Copy to clipboard only").tag(OutputMode.copy)
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                Toggle(isOn: $controller.playSounds) { SettingLabel(title: "Play sounds", subtitle: "A soft tick when Corvanib starts and stops listening.") }
                Toggle(isOn: $controller.muteWhileListening) { SettingLabel(title: "Mute audio while listening", subtitle: "Mutes system sound while you dictate, then restores it.") }
                Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: { value in controller.setLaunchAtLogin(value); launchAtLogin = controller.launchAtLogin }))
            }

            Section {
                LabeledContent {
                    Picker("Remember", selection: $controller.historyLimit) {
                        ForEach(DictationHistory.limits, id: \.self) { limit in
                            if limit == 0 { Text("Off").tag(limit) } else { Text("Last \(limit) dictations").tag(limit) }
                        }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                } label: {
                    SettingLabel(title: "Dictation history", subtitle: "Recent dictations to copy from the menu bar. Kept in memory only, and forgotten when Corvanib quits.")
                }
                Button("Clear History") { controller.clearHistory() }.disabled(controller.history.entries.isEmpty)
            } header: { Text("History") }

            StatsSettingsSection(stats: controller.stats)

            Section("Permissions") {
                PermissionRow(symbol: "mic.fill", colors: [Color(red: 0.24, green: 0.24, blue: 0.29), Color(red: 0.10, green: 0.10, blue: 0.13)], title: "Microphone", subtitle: "Hear what you say.", granted: controller.microphoneGranted) {
                    if controller.microphoneAuthorization == .denied { openPane("Privacy_Microphone") } else { Task { await controller.requestMicrophone() } }
                }
                PermissionRow(symbol: "accessibility", colors: [Color(red: 0.36, green: 0.62, blue: 1), Color(red: 0.2, green: 0.4, blue: 0.95)], title: "Accessibility", subtitle: "Paste text into other apps.", granted: controller.accessibilityGranted) {
                    controller.requestAccessibility(); openPane("Privacy_Accessibility")
                }
                PermissionRow(symbol: "keyboard", colors: [Color(red: 0.62, green: 0.48, blue: 1), Color(red: 0.45, green: 0.3, blue: 0.9)], title: "Input Monitoring", subtitle: "Notice when you hold the \(shortcutName) key.", granted: controller.inputMonitoringGranted) {
                    controller.requestInputMonitoring(); openPane("Privacy_ListenEvent")
                }
                if controller.conspiracyEnabled {
                    SystemAudioPermissionRow(murderMode: controller.murderMode)
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 640)
        .onAppear {
            launchAtLogin = controller.launchAtLogin
            controller.refreshPermissions()
            controller.refreshInputDevices()
            // The permissions section is live, so poll at the fast rate while this tab is visible.
            controller.setPermissionPolling(active: true)
        }
        .onDisappear { controller.setPermissionPolling(active: false) }
        .onChange(of: capturing) { _, target in
            if target == .paste { pasteHint = nil }
            if target == .pasteRaw { pasteRawHint = nil }
        }
        .onChange(of: controller.pasteLast) { _, _ in pasteHint = nil }
        .onChange(of: controller.pasteRawLast) { _, _ in pasteRawHint = nil }
        .onChange(of: controller.conspiracyEnabled) { _, enabled in
            if !enabled && capturing == .murderMode { capturing = nil }
        }
        .onChange(of: controller.talonEnabled) { _, enabled in
            if !enabled && capturing == .screenshot { capturing = nil }
        }
        .onChange(of: controller.quillEnabled) { _, enabled in
            if !enabled && capturing == .quill { capturing = nil }
        }
    }

    private var shortcutName: String { ShortcutLabel.name(of: controller.hotkey) }
}

/// Left, right or either, for a shortcut that is a single ⌘, ⌥, ⌃ or ⇧ key. Sits under its shortcut and takes no
/// space for any other kind.
private struct ModifierSideRow: View {
    @Binding var shortcut: Shortcut

    var body: some View {
        if let lone = shortcut.loneModifier {
            LabeledContent {
                Picker("Key", selection: Binding(get: { lone.side }, set: { shortcut = shortcut.with(side: $0) })) {
                    Text("Either").tag(ModifierSide.either)
                    Text("Left").tag(ModifierSide.left)
                    Text("Right").tag(ModifierSide.right)
                }.labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
            } label: {
                Label("Which key", systemImage: "arrow.turn.down.right")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.leading, 12)
            }
        }
    }
}

/// Keycaps that turn into a recorder on click; Esc cancels without changing the shortcut.
private struct ShortcutField: View {
    let controller: AppController
    @Binding var capturing: Bool
    @Binding var shortcut: Shortcut
    /// Rejects a capture without changing the shortcut, so the user can try again.
    var validate: ((Shortcut) -> Bool)?
    var onRejected: (() -> Void)?
    /// What is held while recording, so the keycaps build up as the chord does.
    @State private var held: Shortcut?

    var body: some View {
        Button { capturing.toggle() } label: {
            HStack(spacing: 8) {
                if capturing, held == nil { Text("Press a key…").foregroundStyle(Color.corvanibAccent) }
                else {
                    ForEach(Array(ShortcutLabel.parts(for: capturing ? held ?? shortcut : shortcut).enumerated()), id: \.offset) { _, part in
                        HStack(spacing: 4) {
                            Text(part.label).font(.system(size: 12, weight: .semibold))
                            if let symbol = part.symbol { Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary).accessibilityHidden(true) }
                        }
                        .padding(.horizontal, 7).frame(height: 22)
                        .background(.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    if !capturing { Text("Click to record").font(.system(size: 12)).foregroundStyle(.tertiary) }
                }
            }
            .padding(.horizontal, 6).frame(height: 28)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(capturing ? Color.corvanibAccent : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(capturing ? "Recording shortcut, press a key" : "Record shortcut")
        .accessibilityValue(ShortcutLabel.name(of: shortcut))
        .help(capturing ? "Press the key or combination you want. Esc cancels." : "Click, then press the key or combination you want.")
        .background(KeyRecorder(controller: controller, capturing: $capturing, shortcut: $shortcut, validate: validate, onRejected: onRejected, onProgress: { held = $0 }))
    }
}

private struct ResetShortcutButton: View {
    let title: LocalizedStringKey
    var symbol = "arrow.counterclockwise"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
        }
        .buttonStyle(.bordered).buttonBorderShape(.circle).controlSize(.small)
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct PermissionRow: View {
    let symbol: String
    let colors: [Color]
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            if granted { StatusText() }
            else { PrimaryButton(title: "Grant…", action: action).controlSize(.small).scaleEffect(0.86) }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct SystemAudioPermissionRow: View {
    @ObservedObject var murderMode: MurderModeController

    var body: some View {
        PermissionRow(
            symbol: "speaker.wave.2.fill",
            colors: [Color(red: 0.16, green: 0.62, blue: 0.46), Color(red: 0.09, green: 0.43, blue: 0.32)],
            title: "System Audio",
            subtitle: "Capture remote voices in Conspiracy (no screen recording).",
            granted: murderMode.systemAudioGranted
        ) {
            if murderMode.systemAudioDenied {
                murderMode.openSystemAudioSettings()
            } else {
                murderMode.requestSystemAudioAccess()
            }
        }
    }
}

// MARK: - Modules

private struct ModulesSettings: View {
    @ObservedObject var controller: AppController

    private var talonFontSizeOptions: [CGFloat] {
        let presets: [CGFloat] = [12, 14, 15, 16, 20, 24, 32]
        let current = controller.talonDefaultFontSize.rounded()
        if presets.contains(current) { return presets }
        return (presets + [current]).sorted()
    }

    var body: some View {
        Form {
            Section {
                ModuleToggleRow(
                    title: "Talon",
                    subtitle: "Capture and annotate screenshots with voice callouts.",
                    isOn: $controller.talonEnabled
                ) {
                    PixelTalonIcon(size: 30)
                }
                .accessibilityIdentifier("module-toggle-talon")
            } header: {
                Text("Modules")
            } footer: {
                Text("Optional modules are off by default. Enable the ones you want to show them in the menu bar and turn on their shortcuts. Turning a module off keeps your saved files on disk.")
            }

            if controller.talonEnabled {
                Section("Talon") {
                    LabeledContent("Default font") {
                        Picker("Default font", selection: $controller.talonDefaultFont) {
                            ForEach(AnnotationFont.allCases) { font in
                                Text(font.displayName)
                                    .font(Font(font.makeCTFont(size: 13)))
                                    .tag(font)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                    }
                    LabeledContent("Default font size") {
                        Picker(
                            "Default font size",
                            selection: Binding(
                                get: { controller.talonDefaultFontSize.rounded() },
                                set: { controller.talonDefaultFontSize = $0 }
                            )
                        ) {
                            ForEach(talonFontSizeOptions, id: \.self) { size in
                                Text("\(Int(size)) pt").tag(size)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                    }
                    LabeledContent {
                        HStack(spacing: 6) {
                            Button("Choose…") { controller.chooseScreenshotSaveDirectory() }
                                .controlSize(.small)
                            if controller.isCustomScreenshotSaveDirectory {
                                Button("Reset") { controller.resetScreenshotSaveDirectory() }
                                    .controlSize(.small)
                            }
                        }
                    } label: {
                        SettingLabel(
                            title: "Save folder",
                            verbatimSubtitle: controller.screenshotSaveDirectory.path.abbreviatingHome
                        )
                    }
                    LabeledContent {
                        if controller.screenRecordingGranted {
                            StatusText()
                        } else {
                            Button("Open System Settings") { controller.requestScreenRecordingPermission() }
                                .controlSize(.small)
                        }
                    } label: {
                        SettingLabel(
                            title: "Screen Recording",
                            subtitle: controller.screenRecordingGranted
                                ? "Allowed to capture regions, windows, and displays."
                                : "Required for Talon. Allow Corvanib in Privacy & Security › Screen & System Audio Recording."
                        )
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 640)
        .onAppear {
            controller.refreshPermissions()
            controller.setPermissionPolling(active: true)
        }
        .onDisappear {
            controller.setPermissionPolling(active: false)
        }
    }
}

// MARK: - Labs

private struct LabsSettings: View {
    @ObservedObject var controller: AppController
    @ObservedObject var murderMode: MurderModeController
    @State private var expandGitSyncRepository = false

    var body: some View {
        ScrollViewReader { scrollProxy in
            Form {
                Section {
                    ModuleToggleRow(
                        title: "Conspiracy",
                        subtitle: murderMode.isRecording
                            ? "Stop your active meeting recording before disabling Conspiracy."
                            : "On-device meeting transcription with speaker separation.",
                        isOn: $controller.conspiracyEnabled,
                        disabled: murderMode.isRecording
                    ) {
                        Image("MurderModeIcon")
                            .resizable()
                            .interpolation(.none)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 30, height: 30)
                            .accessibilityHidden(true)
                    }
                    .accessibilityIdentifier("module-toggle-conspiracy")

                    ModuleToggleRow(
                        title: "Quill",
                        subtitle: "Voice-ready Markdown notes workspace.",
                        isOn: $controller.quillEnabled
                    ) {
                        PixelQuillIcon(size: 30)
                    }
                    .accessibilityIdentifier("module-toggle-quill")
                } header: {
                    Text("Labs")
                } footer: {
                    Text("Experimental modules are off by default. Enable the ones you want to show them in the menu bar and turn on their shortcuts. Turning a module off keeps your saved files on disk.")
                }

                MCPSettingsSection(controller: controller)

                SyncSettingsSections(
                    gitSync: controller.gitSync,
                    conspiracyEnabled: controller.conspiracyEnabled,
                    quillEnabled: controller.quillEnabled,
                    expandRepository: expandGitSyncRepository
                )
            }
            .formStyle(.grouped)
            .frame(height: 640)
            .onAppear {
                consumeGitSyncFocusIfNeeded(using: scrollProxy)
            }
            .onChange(of: controller.requestedGitSyncFocus) { _, _ in
                consumeGitSyncFocusIfNeeded(using: scrollProxy)
            }
        }
    }

    private func consumeGitSyncFocusIfNeeded(using scrollProxy: ScrollViewProxy) {
        guard controller.requestedGitSyncFocus else { return }
        expandGitSyncRepository = true
        controller.requestedGitSyncFocus = false
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.2)) {
                scrollProxy.scrollTo("labs-git-sync", anchor: .top)
            }
        }
    }
}

private struct ModuleToggleRow<Icon: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @Binding var isOn: Bool
    var disabled: Bool = false
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(alignment: .center, spacing: 12) {
                icon()
                SettingLabel(title: title, subtitle: subtitle)
            }
        }
        .disabled(disabled)
    }
}

private struct MCPSettingsSection: View {
    @ObservedObject var controller: AppController
    @State private var statuses: [String: MCPInstallStatus] = [:]
    @State private var detectedIDs: Set<String> = []
    @State private var copiedConfig = false
    @State private var installError: String?

    private var installer: MCPInstaller {
        MCPInstaller(
            serverCommand: controller.bundledMCPServerURL.path,
            serverArgs: controller.mcpServerArgs
        )
    }

    private var indexSummary: String {
        let stats = controller.contextIndexStats
        return "\(stats.dictationCount) dictations · \(stats.meetingCount) meetings · \(stats.noteCount) notes · \(stats.captureCount) captures"
    }

    var body: some View {
        Section {
            Toggle(isOn: configBinding(\.enabled)) {
                SettingLabel(
                    title: "Connect to AI Agents (MCP)",
                    subtitle: "Keeps your data 100% local on-device via SQLite and stdio MCP."
                )
            }
            .accessibilityIdentifier("mcp-enable-toggle")

            if controller.mcpConfig.enabled {
                privacyScopeRows
                connectedAgentsRows
                localIndexRow
            }
        } header: {
            Text("AI Agents (MCP)")
                .accessibilityIdentifier("mcp-settings-header")
        }
        .onAppear {
            if controller.mcpConfig.enabled {
                refreshStatuses()
                controller.refreshContextIndexStats()
            }
        }
        .onChange(of: controller.mcpConfig.enabled) { _, enabled in
            if enabled {
                refreshStatuses()
                controller.refreshContextIndexStats()
            }
        }
    }

    @ViewBuilder
    private var privacyScopeRows: some View {
        Text("Privacy scope")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

        Toggle("Dictations", isOn: configBinding(\.allowDictations))
        if !controller.dictationLogEnabled {
            HStack(spacing: 8) {
                Text("Dictation Log is off — turn it on in Dictionary to index future dictations.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Open Dictionary") {
                    controller.requestedSettingsTab = .dictionary
                }
                .controlSize(.small)
            }
            .padding(.leading, 18)
        }

        Toggle("Meetings", isOn: configBinding(\.allowMeetings))
        Toggle("Talon captures", isOn: configBinding(\.allowTalonCaptures))
        Toggle("Quill notes", isOn: configBinding(\.allowQuillNotes))
        Toggle("Allow agents to create Quill notes", isOn: configBinding(\.allowQuillWrites))
            .disabled(!controller.mcpConfig.allowQuillNotes)
            .padding(.leading, 18)
    }

    @ViewBuilder
    private var connectedAgentsRows: some View {
        Text("Connected agents")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

        if !controller.isMCPServerBinaryPresent {
            Label("The bundled MCP server binary was not found. Rebuild Corvanib to connect agents.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(OB.amberText)
                .font(.caption)
        }

        ForEach(MCPClientTarget.all) { target in
            let status = statuses[target.id] ?? .notInstalled
            let detected = detectedIDs.contains(target.id)
            LabeledContent {
                targetControls(for: target, status: status)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: target.name)
                        if detected {
                            Text("Detected")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(OB.accentText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.corvanibAccent.opacity(0.14), in: .capsule)
                        }
                    }
                    Text(verbatim: target.displayPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        HStack(spacing: 8) {
            Button {
                copyConfigJSON()
            } label: {
                if copiedConfig {
                    Label("Copied", systemImage: "checkmark")
                } else {
                    Text("Copy Config JSON")
                }
            }
            .controlSize(.small)
            Spacer()
        }

        if let error = installError {
            Label {
                Text(verbatim: error)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .foregroundStyle(OB.amberText)
            .font(.caption)
        }
    }

    private var localIndexRow: some View {
        LabeledContent {
            HStack(spacing: 6) {
                Button("Rebuild Index") { controller.rebuildContextIndex() }
                    .controlSize(.small)
                Button("Show in Finder") { controller.revealContextIndexInFinder() }
                    .controlSize(.small)
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("Local index")
                Text(verbatim: indexSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    @ViewBuilder
    private func targetControls(for target: MCPClientTarget, status: MCPInstallStatus) -> some View {
        let canConnect = controller.isMCPServerBinaryPresent
        switch status {
        case .notInstalled:
            Button("Connect") { install(to: target) }
                .controlSize(.small)
                .disabled(!canConnect)
        case .installedOutdated:
            HStack(spacing: 6) {
                Button("Update") { install(to: target) }
                    .controlSize(.small)
                    .disabled(!canConnect)
                Menu {
                    Button("Reconnect") { install(to: target) }
                        .disabled(!canConnect)
                    Button("Disconnect", role: .destructive) { uninstall(from: target) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More options for \(target.name)")
            }
        case .installedUpToDate:
            HStack(spacing: 6) {
                Label("Connected", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(OB.greenText)
                Menu {
                    Button("Reconnect") { install(to: target) }
                        .disabled(!canConnect)
                    Button("Disconnect", role: .destructive) { uninstall(from: target) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More options for \(target.name)")
            }
        }
    }

    private func configBinding(_ keyPath: WritableKeyPath<MCPPrivacyConfig, Bool>) -> Binding<Bool> {
        Binding(
            get: { controller.mcpConfig[keyPath: keyPath] },
            set: { value in
                var updated = controller.mcpConfig
                updated[keyPath: keyPath] = value
                controller.updateMCPConfig(updated)
            }
        )
    }

    private func refreshStatuses() {
        let current = installer
        Task {
            let (next, detected) = await Task.detached(priority: .utility) { () -> ([String: MCPInstallStatus], Set<String>) in
                var next: [String: MCPInstallStatus] = [:]
                var detected = Set<String>()
                for target in MCPClientTarget.all {
                    next[target.id] = current.status(for: target)
                    if target.isHostInstalled(home: current.homeDirectory) {
                        detected.insert(target.id)
                    }
                }
                return (next, detected)
            }.value
            statuses = next
            detectedIDs = detected
        }
    }

    private func install(to target: MCPClientTarget) {
        installError = nil
        do {
            try installer.install(to: target)
            refreshStatuses()
        } catch {
            installError = error.localizedDescription
        }
    }

    private func uninstall(from target: MCPClientTarget) {
        installError = nil
        do {
            try installer.uninstall(from: target)
            refreshStatuses()
        } catch {
            installError = error.localizedDescription
        }
    }

    private func copyConfigJSON() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(installer.configSnippetJSON(), forType: .string)
        copiedConfig = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedConfig = false
        }
    }
}

// MARK: - Models

private struct ModelsSettings: View {
    @ObservedObject var controller: AppController
    @State private var confirm: Removal?
    @State private var selectedTaggerSize: CleanupTaggerSize
    @State private var selected17BQuant: CleanupQuantization
    @State private var showArchivedModels: Bool
    #if DEBUG
    @State private var editingCustom = ProcessInfo.processInfo.arguments.contains("-obCustomSheet")
    #else
    @State private var editingCustom = false
    #endif

    init(controller: AppController) {
        self.controller = controller
        let initialTaggerSize: CleanupTaggerSize = controller.cleanupModel.taggerSize
            ?? (CleanupModel.corvanibTagger32M.isInstalled && !CleanupModel.corvanibTagger68M.isInstalled ? .m32 : .m68)
        _selectedTaggerSize = State(initialValue: initialTaggerSize)
        let initialQuant: CleanupQuantization = controller.cleanupModel.quantization
            ?? (CleanupModel.corvanibClean1_7BQ4.isInstalled && !CleanupModel.corvanibClean1_7B.isInstalled ? .q4 : .q8)
        _selected17BQuant = State(initialValue: initialQuant)
        _showArchivedModels = State(initialValue: controller.cleanupModel.isArchived)
    }

    private enum Removal: Identifiable {
        case speech(SpeechModel), cleanup(CleanupModel)
        var id: String { switch self { case .speech(let m): m.rawValue; case .cleanup(let m): m.rawValue } }
    }

    private var shownTaggerModel: CleanupModel {
        if controller.isPreparing, case .cleanup(let target) = controller.prepareTarget, target.isTagger { return target }
        return selectedTaggerSize.model
    }

    private var shown17BModel: CleanupModel {
        if controller.isPreparing, case .cleanup(let target) = controller.prepareTarget, target.is1_7B { return target }
        return selected17BQuant.model
    }

    private var showDiarizationSection: Bool {
        controller.conspiracyEnabled
            || controller.murderMode.isPreparingDiarizer
            || DiarizationModel.allCases.contains(where: { controller.isDiarizationModelInstalled($0) })
    }

    var body: some View {
        let _ = controller.storageRevision
        Form {
            Section("Speech recognition") {
                ForEach(SpeechModel.allCases) { model in
                    let active = model == controller.speechModel
                    let preparing = controller.isPreparing && controller.prepareTarget == .speech(model)
                    let installed = controller.isSpeechModelInstalled(model)
                    let bytes = controller.speechModelInstalledBytes(model)
                    ModelLine(
                        symbol: "waveform", tint: speechTint(for: model),
                        title: model.displayName,
                        detail: [model.detail, sizeText(installed: installed, bytes: bytes, approximate: model.approximateBytes), active && installed ? inUse : nil].compactMap { $0 }.joined(separator: " · "),
                        state: state(installed: installed, active: active),
                        busy: preparing, locked: controller.isPreparing,
                        progress: preparing ? controller.prepareFraction : nil,
                        note: preparing ? controller.localizedPrepareDescription : nil,
                        cancel: preparing ? { controller.cancelPreparing() } : nil,
                        primary: { Task { await controller.selectSpeechModel(model) } },
                        remove: { confirm = .speech(model) })
                    if active && model.supportsTranscriptModes {
                        LabeledContent {
                            Picker("Transcript mode", selection: $controller.speechTranscriptMode) {
                                ForEach(SpeechTranscriptMode.allCases) { mode in
                                    Text(verbatim: mode.localizedLabel).tag(mode)
                                }
                            }
                            .labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label("Transcript mode", systemImage: "arrow.turn.down.right")
                                    .font(.callout).foregroundStyle(.secondary)
                                Group {
                                    if controller.speechTranscriptMode == .verbatim {
                                        Text("Verbatim keeps filler words and repetitions as spoken. Works best alongside Corvanib Clean-up.")
                                    } else {
                                        Text("Clean drops filler words and repetitions directly during transcription, across all 14 languages.")
                                    }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, 20)
                            }
                            .padding(.leading, 12)
                        }
                    }
                    if active && model.supportsLanguageSelection {
                        LabeledContent {
                            Picker("Language", selection: $controller.speechLanguage) {
                                Text(verbatim: SpeechLanguage.auto.localizedName).tag(SpeechLanguage.auto)
                                Divider()
                                ForEach(SpeechLanguage.allCases.filter { $0 != .auto }) { language in
                                    Text(verbatim: language.localizedName).tag(language)
                                }
                            }
                            .labelsHidden().pickerStyle(.menu).fixedSize().controlSize(.small)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label("Language", systemImage: "arrow.turn.down.right")
                                    .font(.callout).foregroundStyle(.secondary)
                                Text("Detects the language automatically, or pick one of the 14 supported languages.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.leading, 20)
                            }
                            .padding(.leading, 12)
                        }
                    }
                }
            }
            Section("Clean-up") {
                cleanupRow(for: shownTaggerModel)
                LabeledContent {
                    Picker("Size", selection: $selectedTaggerSize) {
                        Text(verbatim: "68M").tag(CleanupTaggerSize.m68)
                        Text(verbatim: "32M").tag(CleanupTaggerSize.m32)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
                    .disabled(controller.isPreparing)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Size", systemImage: "arrow.turn.down.right")
                            .font(.callout).foregroundStyle(.secondary)
                        Group {
                            if selectedTaggerSize == .m68 {
                                Text("Better accuracy on complex self-corrections. Still tiny and nearly instant.")
                            } else {
                                Text("Half the size and even faster, with a small trade-off on complex passages.")
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                    }
                    .padding(.leading, 12)
                }
                cleanupRow(for: shown17BModel)
                LabeledContent {
                    Picker("Version", selection: $selected17BQuant) {
                        Text(verbatim: "Q8").tag(CleanupQuantization.q8)
                        Text(verbatim: "Q4").tag(CleanupQuantization.q4)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
                    .disabled(controller.isPreparing)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Version", systemImage: "arrow.turn.down.right")
                            .font(.callout).foregroundStyle(.secondary)
                        Group {
                            if selected17BQuant == .q8 {
                                Text("Full precision for the best accuracy. Choose Q4 on Macs with less memory.")
                            } else {
                                Text("Uses less memory and runs slightly faster, with a small drop in accuracy.")
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                    }
                    .padding(.leading, 12)
                }
                customRow
                DisclosureGroup(isExpanded: $showArchivedModels) {
                    ForEach(CleanupModel.archived) { model in
                        cleanupRow(for: model)
                    }
                } label: {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { showArchivedModels.toggle() }
                    } label: {
                        Text("Archived models")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                LanguageRoutingSettingsRows(controller: controller)
            }
            if showDiarizationSection {
                DiarizationModelsSection(controller: controller, murderMode: controller.murderMode)
            }
            Section("Storage") {
                LabeledContent {
                    Picker("Unload from memory when idle", selection: $controller.idleUnload) {
                        ForEach(IdleUnloadTimeout.allCases) { timeout in
                            switch timeout {
                            case .never: Text("Never").tag(timeout)
                            case .fifteenMinutes: Text("After 15 minutes").tag(timeout)
                            case .thirtyMinutes: Text("After 30 minutes").tag(timeout)
                            case .oneHour: Text("After 1 hour").tag(timeout)
                            }
                        }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                } label: {
                    SettingLabel(title: "Unload from memory when idle", subtitle: "Frees RAM while you aren’t dictating. The models reload on your next dictation, which then starts a few seconds later.")
                }
                LabeledContent {
                    Button("Show in Finder") { reveal(ModelStorage.speechFolder) }.controlSize(.small)
                } label: { SettingLabel(title: "Speech models", verbatimSubtitle: ModelStorage.speechFolder.path.abbreviatingHome) }
                LabeledContent {
                    Button("Show in Finder") { reveal(ModelStorage.tidyFolder) }.controlSize(.small)
                } label: { SettingLabel(title: "Clean-up model", verbatimSubtitle: ModelStorage.tidyFolder.path.abbreviatingHome) }
                if controller.conspiracyEnabled {
                    MeetingsFolderStorageRow(murderMode: controller.murderMode)
                }
                LabeledContent("Space used") { Text(ByteCountFormatter.string(fromByteCount: controller.modelStorageSnapshot.totalBytesUsed, countStyle: .file)).foregroundStyle(.secondary).monospacedDigit() }
            }
            if let error = controller.modelErrorMessage, !controller.isPreparing {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(OB.amberText).font(.callout) }
            }
        }
        .formStyle(.grouped)
        .frame(height: 620)
        .onAppear {
            controller.refreshModelStorageSnapshot()
        }
        .onChange(of: controller.murderMode.diarizerStorageRevision) { _, _ in
            controller.refreshModelStorageSnapshot()
        }
        .onChange(of: controller.cleanupModel) { _, model in
            if let size = model.taggerSize { selectedTaggerSize = size }
            if let quant = model.quantization { selected17BQuant = quant }
            if model.isArchived { showArchivedModels = true }
        }
        .sheet(isPresented: $editingCustom) { CustomCleanupSheet(controller: controller, existing: controller.customCleanup) }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                let item = confirm; confirm = nil
                Task { switch item { case .speech(let m): await controller.removeSpeechModel(m); case .cleanup(let m): await controller.removeCleanupModel(m); case nil: break } }
            }
        } message: { Text("You can download it again at any time. Dictation won’t work until the models are back.") }
    }

    private func cleanupRow(for model: CleanupModel) -> some View {
        let active = model == controller.cleanupModel
        let preparing = controller.isPreparing && controller.prepareTarget == .cleanup(model)
        let installed = controller.isCleanupModelInstalled(model)
        let bytes = controller.cleanupModelInstalledBytes(model)
        return ModelLine(
            symbol: "sparkles", tint: cleanupTint(for: model),
            title: model.displayName,
            detail: [model.detail, sizeText(installed: installed, bytes: bytes, approximate: model.approximateBytes), active && installed ? inUse : nil].compactMap { $0 }.joined(separator: " · "),
            state: state(installed: installed, active: active),
            busy: preparing, locked: controller.isPreparing,
            progress: preparing ? controller.prepareFraction : nil,
            note: preparing ? controller.localizedPrepareDescription : nil,
            cancel: preparing ? { controller.cancelPreparing() } : nil,
            primary: { Task { await controller.selectCleanupModel(model) } },
            remove: { confirm = .cleanup(model) })
    }

    @ViewBuilder private var customRow: some View {
        let model = CleanupModel.custom
        if controller.customCleanup != nil {
            let active = model == controller.cleanupModel
            let preparing = controller.isPreparing && controller.prepareTarget == .cleanup(model)
            let installed = controller.isCleanupModelInstalled(model)
            let bytes = controller.cleanupModelInstalledBytes(model)
            ModelLine(
                symbol: "slider.horizontal.3", tint: .orange,
                title: model.displayName,
                detail: [model.detail, sizeText(installed: installed, bytes: bytes, approximate: model.approximateBytes), active && installed ? inUse : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                state: state(installed: installed, active: active),
                busy: preparing, locked: controller.isPreparing,
                progress: preparing ? controller.prepareFraction : nil,
                note: preparing ? controller.localizedPrepareDescription : nil,
                cancel: preparing ? { controller.cancelPreparing() } : nil,
                primary: { Task { await controller.selectCleanupModel(model) } },
                remove: { confirm = .cleanup(model) },
                edit: { editingCustom = true })
        } else {
            LabeledContent {
                Button("Choose…") { editingCustom = true }.controlSize(.small).disabled(controller.isPreparing)
            } label: {
                SettingLabel(title: "Custom model", subtitle: "Run any GGUF model from Hugging Face with your own prompt, for example one that covers more languages.")
            }
        }
    }

    private var confirmTitle: Text {
        switch confirm {
        case .speech(let m): Text("Remove \(m.displayName)?")
        case .cleanup(let m): Text("Remove \(m.displayName)?")
        case nil: Text(verbatim: "")
        }
    }

    /// The badge on the row of the model dictation currently uses.
    private var inUse: String { String(localized: "In use", comment: "Badge on the model row that dictation is currently using.") }

    private func speechTint(for model: SpeechModel) -> Color {
        switch model {
        case .parakeetV3: Color(red: 0.22, green: 0.22, blue: 0.27)
        case .parakeetV2, .parakeetUltra: .gray
        case .cohereTranscribe2Nano, .cohereTranscribe2: Color(red: 0.26, green: 0.35, blue: 0.33)
        }
    }

    private func cleanupTint(for model: CleanupModel) -> Color {
        switch model {
        case .corvanibTagger68M, .corvanibTagger32M: Color(red: 0.22, green: 0.22, blue: 0.27)
        case .corvanibClean1_7B, .corvanibClean1_7BQ4: Color(red: 0.34, green: 0.33, blue: 0.44)
        case .corvanibCleanV2, .corvanibClean: .gray
        case .custom: Color(red: 0.56, green: 0.45, blue: 0.30)
        }
    }

    private func state(installed: Bool, active: Bool) -> ModelLine.State { installed ? (active ? .ready : .installed) : .missing }

    private func sizeText(installed: Bool, bytes: Int64, approximate: Int64) -> String {
        let value = installed && bytes > 0 ? bytes : approximate
        guard value > 0 else { return "" }
        return (installed ? "" : "~") + ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func reveal(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

private extension String {
    var abbreviatingHome: String { (self as NSString).abbreviatingWithTildeInPath }
}

private struct DiarizationModelsSection: View {
    @ObservedObject var controller: AppController
    @ObservedObject var murderMode: MurderModeController
    @State private var pendingRemoval: DiarizationModel?

    private var inUse: String {
        String(localized: "In use", comment: "Badge on the model row that dictation is currently using.")
    }

    var body: some View {
        Section("Speaker Diarization (Conspiracy)") {
            ForEach(DiarizationModel.allCases) { model in
                let active = model == murderMode.diarizationModel
                let preparing = murderMode.isPreparingDiarizer && murderMode.preparingDiarizerModel == model
                let installed = controller.isDiarizationModelInstalled(model)
                let installedBytes = controller.diarizationModelInstalledBytes(model)
                let sizeValue = installed && installedBytes > 0 ? installedBytes : model.approximateBytes
                let sizeText = (installed ? "" : "~") + ByteCountFormatter.string(fromByteCount: sizeValue, countStyle: .file)
                ModelLine(
                    symbol: "person.2.wave.2.fill",
                    tint: diarizerTint(for: model),
                    title: model.displayName,
                    detail: [model.detail, sizeText, active && installed ? inUse : nil].compactMap { $0 }.joined(separator: " · "),
                    state: installed ? (active ? .ready : .installed) : .missing,
                    busy: preparing,
                    locked: murderMode.isPreparingDiarizer,
                    progress: preparing ? murderMode.diarizerDownloadProgress : nil,
                    note: preparing ? String(localized: "Downloading \(model.shortName)", comment: "Progress note while downloading a Nemotron 3 diarization model.") : nil,
                    cancel: preparing ? { murderMode.cancelDiarizerDownload() } : nil,
                    primary: { murderMode.selectDiarizationModel(model) },
                    remove: { pendingRemoval = model }
                )
            }
            if let error = murderMode.diarizerErrorMessage, !murderMode.isPreparingDiarizer {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(OB.amberText)
                    .font(.callout)
            }
        }
        .confirmationDialog(
            pendingRemoval.map { Text("Remove \($0.displayName)?") } ?? Text(verbatim: ""),
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let model = pendingRemoval {
                    murderMode.removeDiarizationModel(model)
                }
                pendingRemoval = nil
            }
        } message: {
            Text("You can download it again at any time. Conspiracy needs a diarization model to separate remote speakers.")
        }
    }

    private func diarizerTint(for model: DiarizationModel) -> Color {
        switch model {
        case .nemotron3Fast32: Color(red: 0.16, green: 0.45, blue: 0.36)
        case .nemotron3Fast128: Color(red: 0.24, green: 0.36, blue: 0.50)
        case .nemotron3Compact128: Color(red: 0.36, green: 0.34, blue: 0.44)
        }
    }
}

private struct MeetingsFolderStorageRow: View {
    @ObservedObject var murderMode: MurderModeController

    var body: some View {
        LabeledContent {
            Button("Show in Finder") { murderMode.revealMeetingsFolder() }.controlSize(.small)
        } label: {
            SettingLabel(title: "Meetings folder", verbatimSubtitle: murderMode.abbreviatedFolderPath)
        }
    }
}

private struct ModelLine: View {
    enum State { case ready, installed, missing }
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let state: State
    let busy: Bool
    /// Disables the buttons without showing progress, for rows other than the one being prepared.
    var locked = false
    let progress: Double?
    /// Shown under the row while it is being prepared.
    var note: String?
    /// Shown on the busy row so a long download can be stopped.
    var cancel: (() -> Void)?
    let primary: () -> Void
    let remove: () -> Void
    var edit: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(LinearGradient(colors: [tint, tint.opacity(0.7)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if busy {
                    if state != .ready || progress != nil {
                        ProgressView(value: progress).progressViewStyle(.linear).tint(.corvanibAccent).frame(maxWidth: 220)
                            .padding(.top, 2)
                    }
                    if let note { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if let cancel, busy { Button("Cancel", action: cancel).controlSize(.small) }
            if let edit { Button("Edit…", action: edit).controlSize(.small).disabled(busy || locked) }
            switch state {
            case .ready:
                StatusPill(kind: .ready)
                Button("Remove", action: remove).controlSize(.small).disabled(busy || locked)
            case .installed:
                Button("Use", action: primary).controlSize(.small).disabled(busy || locked)
                Button("Remove", action: remove).controlSize(.small).disabled(busy || locked)
            case .missing:
                PrimaryButton(title: "Download", enabled: !(busy || locked), action: primary).scaleEffect(0.86)
            }
        }
    }
}

// MARK: - Dictionary

private struct DictionarySettings: View {
    private struct SnippetSheetTarget: Identifiable {
        let id = UUID()
        let entry: DictionaryEntry?
    }

    @ObservedObject var controller: AppController
    @ObservedObject var store: DictionaryStore
    @State private var search = ""
    @State private var filter: DictionaryEntryFilter = .all
    @State private var selection: UUID?
    @State private var snippetSheet: SnippetSheetTarget?
    @State private var confirmClearLog = false
    @State private var confirmTurnOffLog = false
    @State private var turnOffLogEntryCount = 0
    @State private var checkingTurnOffLog = false
    @FocusState private var focused: UUID?

    private var filtered: [DictionaryEntry] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return store.entries.filter { entry in
            guard filter.matches(entry) else { return false }
            return q.isEmpty || entry.heard.lowercased().contains(q) || entry.replacement.lowercased().contains(q)
        }
    }

    private var wordCount: Int { store.entries.filter { !$0.isSnippet }.count }
    private var snippetCount: Int { store.entries.filter(\.isSnippet).count }
    private var showLogDetails: Bool {
        controller.dictationLogEnabled || controller.dictationLogEntryCount > 0 || controller.dictationLogByteCount > 0
    }

    private var dictationLogSummary: String {
        let count = controller.dictationLogEntryCount
        let entryWord = count == 1
            ? String(localized: "1 entry", comment: "Dictation log summary when exactly one entry is stored.")
            : String(localized: "\(count) entries", comment: "Dictation log summary showing the number of stored entries.")
        guard controller.dictationLogByteCount > 0 else { return entryWord }
        let size = ByteCountFormatter.string(fromByteCount: controller.dictationLogByteCount, countStyle: .file)
        return "\(entryWord) · \(size)"
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    if let error = store.persistenceError { persistenceBanner(error) }
                    HStack(alignment: .top) {
                        Text("Fix names and jargon Corvanib mishears, or expand spoken triggers into snippets.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.tertiary).accessibilityHidden(true)
                            TextField("", text: $search, prompt: Text("Search"))
                                .labelsHidden()
                                .multilineTextAlignment(.leading)
                                .textFieldStyle(.plain)
                                .accessibilityLabel("Search dictionary")
                        }
                        .padding(.horizontal, 10).frame(width: 180, height: 26)
                        .background(.primary.opacity(0.06), in: .capsule)
                    }
                    DictionaryFilterBar(filter: $filter) { openNewSnippet() }
                    VStack(spacing: 0) {
                        if store.entries.isEmpty { emptyState } else { table }
                        Divider().opacity(0.5)
                        toolbar
                    }
                    .frame(height: 250)
                    .onDeleteCommand { if focused == nil { removeSelected() } }
                    .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(OB.cardStroke, lineWidth: 1))
                    FuzzyMatchingToggleRow(isOn: $controller.fuzzyDictionaryMatching)
                    Text("Separate multiple heard variations with commas. Snippets support multi-line text and {{date}}, {{time}}, {{datetime}}, {{weekday}} tokens. Use ••• to import or export CSV/JSON.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
            }

            Section("Dictation Log") {
                Toggle("Log dictations", isOn: dictationLogToggleBinding)
                if showLogDetails {
                    LabeledContent("Retention") {
                        Picker("Retention", selection: $controller.dictationLogRetention) {
                            Text("7 days").tag(DictationLogRetention.sevenDays)
                            Text("30 days").tag(DictationLogRetention.thirtyDays)
                            Text("90 days").tag(DictationLogRetention.ninetyDays)
                            Text("Forever").tag(DictationLogRetention.forever)
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                    LabeledContent {
                        HStack(spacing: 6) {
                            Button("Reveal") { controller.revealDictationLogInFinder() }
                                .controlSize(.small)
                            Button("Clear", role: .destructive) {
                                if controller.dictationLogEntryCount > 0 {
                                    confirmClearLog = true
                                } else {
                                    controller.clearDictationLog()
                                }
                            }
                            .controlSize(.small)
                            .disabled(controller.dictationLogEntryCount == 0 && controller.dictationLogByteCount == 0)
                        }
                    } label: {
                        SettingLabel(
                            title: "Log file",
                            verbatimSubtitle: "\(dictationLogSummary) · \(controller.dictationLogStore.fileURL.path.abbreviatingHome)"
                        )
                    }
                }
            }

            AgentSkillInstallerSection()
        }
        .formStyle(.grouped)
        .frame(height: 640)
        .onAppear {
            controller.refreshDictationLogStats()
        }
        .confirmationDialog("Clear dictation log?", isPresented: $confirmClearLog, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { controller.clearDictationLog() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes \(controller.dictationLogEntryCount) logged dictation entries from this Mac.")
        }
        .alert("Clear existing dictation log?", isPresented: $confirmTurnOffLog) {
            Button("Turn Off & Clear", role: .destructive) {
                controller.dictationLogEnabled = false
                controller.clearDictationLog()
            }
            Button("Turn Off & Keep") {
                controller.dictationLogEnabled = false
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if turnOffLogEntryCount == 1 {
                Text("You have 1 logged dictation. Clear the log file while turning logging off?")
            } else {
                Text("You have \(turnOffLogEntryCount) logged dictations. Clear the log file while turning logging off?")
            }
        }
        .sheet(item: $snippetSheet) { target in
            SnippetEditorSheet(existing: target.entry) { saved in
                if target.entry != nil {
                    store.update(saved)
                    store.flush()
                } else {
                    store.add(saved)
                }
                selection = saved.id
            }
        }
    }

    /// A dictionary that could not be read or written stays visible until the next successful save.
    private func persistenceBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(OB.amberText).accessibilityHidden(true)
            Text(message).font(.callout).foregroundStyle(OB.amberText).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.corvanibAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.corvanibAmber.opacity(0.25), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(filter == .snippets ? "Snippet" : "Word / Snippet").frame(width: 170, alignment: .leading)
                Color.clear.frame(width: 16)
                Text(filter == .snippets ? "Trigger" : "Heard as").frame(maxWidth: .infinity, alignment: .leading)
                Text("Match case").frame(width: 82)
                Text("On").frame(width: 36)
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).frame(height: 28)
            Divider().opacity(0.5)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filtered) { entry in
                        if entry.isSnippet {
                            DictionarySnippetRow(
                                entry: entry,
                                selected: selection == entry.id,
                                heard: bind(entry, \.heard),
                                caseSensitive: bind(entry, \.caseSensitive),
                                enabled: bind(entry, \.enabled),
                                focused: $focused,
                                onSelect: { selection = entry.id },
                                onEdit: { snippetSheet = SnippetSheetTarget(entry: entry) }
                            )
                            .onChange(of: focused) { _, id in if id == entry.id { selection = entry.id } }
                        } else {
                            row(entry)
                        }
                    }
                    if filtered.isEmpty { Text("No matches").font(.callout).foregroundStyle(.tertiary).padding(24) }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func row(_ entry: DictionaryEntry) -> some View {
        let selected = selection == entry.id
        let labelWord = !entry.replacement.isEmpty ? entry.replacement : entry.heard
        let name = labelWord.isEmpty ? String(localized: "this word", comment: "Stands in for a dictionary entry's word in accessibility labels when the field is empty.") : labelWord
        return HStack(spacing: 8) {
            TextField("", text: bind(entry, \.replacement), prompt: Text("word"))
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .focused($focused, equals: entry.id)
                .frame(width: 170, alignment: .leading)
                .accessibilityLabel("Word")
            Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 16).accessibilityHidden(true)
            TextField("", text: bind(entry, \.heard), prompt: Text("variation 1, variation 2"))
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .focused($focused, equals: entry.id)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Heard as")
            Toggle(isOn: bind(entry, \.caseSensitive)) { EmptyView() }.toggleStyle(.checkbox).labelsHidden().frame(width: 82)
                .accessibilityLabel("Match case for \(name)")
            Toggle(isOn: bind(entry, \.enabled)) { EmptyView() }.toggleStyle(.checkbox).labelsHidden().frame(width: 36)
                .accessibilityLabel("Enabled for \(name)")
        }
        .padding(.horizontal, 14).frame(height: 30)
        .background(selected ? Color.corvanibAccent.opacity(0.18) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { selection = entry.id }
        .opacity(entry.enabled ? 1 : 0.6)
        // Clicking into a field never reaches the row's tap gesture, so focus has to select the row too.
        .onChange(of: focused) { _, id in if id == entry.id { selection = entry.id } }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "character.book.closed").font(.system(size: 22)).foregroundStyle(Color.corvanibAccent)
                .frame(width: 56, height: 56).background(Color.corvanibAccent.opacity(0.16), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityHidden(true)
            Text("No words yet").font(.system(size: 15, weight: .semibold))
            Text("Add names, brands and jargon that come out wrong,\nand Corvanib will swap them in every time.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack(spacing: 8) {
                example("Jerome Duncan", "jerome dunkin, jerome duncan"); example("GPUI", "g p u i, gee pee you eye")
            }.padding(.top, 2)
            HStack(spacing: 8) {
                PrimaryButton(title: "Add Word", symbol: "plus") { addWord() }.scaleEffect(0.9)
                Button("Add Snippet…") { openNewSnippet() }.buttonStyle(GlassCapsuleStyle(small: true))
                Button("Import…") { importList() }.buttonStyle(GlassCapsuleStyle(small: true))
            }.padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private func example(_ word: String, _ variations: String) -> some View {
        HStack(spacing: 5) {
            Text(word).font(.system(size: 11.5, weight: .semibold))
            Image(systemName: "arrow.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            Text(variations).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8).frame(height: 24).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            Button { if filter == .snippets { openNewSnippet() } else { addWord() } } label: { Image(systemName: "plus").frame(width: 28, height: 24).contentShape(Rectangle()) }
                .accessibilityLabel(filter == .snippets ? "Add snippet" : "Add word").help(filter == .snippets ? "Add snippet" : "Add word")
            Button { removeSelected() } label: { Image(systemName: "minus").frame(width: 28, height: 24).contentShape(Rectangle()) }
                .accessibilityLabel("Remove selected entry").help("Remove selected entry").disabled(selection == nil)
            Menu {
                Button("Add Word") { addWord() }
                Button("Add Snippet…") { openNewSnippet() }
                Divider()
                Button("Import…") { importList() }
                Button("Export…") { exportList() }.disabled(store.entries.isEmpty)
            } label: { Image(systemName: "ellipsis").frame(width: 28, height: 24).contentShape(Rectangle()) }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More actions").help("More actions")
            Spacer()
            Text(snippetCount > 0 ? "\(wordCount) words · \(snippetCount) snippets" : "\(wordCount) words")
                .font(.caption).foregroundStyle(.tertiary).monospacedDigit()
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .padding(.horizontal, 10).frame(height: 30)
    }

    // MARK: Actions

    private var dictationLogToggleBinding: Binding<Bool> {
        Binding(
            get: { controller.dictationLogEnabled },
            set: { newValue in
                if newValue {
                    controller.dictationLogEnabled = true
                    controller.refreshDictationLogStats()
                    return
                }
                guard controller.dictationLogEnabled, !checkingTurnOffLog else { return }
                checkingTurnOffLog = true
                let store = controller.dictationLogStore
                Task { @MainActor in
                    let stats = await Task.detached(priority: .userInitiated) {
                        store.stats()
                    }.value
                    checkingTurnOffLog = false
                    controller.refreshDictationLogStats()
                    guard controller.dictationLogEnabled else { return }
                    if stats.entryCount > 0 {
                        turnOffLogEntryCount = stats.entryCount
                        confirmTurnOffLog = true
                    } else {
                        controller.dictationLogEnabled = false
                    }
                }
            }
        )
    }

    private func bind<T>(_ entry: DictionaryEntry, _ keyPath: WritableKeyPath<DictionaryEntry, T>) -> Binding<T> {
        Binding(
            get: { store.entries.first(where: { $0.id == entry.id })?[keyPath: keyPath] ?? entry[keyPath: keyPath] },
            set: { value in
                guard var current = store.entries.first(where: { $0.id == entry.id }) else { return }
                current[keyPath: keyPath] = value
                store.update(current)
            })
    }

    private func addWord() {
        search = ""
        if filter == .snippets { filter = .all }
        let entry = DictionaryEntry(heard: "", replacement: "")
        store.add(entry)
        selection = entry.id
        DispatchQueue.main.async { focused = entry.id }
    }

    private func openNewSnippet() {
        search = ""
        if filter == .words { filter = .all }
        snippetSheet = SnippetSheetTarget(entry: nil)
    }

    private func removeSelected() {
        guard let id = selection else { return }
        store.remove(id: id)
        selection = nil
    }

    private func importList() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if url.pathExtension.lowercased() == "json" {
                guard let replacing = askReplaceOrMerge() else { return }
                report(try store.importJSON(from: url, replacing: replacing))
            } else {
                report(try store.importCSV(from: url))
            }
        } catch { NSAlert(error: error).runModal() }
    }

    /// Merge (the default), Replace or Cancel; nil when the user cancels.
    private func askReplaceOrMerge() -> Bool? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Replace your dictionary or merge?", comment: "Title of the alert shown when importing a JSON dictionary.")
        alert.informativeText = String(localized: "Merging keeps the words you already have and updates any that match. Replacing removes them first.", comment: "Explanation in the alert shown when importing a JSON dictionary.")
        alert.addButton(withTitle: String(localized: "Merge", comment: "Button that imports a dictionary without removing the existing words."))
        alert.addButton(withTitle: String(localized: "Replace", comment: "Button that replaces the whole dictionary with the imported one."))
        alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that abandons the import."))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return false
        case .alertSecondButtonReturn: return true
        default: return nil
        }
    }

    private func report(_ applied: Int) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Imported \(applied) words.", comment: "Alert after importing a dictionary. The placeholder is how many words were imported.")
        alert.informativeText = String(localized: "Your dictionary now has \(store.persistedCount) words.", comment: "Alert after importing a dictionary. The placeholder is how many words the dictionary holds now.")
        alert.addButton(withTitle: String(localized: "OK", comment: "Button that dismisses an alert."))
        alert.runModal()
    }

    private func exportList() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Corvanib Dictionary.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try store.exportCSV(to: url) } catch { NSAlert(error: error).runModal() }
    }
}

private struct AgentSkillInstallerSection: View {
    @State private var statuses: [String: SkillInstallStatus] = [:]
    @State private var detectedIDs: Set<String> = []
    @State private var copiedSkill = false
    @State private var customInstallNotice: String?
    @State private var installError: String?

    private static let sharedInstaller = SkillInstaller(skillContent: CorvanibDictionarySkill.loadMarkdown(from: .main))
    private var installer: SkillInstaller { Self.sharedInstaller }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                Text("Install the corvanib-dictionary skill for your coding agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(SkillTarget.all) { target in
                let status = statuses[target.id] ?? .notInstalled
                let detected = detectedIDs.contains(target.id)
                LabeledContent {
                    targetControls(for: target, status: status)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: displayName(for: target))
                            if detected {
                                Text("Detected")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(OB.accentText)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.corvanibAccent.opacity(0.14), in: .capsule)
                            }
                        }
                        Text(verbatim: target.displayPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                Button("Install to Folder…") { installToCustomFolder() }
                    .controlSize(.small)
                Button {
                    copySkillMarkdown()
                } label: {
                    if copiedSkill {
                        Label("Copied", systemImage: "checkmark")
                    } else {
                        Text("Copy Skill")
                    }
                }
                .controlSize(.small)
                Spacer()
                if let notice = customInstallNotice {
                    Text(verbatim: notice)
                        .font(.caption)
                        .foregroundStyle(OB.greenText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if let error = installError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(OB.amberText)
                    .font(.caption)
            }
        } header: {
            Text("Dictionary Skill")
        }
        .onAppear { refreshStatuses() }
    }

    @ViewBuilder
    private func targetControls(for target: SkillTarget, status: SkillInstallStatus) -> some View {
        switch status {
        case .notInstalled:
            Button("Install") { install(to: target) }
                .controlSize(.small)
        case .installedOutdated:
            HStack(spacing: 6) {
                Button("Update") { install(to: target) }
                    .controlSize(.small)
                Menu {
                    Button("Uninstall", role: .destructive) { uninstall(from: target) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More options for \(displayName(for: target))")
            }
        case .installedUpToDate:
            HStack(spacing: 6) {
                Label("Installed", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(OB.greenText)
                Menu {
                    Button("Reinstall") { install(to: target) }
                    Button("Uninstall", role: .destructive) { uninstall(from: target) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Manage skill for \(displayName(for: target))")
            }
        }
    }

    private func displayName(for target: SkillTarget) -> String {
        target == .agents
            ? String(localized: "Shared Agents (~/.agents)", comment: "Display name for the shared ~/.agents/skills installation target.")
            : target.name
    }

    private func refreshStatuses() {
        let current = installer
        Task {
            let (next, detected) = await Task.detached(priority: .utility) { () -> ([String: SkillInstallStatus], Set<String>) in
                var next: [String: SkillInstallStatus] = [:]
                var detected = Set<String>()
                for target in SkillTarget.all {
                    next[target.id] = current.status(for: target)
                    if target.isHostInstalled(home: current.homeDirectory) {
                        detected.insert(target.id)
                    }
                }
                return (next, detected)
            }.value
            statuses = next
            detectedIDs = detected
        }
    }

    private func install(to target: SkillTarget) {
        installError = nil
        do {
            try installer.install(to: target)
            refreshStatuses()
        } catch {
            installError = error.localizedDescription
        }
    }

    private func uninstall(from target: SkillTarget) {
        installError = nil
        do {
            try installer.uninstall(from: target)
            refreshStatuses()
        } catch {
            installError = error.localizedDescription
        }
    }

    private func installToCustomFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Install", comment: "Confirm button in folder picker for installing the Corvanib agent skill.")
        panel.message = String(localized: "Choose a skills folder. Corvanib will create corvanib-dictionary/SKILL.md inside it.", comment: "Explanation in folder picker when installing the Corvanib agent skill to a custom folder.")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        installError = nil
        do {
            let installedURL = try installer.install(toCustomDirectory: folder)
            customInstallNotice = String(
                localized: "Installed to \(installedURL.deletingLastPathComponent().path.abbreviatingHome)",
                comment: "Brief confirmation after installing the agent skill to a custom folder."
            )
            refreshStatuses()
        } catch {
            installError = error.localizedDescription
        }
    }

    private func copySkillMarkdown() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(installer.skillContent, forType: .string)
        copiedSkill = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedSkill = false
        }
    }
}

// MARK: - About

private struct AboutSettings: View {
    @ObservedObject var updates: UpdateController
    @State private var showAcknowledgements = false
    private var version: String {
        let info = Bundle.main.infoDictionary
        return String(localized: "Version \(info?["CFBundleShortVersionString"] as? String ?? "0.1.0") (\(info?["CFBundleVersion"] as? String ?? "1"))", comment: "Version line in About: the marketing version, then the build number in brackets.")
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 6) {
                    AppIconView().frame(width: 96, height: 96)
                    Text("Corvanib").font(.system(size: 22, weight: .bold))
                    HStack(spacing: 5) {
                        Text(version).foregroundStyle(.secondary)
                        if updates.isRunningExperimentalBuild {
                            Text(verbatim: "·").foregroundStyle(.tertiary)
                            Text("Experimental").fontWeight(.medium).foregroundStyle(OB.amberText)
                        }
                    }
                    .font(.callout)
                    Text("Private dictation for your Mac. Nothing leaves your machine.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 2)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            Section("Updates") {
                Toggle("Check for updates automatically", isOn: Binding(get: { updates.automaticallyChecks }, set: { updates.automaticallyChecks = $0 }))
                LabeledContent {
                    Picker("Update channel", selection: $updates.channel) {
                        Text("Stable").tag(UpdateChannel.stable)
                        Text("Experimental").tag(UpdateChannel.experimental)
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                } label: {
                    SettingLabel(
                        title: "Update channel",
                        subtitle: {
                            if updates.channel == .experimental {
                                return "Gets early test builds that may have bugs. Switch back to Stable at any time to revert."
                            }
                            if updates.isRunningExperimentalBuild {
                                return "Gets tested releases. You’re running an experimental build; revert below or check for updates to return to Stable."
                            }
                            return "Gets tested releases. Switch to Experimental to try early builds."
                        }()
                    )
                }
                if updates.isRunningExperimentalBuild && updates.channel == .stable {
                    if updates.isReverting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(updates.revertStatus ?? String(localized: "Reverting to Stable…", comment: "Fallback progress label while reverting from an experimental build to stable."))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } else if let release = updates.availableStableRevert {
                        LabeledContent {
                            Button("Revert to \(release.shortVersion)…") { updates.promptStableRevert(release) }
                                .controlSize(.small)
                        } label: {
                            SettingLabel(
                                title: "Return to Stable",
                                subtitle: "Downloads and verifies Corvanib \(release.shortVersion), then relaunches."
                            )
                        }
                    }
                    if let error = updates.revertError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(OB.amberText)
                            .font(.callout)
                    }
                }
                LabeledContent("Last checked", value: updates.lastChecked.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? String(localized: "Never", comment: "Shown as the last update check time when Corvanib has never checked."))
                Button("Check for Updates…") { updates.check() }.disabled(!updates.canCheck || updates.isCheckingRevert || updates.isReverting)
            }
            Section("Diagnostics") {
                LabeledContent {
                    Button("Export…") { Diagnostics.export() }
                } label: {
                    SettingLabel(title: "Diagnostic log", subtitle: "Export local app events and crash summaries to help diagnose a problem. You choose whether to share the file.")
                }
                LabeledContent {
                    Button("Show in Finder") { Diagnostics.revealLog() }
                } label: { Text("Log file") }
            }
            Section("Built with") {
                LabeledContent { LinkButton(title: "Licence", url: "https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3") } label: {
                    SettingLabel(title: "Parakeet TDT 0.6B v3", subtitle: "Speech recognition by NVIDIA · CC BY 4.0")
                }
                LabeledContent { LinkButton(title: "Licence", url: "https://huggingface.co/moondream/parakeet-ultra") } label: {
                    SettingLabel(title: "Parakeet Ultra", subtitle: "Post-trained v3 by moondream · CC BY 4.0")
                }
                LabeledContent { LinkButton(title: "Licence", url: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0") } label: {
                    SettingLabel(title: "Cohere Transcribe 2.0", subtitle: "Speech recognition by Cohere Labs (2.0 and Nano) · Apache 2.0")
                }
                LabeledContent { LinkButton(title: "Licence", url: CleanupModel.corvanibTagger68M.licenceURL.absoluteString) } label: {
                    SettingLabel(title: "Corvanib Clean Tagger", subtitle: "Fast on-device clean-up by Bonus Objective, based on Ettin · Apache 2.0")
                }
                LabeledContent { LinkButton(title: "Licence", url: CleanupModel.corvanibClean1_7B.licenceURL.absoluteString) } label: {
                    SettingLabel(title: "Corvanib Clean 1.7B", subtitle: "Clean-up model by Bonus Objective, based on LFM3")
                }
                LabeledContent { LinkButton(title: "Licence", url: CleanupModel.corvanibCleanV2.licenceURL.absoluteString) } label: {
                    SettingLabel(title: "Corvanib Clean 350M", subtitle: "Earlier clean-up model by Bonus Objective, based on LFM2.5")
                }
                LabeledContent {
                    Button { showAcknowledgements = true } label: { HStack(spacing: 3) { Text("View"); Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true) } }
                        .buttonStyle(.plain).foregroundStyle(Color.corvanibAccent)
                } label: { Text("Acknowledgements") }
            }
        }
        .formStyle(.grouped)
        .frame(height: 700)
        .onAppear {
            if updates.isRunningExperimentalBuild && updates.channel == .stable {
                Task { await updates.refreshStableRevert() }
            }
        }
        .sheet(isPresented: $showAcknowledgements) { AcknowledgementsView() }
    }
}

private struct LinkButton: View {
    let title: LocalizedStringKey
    let url: String
    var body: some View {
        Button { if let url = URL(string: url) { NSWorkspace.shared.open(url) } } label: {
            HStack(spacing: 3) { Text(title); Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true) }
        }
        .buttonStyle(.plain).foregroundStyle(Color.corvanibAccent)
        .accessibilityHint("Opens in your browser")
    }
}

private struct AcknowledgementsView: View {
    @Environment(\.dismiss) private var dismiss
    /// Name, description, link. The names are product names and stay as they are.
    private let items: [(String, LocalizedStringKey, String)] = [
        ("FluidAudio", "Core ML speech recognition runtime for Apple silicon · Apache 2.0", "https://github.com/FluidInference/FluidAudio"),
        ("Parakeet TDT 0.6B", "NVIDIA speech recognition models · CC BY 4.0", "https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3"),
        ("Cohere Transcribe 2.0", "Cohere Labs speech recognition models (2.0 and Nano) · Apache 2.0", "https://huggingface.co/CohereLabs/cohere-transcribe-2.0"),
        ("llama.cpp", "On-device inference for the clean-up model · MIT", "https://github.com/ggml-org/llama.cpp"),
        ("Sparkle", "Software updates · MIT", "https://github.com/sparkle-project/Sparkle"),
        ("Corvanib Clean Tagger", "Bonus Objective clean-up tagger (68M and 32M), fine-tuned from Ettin · Apache 2.0", "https://huggingface.co/bonusobjective/corvanib-clean-tagger"),
        ("Corvanib Clean 1.7B", "Bonus Objective clean-up model, fine-tuned from Liquid AI LFM3-1.7B · LFM Open License v1.0", "https://huggingface.co/bonusobjective/corvanib-clean-1.7b"),
        ("Corvanib Clean 350M", "Earlier Bonus Objective clean-up model, fine-tuned from Liquid AI LFM2.5-350M · LFM Open License v1.0", "https://huggingface.co/bonusobjective/corvanib-clean-350m-v2"),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Acknowledgements").font(.title3.weight(.semibold))
            ForEach(items, id: \.0) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text(item.0).font(.system(size: 13.5, weight: .semibold)); Spacer(); LinkButton(title: "Open", url: item.2) }
                    Text(item.1).font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(24).frame(width: 440)
    }
}
