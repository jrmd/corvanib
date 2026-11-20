import AppKit
import AVFoundation
import MurmurCore
import SwiftUI

enum SetupStep: Int, CaseIterable {
    case welcome, microphone, accessibility, inputMonitoring, shortcut, models, practice
}

/// Debug-only overrides so every drawn state can be reached without changing real permissions:
/// `-obStep 2 -obState needed|waiting|granted -obModels none|downloading|ready -obPractice listening|result`
private struct DebugPreview {
    static let args = ProcessInfo.processInfo.arguments
    static func value(_ key: String) -> String? {
        #if DEBUG
        guard let i = args.firstIndex(of: key), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
        #else
        return nil
        #endif
    }
    static var step: Int? { value("-obStep").flatMap(Int.init) }
    static var state: String? { value("-obState") }
    static var models: String? { value("-obModels") }
    static var practice: String? { value("-obPractice") }
}

struct OnboardingView: View {
    @ObservedObject var controller: AppController
    let onFinish: () -> Void
    @Environment(\.openSettings) private var openSettings

    @State private var step: SetupStep
    @State private var accessibilityRequested = false
    @State private var inputRequested = false
    @State private var capturing = false
    @State private var held: Shortcut?
    @State private var downloadStart: Date?
    /// When the clean-up model's own download started, so its row can show the same ETA as the speech row.
    @State private var cleanupStart: Date?

    init(controller: AppController, onFinish: @escaping () -> Void) {
        self.controller = controller
        self.onFinish = onFinish
        let saved = UserDefaults.standard.object(forKey: "onboardingStep") as? Int
        let start = DebugPreview.step ?? (UserDefaults.standard.bool(forKey: "onboardingFinished") ? nil : saved) ?? Self.firstIncomplete(controller).rawValue
        _step = State(initialValue: SetupStep(rawValue: start) ?? .welcome)
    }

    private static func firstIncomplete(_ c: AppController) -> SetupStep {
        if !c.microphoneGranted { return .microphone }
        if !c.accessibilityGranted { return .accessibility }
        if !c.inputMonitoringGranted { return .inputMonitoring }
        if !c.modelsReady { return .models }
        return .welcome
    }

    // MARK: Derived state (with debug overrides)

    private func permission(_ real: Bool) -> PermissionState {
        switch DebugPreview.state {
        case "needed": .needed
        case "waiting": .waiting
        case "granted": .granted
        default: real ? .granted : .needed
        }
    }
    private var mic: PermissionState { micDenied ? .denied : permission(controller.microphoneGranted) }
    private var micDenied: Bool { DebugPreview.state == nil && controller.microphoneAuthorization == .denied }
    private var accessibility: PermissionState { let s = permission(controller.accessibilityGranted); return s == .needed && accessibilityRequested ? .waiting : s }
    private var inputMonitoring: PermissionState { let s = permission(controller.inputMonitoringGranted); return s == .needed && inputRequested ? .waiting : s }
    private var needsRelaunch: Bool { DebugPreview.state == "granted" ? true : controller.inputNeedsRelaunch }

    private enum ModelsPhase { case notDownloaded, downloading, ready, failed }
    private var modelsPhase: ModelsPhase {
        switch DebugPreview.models {
        case "none": return .notDownloaded
        case "downloading": return .downloading
        case "ready": return .ready
        default: break
        }
        if controller.modelsReady { return .ready }
        if controller.isPreparing { return .downloading }
        if controller.errorMessage != nil { return .failed }
        return .notDownloaded
    }
    /// True while the phase description names the clean-up model, i.e. its download is the active one.
    private var cleanupActive: Bool {
        modelsPhase == .downloading && controller.prepareDescription.contains(controller.cleanupModel.shortName)
    }

    // MARK: Body

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                switch step {
                case .welcome: welcome
                case .microphone: microphoneStep
                case .accessibility: accessibilityStep
                case .inputMonitoring: inputMonitoringStep
                case .shortcut: shortcutStep
                case .models: modelsStep
                case .practice:
                    if controller.modelsReady || DebugPreview.practice != nil { practiceStep } else { modelsSkippedStep }
                }
            }
            .id(step)
            .transition(.opacity.combined(with: .offset(y: 6)))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            footer
        }
        .frame(width: 760, height: 560)
        .background {
            ZStack {
                RadialGradient(colors: [Color.murmurCoralDeep.opacity(0.22), .clear], center: .topLeading, startRadius: 0, endRadius: 460)
                RadialGradient(colors: [Color(red: 0.42, green: 0.27, blue: 0.78).opacity(0.20), .clear], center: .bottomTrailing, startRadius: 0, endRadius: 420)
            }
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
        .tint(.murmurCoral)
        .onChange(of: step) { _, value in
            UserDefaults.standard.set(value.rawValue, forKey: "onboardingStep")
            if value == .microphone { controller.openMicrophoneMeter() } else { controller.stopMicrophoneMeter() }
        }
        .onChange(of: controller.isPreparing) { _, preparing in downloadStart = preparing ? Date() : nil }
        .onChange(of: controller.showOnboarding) { _, shown in
            if shown, step == .microphone { controller.openMicrophoneMeter() }
            else if !shown { controller.stopMicrophoneMeter() }
        }
        .onChange(of: cleanupActive) { _, active in cleanupStart = active ? (cleanupStart ?? Date()) : nil }
        .onAppear {
            if step == .microphone { controller.openMicrophoneMeter() }
            UserDefaults.standard.set(step.rawValue, forKey: "onboardingStep")
        }
        .onDisappear { controller.stopMicrophoneMeter() }
    }

    private func go(_ target: SetupStep) { withAnimation(.easeInOut(duration: 0.25)) { step = target } }
    private func next() { if let n = SetupStep(rawValue: step.rawValue + 1) { go(n) } }

    // MARK: Footer

    private var footer: some View {
        ZStack {
            Stepper(current: step.rawValue, count: SetupStep.allCases.count)
            HStack {
                if step != .welcome {
                    Button("Back") { if let p = SetupStep(rawValue: step.rawValue - 1) { go(p) } }
                        .buttonStyle(GlassCapsuleStyle())
                }
                Spacer()
                if step == .models, modelsPhase == .notDownloaded || modelsPhase == .failed {
                    Button("Skip for now") { controller.skipModels(); go(.practice) }
                        .buttonStyle(GlassCapsuleStyle(small: true))
                }
                primaryButton
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 76)
    }

    @ViewBuilder private var primaryButton: some View {
        switch step {
        case .welcome:
            PrimaryButton(title: "Get started") { next() }
        case .microphone:
            switch mic {
            case .granted: PrimaryButton(title: "Continue") { next() }
            case .denied: PrimaryButton(title: "Open System Settings", symbol: "gearshape") { openPrivacyPane("Privacy_Microphone") }
            default: PrimaryButton(title: "Allow Microphone", symbol: "mic") { Task { await controller.requestMicrophone() } }
            }
        case .accessibility:
            if accessibility == .granted { PrimaryButton(title: "Continue") { next() } }
            else {
                PrimaryButton(title: "Open System Settings", symbol: "gearshape") {
                    accessibilityRequested = true
                    controller.requestAccessibility()
                    openPrivacyPane("Privacy_Accessibility")
                }
            }
        case .inputMonitoring:
            if inputMonitoring == .granted { PrimaryButton(title: "Continue") { next() } }
            else {
                PrimaryButton(title: "Open System Settings", symbol: "gearshape") {
                    inputRequested = true
                    controller.requestInputMonitoring()
                    openPrivacyPane("Privacy_ListenEvent")
                }
            }
        case .shortcut:
            PrimaryButton(title: "Continue") { next() }
        case .models:
            switch modelsPhase {
            case .ready: PrimaryButton(title: "Continue") { next() }
            case .downloading: PrimaryButton(title: "Continue", enabled: false) {}
            case .failed: PrimaryButton(title: "Retry", symbol: "arrow.clockwise") { Task { await controller.prepare() } }
            case .notDownloaded: PrimaryButton(title: "Download models", symbol: "arrow.down.circle") { Task { await controller.prepare() } }
            }
        case .practice:
            PrimaryButton(title: "Finish") {
                controller.finishOnboarding()
                UserDefaults.standard.set(0, forKey: "onboardingStep")
                onFinish()
            }
        }
    }

    // MARK: 1 Welcome

    private var welcome: some View {
        VStack(spacing: 0) {
            AppIconView().frame(width: 104, height: 104)
                .background {
                    Circle().fill(RadialGradient(colors: [.murmurCoral.opacity(0.55), .clear], center: .center, startRadius: 0, endRadius: 78))
                        .frame(width: 170, height: 170).blur(radius: 10)
                }
                .padding(.top, 58)
            Text("Welcome to Murmur").font(.system(size: 32, weight: .bold)).tracking(-0.8).foregroundStyle(OB.text).padding(.top, 8)
            Text("Speak naturally. Murmur transcribes and tidies up your words, then types them into whatever app you’re using.")
                .font(.system(size: 15)).foregroundStyle(OB.secondary).multilineTextAlignment(.center).lineSpacing(3)
                .frame(maxWidth: 520).padding(.top, 10)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    featureCard("lock.shield", "Private by design", "Speech recognition and clean-up run entirely on this Mac.")
                    featureCard("macwindow", "Works in every app", "Hold your shortcut, speak, let go. The text lands where you’re typing.")
                    featureCard("wifi.slash", "Works offline", "After a one-time model download, no internet needed.")
                }
            }
            .padding(.top, 22).padding(.horizontal, 56)
            Text("Setup takes about two minutes: three permissions, a shortcut and two local models.")
                .font(.system(size: 12.5)).foregroundStyle(OB.tertiary).padding(.top, 22)
        }
    }

    private func featureCard(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            IconChip(symbol: symbol, size: 32).padding(.bottom, 7)
            Text(title).font(.system(size: 14, weight: .semibold)).tracking(-0.1).foregroundStyle(OB.text)
            Text(detail).font(.system(size: 12.5)).foregroundStyle(OB.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(16).frame(maxWidth: .infinity, minHeight: 145, alignment: .topLeading)
        .obCard()
    }

    // MARK: 2 Microphone

    private var microphoneStep: some View {
        content {
            StepHeader(symbol: "mic", eyebrow: "Step 2 of 7 · Permissions", title: "Microphone", pill: mic.pill)
            Lead("Murmur needs your microphone to hear you while you dictate. It only listens while you hold your dictation shortcut.")
            if mic == .granted {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        IconChip(symbol: "mic")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(controller.inputDeviceName).font(.system(size: 14, weight: .semibold)).foregroundStyle(OB.text)
                            Text("Say something to check the level.").font(.system(size: 12.5)).foregroundStyle(OB.secondary)
                        }
                        Spacer()
                        LevelBars(level: DebugPreview.state == "granted" ? 0.55 : controller.microphoneLevel, count: 14)
                    }
                    .padding(14).obCard()
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 16)).foregroundStyle(Color.murmurGreen).frame(width: 34).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Microphone access granted").font(.system(size: 14, weight: .semibold)).foregroundStyle(OB.text)
                            Text("You can change this any time in System Settings › Privacy & Security › Microphone.").font(.system(size: 12.5)).foregroundStyle(OB.secondary)
                        }
                        Spacer()
                    }
                    .padding(14).obCard()
                }
            } else {
                HStack(alignment: .top, spacing: 28) {
                    VStack(alignment: .leading, spacing: 14) {
                        NumberedStep(number: 1, mark: .current, text: Text("Click \(Text("Allow Microphone").bold()) below."))
                        NumberedStep(number: 2, mark: .future, text: Text("macOS shows a prompt. Choose \(Text("Allow").bold())."))
                        NumberedStep(number: 3, mark: .future, text: Text("That’s it. Murmur asks once and remembers."))
                        if micDenied {
                            Text("Microphone access was denied. Turn Murmur on in System Settings › Privacy & Security › Microphone.")
                                .font(.system(size: 12.5)).foregroundStyle(OB.amberText).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    permissionPromptIllustration
                }
            }
        }
    }

    private var permissionPromptIllustration: some View {
        VStack(spacing: 8) {
            AppIconView().frame(width: 34, height: 34)
            Text("“Murmur” would like to access the microphone.").font(.system(size: 13, weight: .semibold)).foregroundStyle(OB.text).multilineTextAlignment(.center)
            Text("Murmur listens only while you hold your dictation shortcut.").font(.system(size: 11)).foregroundStyle(OB.secondary).multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Text("Don’t Allow").font(.system(size: 12, weight: .medium)).foregroundStyle(OB.text).frame(maxWidth: .infinity).frame(height: 26)
                    .background(OB.text.opacity(0.08), in: .capsule)
                Text("Allow").font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.text).frame(maxWidth: .infinity).frame(height: 26)
                    .background(OB.text.opacity(0.10), in: .capsule)
                    .overlay(Capsule().strokeBorder(Color.murmurCoral, lineWidth: 1.5))
            }
            .padding(.top, 4)
        }
        .padding(16).frame(width: 232)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    // MARK: 3 Accessibility

    private var accessibilityStep: some View {
        content {
            StepHeader(symbol: "accessibility", eyebrow: "Step 3 of 7 · Permissions", title: "Accessibility", pill: accessibility.pill)
            Lead("Accessibility lets Murmur paste your finished dictation into the app you’re using.")
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    NumberedStep(number: 1, mark: accessibility == .needed ? .current : .done, text: Text("Click \(Text("Open System Settings").bold())."))
                    NumberedStep(number: 2, mark: accessibility == .needed ? .future : accessibility == .waiting ? .current : .done, text: Text("Find \(Text("Murmur").bold()) in the list and turn it on."))
                    NumberedStep(number: 3, mark: accessibility == .granted ? .done : .future, text: Text("Come back here. This window updates on its own."))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SettingsIllustration(pane: "Accessibility", murmurOn: accessibility == .granted, highlight: accessibility != .granted)
            }
        }
    }

    // MARK: 4 Input Monitoring

    private var inputMonitoringStep: some View {
        content {
            StepHeader(symbol: "keyboard", eyebrow: "Step 4 of 7 · Permissions", title: "Input Monitoring", pill: inputMonitoring.pill)
            Lead("Input Monitoring lets Murmur notice your shortcut while another app is in front.")
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    NumberedStep(number: 1, mark: inputMonitoring == .needed ? .current : .done, text: Text("Click \(Text("Open System Settings").bold())."))
                    NumberedStep(number: 2, mark: inputMonitoring == .needed ? .future : inputMonitoring == .waiting ? .current : .done, text: Text("Turn on \(Text("Murmur").bold()) under Input Monitoring."))
                    NumberedStep(number: 3, mark: inputMonitoring == .granted && needsRelaunch ? .current : inputMonitoring == .granted ? .done : .future, text: Text("\(Text("Relaunch Murmur").bold()) so macOS applies the change."))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SettingsIllustration(pane: "Input Monitoring", caption: "Allow the apps below to monitor input from your keyboard.", murmurOn: inputMonitoring == .granted, highlight: inputMonitoring != .granted)
            }
            if inputMonitoring == .granted && needsRelaunch {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 15, weight: .semibold)).foregroundStyle(OB.amberText).frame(width: 24).accessibilityHidden(true)
                    Text("\(Text("One quick relaunch.").bold()) macOS often needs Murmur to restart before the shortcut works. You’ll come straight back to this step.")
                        .font(.system(size: 12.5)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Relaunch Murmur") { controller.relaunch() }.buttonStyle(GlassCapsuleStyle(small: true))
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color.murmurAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.murmurAmber.opacity(0.25), lineWidth: 1))
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.25), value: needsRelaunch)
    }

    // MARK: 5 Shortcut

    private var shortcutStep: some View {
        content {
            StepHeader(symbol: "", customIcon: AnyView(Text(verbatim: "fn").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.murmurCoral)
                .padding(.horizontal, 6).frame(height: 24).overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.murmurCoral, lineWidth: 1.6))),
                       eyebrow: "Step 5 of 7 · Shortcut", title: "Choose your shortcut")
            Lead("Pick how you start dictating. You can change this later in Settings.")
            HStack(spacing: 12) {
                modeCard("Hold to talk", "Hold the shortcut while you speak. Let go to paste. Best for quick notes.", "hand.tap", .hold)
                modeCard("Press to toggle", "Press once to start, again to stop. Best for longer dictation.", "switch.2", .toggle)
            }
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Dictation shortcut").font(.system(size: 14, weight: .semibold)).foregroundStyle(OB.text)
                    Text(capturing ? "Press the key or combination you want… Esc cancels." : "Click Record, then press the key or combination you want.")
                        .font(.system(size: 12.5)).foregroundStyle(OB.secondary)
                }
                Spacer()
                shortcutKeycaps
                VStack(spacing: 6) {
                    Button(capturing ? "Press a key…" : "Record…") { capturing.toggle() }.buttonStyle(GlassCapsuleStyle(small: true))
                    Button("Reset") { capturing = false; controller.hotkey = AppController.defaultHotkey }
                        .buttonStyle(GlassCapsuleStyle(small: true))
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14).obCard()
            .background(KeyRecorder(controller: controller, capturing: $capturing, shortcut: $controller.hotkey, onProgress: { held = $0 }))
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "sparkles").font(.system(size: 11)).foregroundStyle(OB.tertiary).padding(.top, 2).accessibilityHidden(true)
                Text("fn (\(Text(Image(systemName: "globe")))) is the default because it rarely clashes with other apps. If it opens the emoji picker or starts system dictation, set System Settings › Keyboard › “Press \(Text(Image(systemName: "globe"))) to” to “Do Nothing”.")
                    .font(.system(size: 12.5)).foregroundStyle(OB.tertiary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var shortcutKeycaps: some View {
        // While recording, show what is held so far so a chord visibly builds up.
        let parts = ShortcutLabel.parts(for: capturing ? held ?? controller.hotkey : controller.hotkey)
        return HStack(spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in Keycap(label: part.label, symbol: part.symbol, active: true) }
        }
    }

    private func modeCard(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ symbol: String, _ mode: DictationMode) -> some View {
        let selected = controller.mode == mode
        return Button { controller.mode = mode } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(Color.murmurCoral).accessibilityHidden(true)
                    Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(OB.text)
                    Spacer()
                    ZStack {
                        Circle().strokeBorder(selected ? .clear : OB.tertiary, lineWidth: 1.5)
                        if selected { Circle().fill(Color.murmurCoral); Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white) }
                    }.frame(width: 20, height: 20).accessibilityHidden(true)
                }
                Text(detail).font(.system(size: 12.5)).foregroundStyle(OB.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
            .obCard(tint: selected ? Color.murmurCoral.opacity(0.14) : nil)
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(selected ? Color.murmurCoral : .clear, lineWidth: 1.5))
            .shadow(color: selected ? Color.murmurCoral.opacity(0.22) : .clear, radius: 8)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .animation(.easeOut(duration: 0.18), value: selected)
    }

    // MARK: 6 Models

    private var modelsStep: some View {
        let pill: PillKind = modelsPhase == .ready ? .ready : modelsPhase == .downloading ? .downloading : .notDownloaded
        let desc = controller.prepareDescription
        let cleanup = controller.cleanupModel
        let parakeetDone = modelsPhase == .ready || desc.contains(cleanup.shortName)
        let debugFraction: Double? = DebugPreview.models == "downloading" ? 0.64 : nil
        let fraction = debugFraction ?? controller.prepareFraction
        let speech = controller.speechModel
        let speechSize = ByteCountFormatter.string(fromByteCount: speech.approximateBytes, countStyle: .file)
        let cleanupSize = ByteCountFormatter.string(fromByteCount: cleanup.approximateBytes, countStyle: .file)
        let locked = modelsPhase == .downloading
        return content(spacing: 12, top: 40) {
            StepHeader(symbol: "arrow.down.circle", eyebrow: "Step 6 of 7 · Local models", title: "Download models", pill: pill)
            Lead("Pick your models and download them once. Dictation then works offline.")
            GlassEffectContainer(spacing: 12) {
                VStack(spacing: 12) {
                    ModelRow(symbol: "waveform", name: "Speech model", detail: "\(speech.detail) · \(speechSize)", size: speechSize,
                             state: parakeetDone ? .ready : modelsPhase == .downloading ? .downloading(fraction, started: downloadStart) : .idle,
                             choices: AnyView(ChoiceControl(options: SpeechModel.allCases, selection: Binding(get: { controller.speechModel }, set: { model in Task { await controller.chooseSpeechModel(model) } }),
                                                            label: \.shortName, enabled: !locked)))
                    ModelRow(symbol: "sparkles", name: "Clean-up model", detail: "\(cleanup.summary) · \(cleanupSize)", size: cleanupSize,
                             state: modelsPhase == .ready ? .ready : cleanupActive ? .downloading(fraction, started: cleanupStart) : modelsPhase == .downloading ? .queued : .idle,
                             choices: AnyView(ChoiceControl(options: CleanupModel.builtIn, selection: Binding(get: { controller.cleanupModel }, set: { model in Task { await controller.chooseCleanupModel(model) } }),
                                                            label: \.displayName, enabled: !locked)))
                }
            }
            if modelsPhase == .failed, let message = controller.errorMessage {
                HStack(spacing: 10) {
                    Image(systemName: isOffline(message) ? "wifi.slash" : "exclamationmark.triangle").foregroundStyle(OB.amberText).accessibilityHidden(true)
                    (isOffline(message) ? Text("You appear to be offline. Connect to the internet and retry.") : Text(verbatim: message))
                        .font(.system(size: 12.5)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color.murmurAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.murmurAmber.opacity(0.25), lineWidth: 1))
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield").font(.system(size: 14)).foregroundStyle(Color.murmurCoral).accessibilityHidden(true)
                    Text("\(Text("On-device and private.").bold().foregroundStyle(OB.text)) Your voice and text never leave this Mac.").foregroundStyle(OB.secondary)
                        .font(.system(size: 14))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).frame(height: 36)
                .background(Color.murmurCoral.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.murmurCoral.opacity(0.25), lineWidth: 1))
            }
        }
    }

    private func isOffline(_ message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("offline") || m.contains("internet") || m.contains("network connection") || m.contains("could not connect")
    }

    // MARK: 7 Finish without models

    private var modelsSkippedStep: some View {
        let total = ByteCountFormatter.string(fromByteCount: controller.speechModel.approximateBytes + controller.cleanupModel.approximateBytes, countStyle: .file)
        return content {
            StepHeader(symbol: "checkmark.seal", eyebrow: "Step 7 of 7 · Finish", title: "Almost there")
            Lead("You skipped the model download, so dictation is off for now. Download the models any time in Settings › Models and Murmur starts working.")
            HStack(spacing: 12) {
                IconChip(symbol: "arrow.down.circle")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Models not downloaded").font(.system(size: 14, weight: .semibold)).foregroundStyle(OB.text)
                    Text("Speech recognition and clean-up, about \(total) in total.").font(.system(size: 12.5)).foregroundStyle(OB.secondary)
                }
                Spacer(minLength: 8)
                Button("Open Settings") { NSApp.activate(); openSettings() }.buttonStyle(GlassCapsuleStyle(small: true))
            }
            .padding(14).obCard()
        }
    }

    // MARK: 7 Practice

    private var practiceStep: some View {
        let listening = DebugPreview.practice == "listening" || controller.status == .listening
        let working = controller.status == .transcribing || controller.status == .tidying
        let result: DictationResultView? = {
            if DebugPreview.practice == "result" {
                return DictationResultView(final: "Can you pick up two oat milks and some dog food on the way home?",
                                           raw: "um can you pick up oat milk no wait two oat milks and uh some dog food on the way home", seconds: 0.4)
            }
            guard let r = controller.lastResult, !listening, !working else { return nil }
            return DictationResultView(final: r.final, raw: r.raw, seconds: controller.cleanupDuration)
        }()
        let shortcut = ShortcutLabel.name(of: controller.hotkey, separator: " ")
        let instruction = controller.mode == .toggle
            ? Text("Give it a go. Press \(Text(shortcut).bold()) to start, say something, then press it again.")
            : Text("Give it a go. Hold \(Text(shortcut).bold()), say something, then let go.")
        return content {
            StepHeader(symbol: "checkmark.seal", eyebrow: "Step 7 of 7 · Try it", title: "You’re all set")
            Lead(instruction)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("PRACTICE AREA").font(.system(size: 12, weight: .semibold)).tracking(0.6).foregroundStyle(OB.tertiary)
                    Spacer()
                    if let seconds = result?.seconds {
                        Label("Cleaned up in \(String(format: "%.1f", seconds)) s", systemImage: "sparkles")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.coralText)
                            .padding(.horizontal, 10).frame(height: 24).background(Color.murmurCoral.opacity(0.16), in: .capsule)
                    }
                }
                if let result {
                    (Text(result.final) + Text(verbatim: " ").foregroundStyle(Color.murmurCoral)).font(.system(size: 16)).tracking(-0.15).foregroundStyle(OB.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(result.youSaid).font(.system(size: 13)).foregroundStyle(OB.tertiary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(listening ? "Listening…" : working ? "Cleaning up…" : "Your dictated text will appear here.")
                        .font(.system(size: 16)).foregroundStyle(OB.tertiary)
                }
            }
            .padding(18).frame(maxWidth: .infinity, minHeight: 134, maxHeight: 134, alignment: .topLeading)
            .overlay(alignment: .bottom) {
                if listening {
                    ListeningHUD(level: DebugPreview.practice == "listening" ? 0.6 : controller.audioLevel, label: controller.mode == .toggle ? "Listening · press again to paste" : "Listening · release to paste")
                        .padding(.bottom, 14).transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
            .obCard()
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(listening ? Color.murmurCoral : .clear, lineWidth: 1.5))
            .animation(.easeOut(duration: 0.2), value: listening)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    tip(AnyView(Image("MenuBarIcon").resizable().renderingMode(.template).frame(width: 16, height: 16).foregroundStyle(Color.murmurCoral)), "Murmur lives in your menu bar", "Settings, history and models are there.")
                    let shortcutTip: LocalizedStringKey = controller.mode == .toggle ? "Press \(shortcut) anywhere" : "Hold \(shortcut) anywhere"
                    tip(shortcutTipIcon(for: controller.hotkey), shortcutTip, "Mail, Slack, Notes, your code editor…")
                }
            }
        }
    }

    /// The shortcut as a small badge: an SF symbol for a mouse button, else the keycap labels, so the tip
    /// shows the shortcut the user actually recorded instead of a hard-coded fn.
    private func shortcutTipIcon(for shortcut: Shortcut) -> AnyView {
        let parts = ShortcutLabel.parts(for: shortcut)
        if !shortcut.buttons.isEmpty, let symbol = parts.compactMap(\.symbol).first {
            return AnyView(Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.murmurCoral))
        }
        return AnyView(Text(verbatim: ShortcutLabel.name(of: shortcut, separator: " ")).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.murmurCoral))
    }

    private func tip(_ icon: AnyView, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            icon.frame(width: 30, height: 30).background(Color.murmurCoral.opacity(0.16), in: RoundedRectangle(cornerRadius: 9, style: .continuous)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(OB.text)
                Text(detail).font(.system(size: 12.5)).foregroundStyle(OB.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).obCard()
    }

    // MARK: Shared

    @ViewBuilder private func content<Content: View>(spacing: CGFloat = 16, top: CGFloat = 52, @ViewBuilder _ body: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: spacing) { body() }
            .padding(.horizontal, 56).padding(.top, top)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }
}

private enum PermissionState {
    case needed, waiting, granted, denied
    var pill: PillKind {
        switch self {
        case .needed: .needed
        case .waiting: .waiting
        case .granted: .granted
        case .denied: .denied
        }
    }
}

// MARK: - Model row

private struct ModelRow: View {
    enum RowState { case idle, queued, downloading(Double?, started: Date?), ready }
    let symbol: String
    let name: LocalizedStringKey
    /// Composed from the model's own description and its size, so it is shown verbatim.
    let detail: String
    /// Used for "x% of size" while downloading.
    let size: String
    let state: RowState
    /// The model picker for this row.
    let choices: AnyView

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 14) {
                    IconChip(symbol: symbol, size: 36, radius: 11)
                    Text(name).font(.system(size: 15, weight: .semibold)).foregroundStyle(OB.text)
                    Spacer(minLength: 8)
                    choices
                }
                Text(detail).font(.system(size: 12.5)).foregroundStyle(OB.secondary).lineLimit(1).padding(.leading, 50)
            }
            switch state {
            case .idle:
                EmptyView()
            case .queued:
                bar(value: 0, tint: .clear)
                Text("Queued. Starts after Parakeet.").font(.system(size: 12)).foregroundStyle(OB.tertiary)
            case .downloading(let fraction, let started):
                if let fraction {
                    bar(value: fraction, tint: .murmurCoral, gradient: true)
                    HStack {
                        Text("\(Int(fraction * 100))% of \(size)").contentTransition(.numericText()).font(.system(size: 12).monospacedDigit()).foregroundStyle(OB.tertiary)
                        Spacer()
                        if let eta = eta(fraction: fraction, started: started) { Text(eta).font(.system(size: 12)).foregroundStyle(OB.tertiary) }
                    }
                } else {
                    IndeterminateBar()
                    Text("Downloading and loading…").font(.system(size: 12)).foregroundStyle(OB.tertiary)
                }
            case .ready:
                bar(value: 1, tint: .murmurGreen)
                HStack {
                    Label("Ready", systemImage: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.greenText)
                    Spacer()
                    Text("Stored on this Mac").font(.system(size: 12)).foregroundStyle(OB.tertiary)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .obCard()
        .animation(.easeOut(duration: 0.25), value: String(describing: state))
        // The model picker inside stays reachable, so the row is a group rather than one merged element.
        .accessibilityElement(children: .contain)
    }

    private func bar(value: Double, tint: Color, gradient: Bool = false) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(OB.track)
                if value > 0 {
                    Capsule().fill(gradient ? AnyShapeStyle(OB.progressGradient) : AnyShapeStyle(tint))
                        .frame(width: max(6, proxy.size.width * value))
                }
            }
        }
        .frame(height: 6)
    }

    private func eta(fraction: Double, started: Date?) -> String? {
        guard let started, fraction > 0.03, fraction < 1 else { return nil }
        let elapsed = Date().timeIntervalSince(started)
        let remaining = elapsed / fraction * (1 - fraction)
        return remaining < 60
            ? String(localized: "About \(max(5, Int(remaining / 5) * 5)) seconds left", comment: "Estimated download time left, in seconds. The placeholder is a rounded number of seconds.")
            : String(localized: "About \(Int((remaining / 60).rounded(.up))) min left", comment: "Estimated download time left, in minutes. The placeholder is a rounded number of minutes.")
    }
}

private struct IndeterminateBar: View {
    @State private var phase = false
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(OB.track)
                Capsule().fill(OB.progressGradient).frame(width: proxy.size.width * 0.3)
                    .offset(x: phase ? proxy.size.width * 0.7 : 0)
            }
        }
        .frame(height: 6).clipShape(Capsule())
        .onAppear { withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { phase = true } }
        .accessibilityHidden(true)
    }
}

// MARK: - Practice result

private struct DictationResultView {
    let final: String
    let raw: String
    let seconds: TimeInterval?

    /// “You said: …” with words the clean-up removed struck through.
    var youSaid: AttributedString {
        func norm(_ s: Substring) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let rawWords = raw.split(separator: " ")
        let finalWords = final.split(separator: " ").map(norm)
        let removed = Set(finalWords.difference(from: rawWords.map(norm)).removals.compactMap { change -> Int? in
            if case .remove(let offset, _, _) = change { return offset } else { return nil }
        })
        var out = AttributedString(String(localized: "You said: “", comment: "Start of the practice result, before the words the user dictated. Ends with an opening curly quote."))
        for (index, word) in rawWords.enumerated() {
            var piece = AttributedString(String(word) + (index < rawWords.count - 1 ? " " : ""))
            if removed.contains(index) { piece.strikethroughStyle = .single }
            out += piece
        }
        out += AttributedString(String(localized: "”", comment: "Closing curly quote that ends the words the user dictated in the practice result."))
        return out
    }
}

// MARK: - Shortcut labels and recorder

enum ShortcutLabel {
    struct Part { let label: String; let symbol: String? }

    /// The paste shortcut needs a real key or button plus ⌘, ⌥ or ⌃, so a stray keypress can never paste over your work.
    static func isValidPasteShortcut(_ shortcut: Shortcut) -> Bool {
        if shortcut == .fn { return true }
        return !shortcut.isModifierOnly && !shortcut.requiredModifiers.isDisjoint(with: [.command, .option, .control])
    }

    /// One keycap per modifier, key and button, in the order macOS writes them.
    static func parts(for shortcut: Shortcut) -> [Part] {
        // A lone modifier on one side says which side, since that is a choice the user can make.
        if let lone = shortcut.loneModifier, lone.side != .either {
            let symbol = parts(for: Shortcut(modifiers: lone.modifier))[0].label
            return [Part(label: lone.side == .left ? String(localized: "Left \(symbol)", comment: "Keycap for the left-hand modifier key; the placeholder is the key's symbol, such as ⌘.")
                                                   : String(localized: "Right \(symbol)", comment: "Keycap for the right-hand modifier key; the placeholder is the key's symbol, such as ⌘."), symbol: nil)]
        }
        var parts: [Part] = []
        let modifiers = shortcut.requiredModifiers
        if modifiers.contains(.function) { parts.append(Part(label: "fn", symbol: "globe")) }
        for (flag, label) in [(ShortcutModifiers.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")] where modifiers.contains(flag) {
            parts.append(Part(label: label, symbol: nil))
        }
        parts += shortcut.plainKeys.map { Part(label: keyName($0), symbol: nil) }
        parts += shortcut.buttons.map { Part(label: buttonName($0), symbol: "computermouse") }
        return parts
    }

    static func name(of shortcut: Shortcut, separator: String = "") -> String { parts(for: shortcut).map(\.label).joined(separator: separator) }

    /// macOS numbers buttons from 0 (left), so 2 is the middle button and 3 the first side button, "button 4".
    private static func buttonName(_ button: Int) -> String {
        button == 2 ? String(localized: "Middle Click", comment: "Name of the middle mouse button shown on a shortcut keycap.")
            : String(localized: "Mouse Button \(button + 1)", comment: "Name of an extra mouse button shown on a shortcut keycap; the number is the button's position, 4 for the first side button.")
    }

    /// Keys whose label is not the character they type: control keys, arrows and function keys.
    private static let specialKeyNames: [Int: String] = [
        49: "Space", 36: "Return", 48: "Tab", 53: "Esc", 51: "Delete", 76: "Enter", 123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    /// QWERTY labels for printable keys, used when the active layout cannot be read.
    private static let fallbackKeyNames: [Int: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L", 46: "M",
        45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
        27: "-", 24: "=", 33: "[", 30: "]", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 42: "\\", 50: "`",
    ]

    /// The keycap label for a key code: the character it types on the active keyboard layout, so a shortcut
    /// recorded on AZERTY shows the AZERTY letter, falling back to the names above.
    private static func keyName(_ code: Int) -> String {
        if let name = specialKeyNames[code] { return name }
        if let character = PasteKeyCode.character(for: CGKeyCode(code)), !character.isWhitespace,
           character.isLetter || character.isNumber || character.isPunctuation || character.isSymbol {
            let upper = String(character).uppercased()
            return upper.count == 1 ? upper : String(character)
        }
        return fallbackKeyNames[code] ?? "Key \(code)"
    }
}

/// Records a shortcut from whatever is pressed next: keys, modifiers and the extra mouse buttons.
///
/// The shortcut is everything pressed during the recording, taken once all of it has been released, so ⌘V, ⌥⌘ or
/// fn plus a middle click are all one gesture. Esc cancels. A local monitor sees the events anywhere in the app's
/// windows and consumes them, so the middle click is not also delivered to whatever is under the pointer.
///
/// With the event tap running, the tap itself feeds the recorder and consumes everything, which is the only way to
/// keep fn from opening the emoji picker. Without it the recorder falls back to a local monitor.
struct KeyRecorder: NSViewRepresentable {
    let controller: AppController
    @Binding var capturing: Bool
    @Binding var shortcut: Shortcut
    /// Rejects a capture without changing the shortcut, so the user can try again.
    var validate: ((Shortcut) -> Bool)?
    var onRejected: (() -> Void)?
    /// What is held so far, for a live preview; nil once nothing is held.
    var onProgress: ((Shortcut?) -> Void)?

    func makeNSView(context: Context) -> RecorderView {
        let view = RecorderView()
        view.controller = controller
        view.onCapture = { shortcut = $0; capturing = false }
        view.onCancel = { capturing = false }
        return view
    }
    func updateNSView(_ view: RecorderView, context: Context) {
        view.onCapture = { shortcut = $0; capturing = false }
        view.onCancel = { capturing = false }
        view.validate = validate
        view.onRejected = onRejected
        view.onProgress = onProgress
        view.capturing = capturing
    }

    final class RecorderView: NSView {
        weak var controller: AppController?
        var validate: ((Shortcut) -> Bool)?
        var onRejected: (() -> Void)?
        var onProgress: ((Shortcut?) -> Void)?
        var onCapture: ((Shortcut) -> Void)?
        var onCancel: (() -> Void)?
        var capturing = false { didSet { if capturing != oldValue { capturing ? start() : stop() } } }

        private var captureToken: Int?
        private var monitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var tracker = ShortcutTracker()
        private var pressedKeys: Set<Int> = []
        private var pressedButtons: Set<Int> = []

        deinit { stop() }

        private func start() {
            tracker.reset()
            pressedKeys = []
            pressedButtons = []
            let capture = controller?.beginShortcutCapture { [weak self] in self?.handle($0) }
            captureToken = capture?.token
            if capture?.tapped != true {
                let types: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .otherMouseDown, .otherMouseUp]
                monitor = NSEvent.addLocalMonitorForEvents(matching: types) { [weak self] in self?.handle($0) ?? $0 }
            }
            // A key let go in another app would never reach us, so leaving the window ends the recording.
            resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, note.object as? NSWindow === self.window else { return }
                self.onCancel?()
            }
        }

        private func stop() {
            if let token = captureToken { controller?.endShortcutCapture(token: token); captureToken = nil }
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            monitor = nil
            resignObserver = nil
            onProgress?(nil)
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            let flags = ShortcutModifiers(rawValue: Int(event.modifierFlags.rawValue)).intersection(.all)
            switch event.type {
            case .keyDown:
                // Esc cancels even as a repeat; any other repeat changes nothing.
                guard !event.isARepeat || event.keyCode == 53 else { return nil }
                handle(.keyDown(Int(event.keyCode), flags: flags))
            case .keyUp: handle(.keyUp(Int(event.keyCode), flags: flags))
            case .flagsChanged: handle(.flagsChanged(Int(event.keyCode), flags: flags))
            case .otherMouseDown: handle(.buttonDown(event.buttonNumber, flags: flags))
            case .otherMouseUp: handle(.buttonUp(event.buttonNumber, flags: flags))
            default: return event
            }
            return nil
        }

        private func handle(_ input: ShortcutTracker.Input) {
            // Esc leaves the shortcut as it was.
            if case let .keyDown(code, _) = input, code == 53 { onCancel?(); return }
            tracker.apply(input)
            pressedKeys.formUnion(tracker.heldKeys)
            pressedButtons.formUnion(tracker.heldButtons)
            let recorded = Shortcut.recorded(keys: pressedKeys, buttons: pressedButtons)
            if tracker.heldKeys.isEmpty, tracker.heldButtons.isEmpty {
                finish(recorded)
            } else {
                onProgress?(recorded)
            }
        }

        /// Everything has been released: take what was pressed, or keep listening if it cannot be a shortcut.
        private func finish(_ recorded: Shortcut?) {
            pressedKeys = []
            pressedButtons = []
            onProgress?(nil)
            guard let recorded else { return }
            guard validate?(recorded) ?? true else { onRejected?(); return }
            onCapture?(recorded)
        }
    }
}
