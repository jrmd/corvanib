import AppKit
import AVFoundation
import CorvanibCore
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
    /// Remembered 68M vs 32M choice for Corvanib Clean Tagger while browsing options in onboarding.
    @State private var preferredTaggerSize: CleanupTaggerSize
    /// Remembered Q8 vs Q4 choice for Corvanib Clean 1.7B while browsing options in onboarding.
    @State private var preferred17BQuant: CleanupQuantization

    init(controller: AppController, onFinish: @escaping () -> Void) {
        self.controller = controller
        self.onFinish = onFinish
        let saved = UserDefaults.standard.object(forKey: "onboardingStep") as? Int
        let start = DebugPreview.step ?? (UserDefaults.standard.bool(forKey: "onboardingFinished") ? nil : saved) ?? Self.firstIncomplete(controller).rawValue
        _step = State(initialValue: SetupStep(rawValue: start) ?? .welcome)
        _preferredTaggerSize = State(initialValue: controller.cleanupModel.taggerSize ?? .m68)
        _preferred17BQuant = State(initialValue: controller.cleanupModel.quantization ?? .q8)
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
    /// True while the clean-up model is the one being prepared.
    private var cleanupActive: Bool {
        modelsPhase == .downloading && controller.prepareTarget == .cleanup(controller.cleanupModel)
    }

    private var isNonEnglishLocale: Bool {
        Locale.preferredLanguages.first.map { !$0.lowercased().hasPrefix("en") } ?? false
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
        .frame(width: 760, height: 600)
        .background {
            DitheredBackdrop()
        }
        .ignoresSafeArea()
        .tint(.corvanibAccent)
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
                    Circle().fill(RadialGradient(colors: [.corvanibAccent.opacity(0.55), .clear], center: .center, startRadius: 0, endRadius: 78))
                        .frame(width: 170, height: 170).blur(radius: 10)
                }
                .padding(.top, 58)
            Text("Welcome to Corvanib").font(.system(size: 32, weight: .bold)).tracking(-0.8).foregroundStyle(OB.text).padding(.top, 8)
            Text("Speak naturally. Corvanib transcribes and tidies up your words, then types them into whatever app you’re using.")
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
            Lead("Corvanib needs your microphone to hear you while you dictate. It only listens while you hold your dictation shortcut.")
            if mic == .granted {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        IconChip(symbol: "mic")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(controller.inputDeviceName).font(.system(size: 14, weight: .semibold)).foregroundStyle(OB.text)
                            Text("Say something to check the level.").font(.system(size: 12.5)).foregroundStyle(OB.secondary)
                        }
                        Spacer()
                        MeteredLevelBars(meter: controller.microphoneLevelMeter, overrideLevel: DebugPreview.state == "granted" ? 0.55 : nil, count: 14)
                    }
                    .padding(14).obCard()
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 16)).foregroundStyle(Color.corvanibGreen).frame(width: 34).accessibilityHidden(true)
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
                        NumberedStep(number: 3, mark: .future, text: Text("That’s it. Corvanib asks once and remembers."))
                        if micDenied {
                            Text("Microphone access was denied. Turn Corvanib on in System Settings › Privacy & Security › Microphone.")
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
            Text("“Corvanib” would like to access the microphone.").font(.system(size: 13, weight: .semibold)).foregroundStyle(OB.text).multilineTextAlignment(.center)
            Text("Corvanib listens only while you hold your dictation shortcut.").font(.system(size: 11)).foregroundStyle(OB.secondary).multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Text("Don’t Allow").font(.system(size: 12, weight: .medium)).foregroundStyle(OB.text).frame(maxWidth: .infinity).frame(height: 26)
                    .background(OB.text.opacity(0.08), in: .capsule)
                Text("Allow").font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.text).frame(maxWidth: .infinity).frame(height: 26)
                    .background(OB.text.opacity(0.10), in: .capsule)
                    .overlay(Capsule().strokeBorder(Color.corvanibAccent, lineWidth: 1.5))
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
            Lead("Accessibility lets Corvanib paste your finished dictation into the app you’re using.")
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    NumberedStep(number: 1, mark: accessibility == .needed ? .current : .done, text: Text("Click \(Text("Open System Settings").bold())."))
                    NumberedStep(number: 2, mark: accessibility == .needed ? .future : accessibility == .waiting ? .current : .done, text: Text("Find \(Text("Corvanib").bold()) in the list and turn it on."))
                    NumberedStep(number: 3, mark: accessibility == .granted ? .done : .future, text: Text("Come back here. This window updates on its own."))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SettingsIllustration(pane: "Accessibility", corvanibOn: accessibility == .granted, highlight: accessibility != .granted)
            }
        }
    }

    // MARK: 4 Input Monitoring

    private var inputMonitoringStep: some View {
        content {
            StepHeader(symbol: "keyboard", eyebrow: "Step 4 of 7 · Permissions", title: "Input Monitoring", pill: inputMonitoring.pill)
            Lead("Input Monitoring lets Corvanib notice your shortcut while another app is in front.")
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    NumberedStep(number: 1, mark: inputMonitoring == .needed ? .current : .done, text: Text("Click \(Text("Open System Settings").bold())."))
                    NumberedStep(number: 2, mark: inputMonitoring == .needed ? .future : inputMonitoring == .waiting ? .current : .done, text: Text("Turn on \(Text("Corvanib").bold()) under Input Monitoring."))
                    NumberedStep(number: 3, mark: inputMonitoring == .granted && needsRelaunch ? .current : inputMonitoring == .granted ? .done : .future, text: Text("\(Text("Relaunch Corvanib").bold()) so macOS applies the change."))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SettingsIllustration(pane: "Input Monitoring", caption: "Allow the apps below to monitor input from your keyboard.", corvanibOn: inputMonitoring == .granted, highlight: inputMonitoring != .granted)
            }
            if inputMonitoring == .granted && needsRelaunch {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 15, weight: .semibold)).foregroundStyle(OB.amberText).frame(width: 24).accessibilityHidden(true)
                    Text("\(Text("One quick relaunch.").bold()) macOS often needs Corvanib to restart before the shortcut works. You’ll come straight back to this step.")
                        .font(.system(size: 12.5)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Relaunch Corvanib") { controller.relaunch() }.buttonStyle(GlassCapsuleStyle(small: true))
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color.corvanibAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.corvanibAmber.opacity(0.25), lineWidth: 1))
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.25), value: needsRelaunch)
    }

    // MARK: 5 Shortcut

    private var shortcutStep: some View {
        content {
            StepHeader(symbol: "", customIcon: AnyView(Text(verbatim: "fn").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.corvanibAccent)
                .padding(.horizontal, 6).frame(height: 24).overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.corvanibAccent, lineWidth: 1.6))),
                       eyebrow: "Step 5 of 7 · Shortcut", title: "Choose your shortcut")
            Lead("Pick how you start dictating. You can change this later in Settings.")
            HStack(spacing: 12) {
                modeCard("Hold to talk", "Hold the shortcut while you speak. Let go to paste. Best for quick notes.", "hand.tap", .hold)
                modeCard("Press to toggle", "Press once to start, again to stop. Best for longer dictation.", "switch.2", .toggle)
                modeCard("Hybrid", "Hold for quick notes, or tap once to keep recording and tap again to stop.", "circle.lefthalf.filled", .hybrid)
            }
            .fixedSize(horizontal: false, vertical: true)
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
                    Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(Color.corvanibAccent).accessibilityHidden(true)
                    Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(OB.text)
                    Spacer()
                    ZStack {
                        Circle().strokeBorder(selected ? .clear : OB.tertiary, lineWidth: 1.5)
                        if selected { Circle().fill(Color.corvanibAccent); Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(OB.primaryForeground) }
                    }.frame(width: 20, height: 20).accessibilityHidden(true)
                }
                Text(detail).font(.system(size: 12.5)).foregroundStyle(OB.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            .padding(14).frame(maxWidth: .infinity, minHeight: 92, maxHeight: .infinity, alignment: .topLeading)
            .obCard(tint: selected ? Color.corvanibAccent.opacity(0.14) : nil)
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(selected ? Color.corvanibAccent : .clear, lineWidth: 1.5))
            .shadow(color: selected ? Color.corvanibAccent.opacity(0.22) : .clear, radius: 8)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .animation(.easeOut(duration: 0.18), value: selected)
    }

    // MARK: 6 Models

    private enum OnboardingCleanupChoice: String, CaseIterable, Identifiable {
        case tagger, large
        var id: String { rawValue }
        var label: String {
            switch self {
            case .tagger: "Clean Tagger"
            case .large: "Clean 1.7B"
            }
        }
    }

    private var cleanupChoiceBinding: Binding<OnboardingCleanupChoice> {
        Binding(
            get: {
                controller.cleanupModel.is1_7B ? .large : .tagger
            },
            set: { choice in
                let target: CleanupModel = switch choice {
                case .tagger: preferredTaggerSize.model
                case .large: preferred17BQuant.model
                }
                Task { await controller.chooseCleanupModel(target) }
            }
        )
    }

    private var taggerSizeBinding: Binding<CleanupTaggerSize> {
        Binding(
            get: { controller.cleanupModel.taggerSize ?? preferredTaggerSize },
            set: { size in
                preferredTaggerSize = size
                Task { await controller.chooseCleanupModel(size.model) }
            }
        )
    }

    private var quantizationBinding: Binding<CleanupQuantization> {
        Binding(
            get: { controller.cleanupModel.quantization ?? preferred17BQuant },
            set: { quant in
                preferred17BQuant = quant
                Task { await controller.chooseCleanupModel(quant.model) }
            }
        )
    }

    private var modelsStep: some View {
        let pill: PillKind = modelsPhase == .ready ? .ready : modelsPhase == .downloading ? .downloading : .notDownloaded
        let cleanup = controller.cleanupModel
        let speechDone = modelsPhase == .ready || cleanupActive
        let debugFraction: Double? = DebugPreview.models == "downloading" ? 0.64 : nil
        let fraction = debugFraction ?? controller.prepareFraction
        let speech = controller.speechModel
        let speechSize = ByteCountFormatter.string(fromByteCount: speech.approximateBytes, countStyle: .file)
        let cleanupSize = ByteCountFormatter.string(fromByteCount: cleanup.approximateBytes, countStyle: .file)
        let locked = modelsPhase == .downloading
        let taggerSize = cleanup.taggerSize ?? preferredTaggerSize
        let quant = cleanup.quantization ?? preferred17BQuant
        return content(spacing: 10, top: 34) {
            StepHeader(symbol: "arrow.down.circle", eyebrow: "Step 6 of 7 · Local models", title: "Download models", pill: pill)
            Lead("Pick your models and download them once. Dictation then works offline.")
            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    ModelRow(symbol: "waveform", name: "Speech model", detail: "\(speech.detail) · \(speechSize)", size: speechSize,
                             state: speechDone ? .ready : modelsPhase == .downloading ? .downloading(fraction, started: downloadStart) : .idle,
                             choices: AnyView(speechModelPicker(locked: locked)),
                             extra: speech.supportsTranscriptModes ? AnyView(cohereOptionsRow(locked: locked)) : nil)
                    ModelRow(symbol: "sparkles", name: "Clean-up model", detail: "\(cleanup.summary) · \(cleanupSize)", size: cleanupSize,
                             state: modelsPhase == .ready ? .ready : cleanupActive ? .downloading(fraction, started: cleanupStart) : modelsPhase == .downloading ? .queued : .idle,
                             choices: AnyView(ChoiceControl(options: OnboardingCleanupChoice.allCases, selection: cleanupChoiceBinding,
                                                            label: \.label, enabled: !locked)),
                             extra: cleanup.isTagger ? AnyView(
                                HStack(alignment: .center, spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Size").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(OB.text)
                                        Group {
                                            if taggerSize == .m68 {
                                                Text("Better accuracy on complex self-corrections. Still tiny and nearly instant.")
                                            } else {
                                                Text("Half the size and even faster, with a small trade-off on complex passages.")
                                            }
                                        }
                                        .font(.system(size: 12)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 8)
                                    ChoiceControl(options: CleanupTaggerSize.allCases, selection: taggerSizeBinding, label: \.label, width: 112, enabled: !locked)
                                }
                                .padding(.leading, 50)
                                .padding(.top, 2)
                             ) : cleanup.is1_7B ? AnyView(
                                HStack(alignment: .center, spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Version").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(OB.text)
                                        Group {
                                            if quant == .q8 {
                                                Text("Full precision for the best accuracy. Choose Q4 on Macs with less memory.")
                                            } else {
                                                Text("Uses less memory and runs slightly faster, with a small drop in accuracy.")
                                            }
                                        }
                                        .font(.system(size: 12)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 8)
                                    ChoiceControl(options: CleanupQuantization.allCases, selection: quantizationBinding, label: \.label, width: 112, enabled: !locked)
                                }
                                .padding(.leading, 50)
                                .padding(.top, 2)
                             ) : nil)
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
                .background(Color.corvanibAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.corvanibAmber.opacity(0.25), lineWidth: 1))
            } else if cleanup.isEnglishOnly && isNonEnglishLocale {
                HStack(spacing: 10) {
                    Image(systemName: "globe").font(.system(size: 14)).foregroundStyle(OB.amberText).accessibilityHidden(true)
                    Text("Corvanib Clean is English-only. For other languages, try a multilingual custom model.")
                        .font(.system(size: 12.5)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color.corvanibAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.corvanibAmber.opacity(0.25), lineWidth: 1))
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield").font(.system(size: 14)).foregroundStyle(Color.corvanibAccent).accessibilityHidden(true)
                    Text("\(Text("On-device and private.").bold().foregroundStyle(OB.text)) Your voice and text never leave this Mac.").foregroundStyle(OB.secondary)
                        .font(.system(size: 14))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).frame(height: 36)
                .background(Color.corvanibAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.corvanibAccent.opacity(0.25), lineWidth: 1))
            }
        }
    }

    private func speechModelPicker(locked: Bool) -> some View {
        Menu {
            ForEach(SpeechModel.allCases) { option in
                let size = ByteCountFormatter.string(fromByteCount: option.approximateBytes, countStyle: .file)
                Button {
                    Task { await controller.chooseSpeechModel(option) }
                } label: {
                    if option == controller.speechModel {
                        Label { Text(verbatim: "\(option.displayName) (~\(size))") } icon: { Image(systemName: "checkmark") }
                    } else {
                        Text(verbatim: "\(option.displayName) (~\(size))")
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: controller.speechModel.shortName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(OB.text)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(OB.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(OB.text.opacity(0.07), in: .capsule)
            .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(locked)
        .opacity(locked ? 0.5 : 1)
    }

    private func cohereOptionsRow(locked: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Transcript mode").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(OB.text)
                Group {
                    if controller.speechTranscriptMode == .verbatim {
                        Text("Verbatim keeps filler words and repetitions as spoken. Works best alongside Corvanib Clean-up.")
                    } else {
                        Text("Clean drops filler words and repetitions directly during transcription, across all 14 languages.")
                    }
                }
                .font(.system(size: 12)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Menu {
                Button { controller.speechLanguage = .auto } label: {
                    if controller.speechLanguage == .auto {
                        Label { Text(verbatim: SpeechLanguage.auto.localizedName) } icon: { Image(systemName: "checkmark") }
                    } else {
                        Text(verbatim: SpeechLanguage.auto.localizedName)
                    }
                }
                Divider()
                ForEach(SpeechLanguage.allCases.filter { $0 != .auto }) { language in
                    Button { controller.speechLanguage = language } label: {
                        if controller.speechLanguage == language {
                            Label { Text(verbatim: language.localizedName) } icon: { Image(systemName: "checkmark") }
                        } else {
                            Text(verbatim: language.localizedName)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "globe").font(.system(size: 11)).foregroundStyle(OB.secondary)
                    Text(verbatim: controller.speechLanguage.localizedName)
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.text)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(OB.secondary)
                }
                .padding(.horizontal, 10).frame(height: 30)
                .background(OB.text.opacity(0.07), in: .capsule)
                .overlay(Capsule().strokeBorder(OB.cardStroke, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Language")
            ChoiceControl(options: SpeechTranscriptMode.allCases, selection: $controller.speechTranscriptMode, label: \.localizedLabel, width: 156, enabled: !locked)
        }
        .padding(.leading, 50)
        .padding(.top, 2)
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
            Lead("You skipped the model download, so dictation is off for now. Download the models any time in Settings › Models and Corvanib starts working.")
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
        let working = controller.status == .transcribing || controller.status == .tidying || controller.status == .rewriting
        let result: DictationResultView? = {
            if DebugPreview.practice == "result" {
                return DictationResultView(final: "Can you pick up two oat milks and some dog food on the way home?",
                                           raw: "um can you pick up oat milk no wait two oat milks and uh some dog food on the way home", seconds: 0.4)
            }
            guard let r = controller.lastResult, !listening, !working else { return nil }
            return DictationResultView(final: r.final, raw: r.raw, seconds: controller.cleanupDuration)
        }()
        let shortcut = ShortcutLabel.name(of: controller.hotkey, separator: " ")
        let instruction: Text = switch controller.mode {
        case .hold:
            Text("Give it a go. Hold \(Text(shortcut).bold()), say something, then let go.")
        case .toggle:
            Text("Give it a go. Press \(Text(shortcut).bold()) to start, say something, then press it again.")
        case .hybrid:
            Text("Give it a go. Hold \(Text(shortcut).bold()) to talk, or tap it once to keep recording and tap again to stop.")
        }
        return content {
            StepHeader(symbol: "checkmark.seal", eyebrow: "Step 7 of 7 · Try it", title: "You’re all set")
            Lead(instruction)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("PRACTICE AREA").font(.system(size: 12, weight: .semibold)).tracking(0.6).foregroundStyle(OB.tertiary)
                    Spacer()
                    if let seconds = result?.seconds {
                        Label("Cleaned up in \(String(format: "%.1f", seconds)) s", systemImage: "sparkles")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(OB.secondary)
                    }
                }
                if let result {
                    Text(verbatim: result.final).font(.system(size: 16)).tracking(-0.15).foregroundStyle(OB.text)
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
                    let listeningLabel: LocalizedStringKey = switch controller.mode {
                    case .hold: "Listening · release to paste"
                    case .toggle: "Listening · press again to paste"
                    case .hybrid: controller.isRecordingLatched ? "Listening · press again to paste" : "Listening · release to paste"
                    }
                    MeteredListeningHUD(meter: controller.audioLevelMeter, overrideLevel: DebugPreview.practice == "listening" ? 0.6 : nil, label: listeningLabel)
                        .padding(.bottom, 14).transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
            .obCard()
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(listening ? Color.corvanibAccent : .clear, lineWidth: 1.5))
            .animation(.easeOut(duration: 0.2), value: listening)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    tip(AnyView(Image("MenuBarIcon").resizable().renderingMode(.template).frame(width: 16, height: 16).foregroundStyle(Color.corvanibAccent)), "Corvanib lives in your menu bar", "Settings, history and models are there.")
                    let shortcutTip: LocalizedStringKey = switch controller.mode {
                    case .hold: "Hold \(shortcut) anywhere"
                    case .toggle: "Press \(shortcut) anywhere"
                    case .hybrid: "Tap or hold \(shortcut) anywhere"
                    }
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
            return AnyView(Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.corvanibAccent))
        }
        return AnyView(Text(verbatim: ShortcutLabel.name(of: shortcut, separator: " ")).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.corvanibAccent))
    }

    private func tip(_ icon: AnyView, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            icon.frame(width: 30, height: 30).background(Color.corvanibAccent.opacity(0.16), in: RoundedRectangle(cornerRadius: 9, style: .continuous)).accessibilityHidden(true)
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
    enum RowState: Equatable { case idle, queued, downloading(Double?, started: Date?), ready }
    let symbol: String
    let name: LocalizedStringKey
    /// Composed from the model's own description and its size, so it is shown verbatim.
    let detail: String
    /// Used for "x% of size" while downloading.
    let size: String
    let state: RowState
    /// The model picker for this row.
    let choices: AnyView
    /// Optional sub-options shown below the description (e.g. Q8 vs Q4 for 1.7B).
    var extra: AnyView? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 14) {
                    IconChip(symbol: symbol, size: 36, radius: 11)
                    Text(name).font(.system(size: 15, weight: .semibold)).foregroundStyle(OB.text)
                    Spacer(minLength: 8)
                    choices
                }
                Text(detail).font(.system(size: 12.5)).foregroundStyle(OB.secondary).fixedSize(horizontal: false, vertical: true).padding(.leading, 50)
                if let extra { extra }
            }
            switch state {
            case .idle:
                EmptyView()
            case .queued:
                bar(value: 0, tint: .clear)
                Text("Queued. Starts after the speech model.").font(.system(size: 12)).foregroundStyle(OB.tertiary)
            case .downloading(let fraction, let started):
                if let fraction {
                    bar(value: fraction, tint: .corvanibAccent, gradient: true)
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
                bar(value: 1, tint: .corvanibGreen)
                HStack {
                    Label("Ready", systemImage: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.greenText)
                    Spacer()
                    Text("Stored on this Mac").font(.system(size: 12)).foregroundStyle(OB.tertiary)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .obCard()
        .animation(.easeOut(duration: 0.25), value: state)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(OB.track)
                Capsule().fill(OB.progressGradient).frame(width: proxy.size.width * 0.3)
                    .offset(x: reduceMotion ? proxy.size.width * 0.35 : (phase ? proxy.size.width * 0.7 : 0))
            }
        }
        .frame(height: 6).clipShape(Capsule())
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { phase = true }
        }
        .accessibilityHidden(true)
    }
}

private struct MeteredLevelBars: View {
    @ObservedObject var meter: AudioLevelMeter
    let overrideLevel: Float?
    let count: Int

    var body: some View {
        LevelBars(level: overrideLevel ?? meter.level, count: count)
    }
}

private struct MeteredListeningHUD: View {
    @ObservedObject var meter: AudioLevelMeter
    let overrideLevel: Float?
    let label: LocalizedStringKey

    var body: some View {
        ListeningHUD(level: overrideLevel ?? meter.level, label: label)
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
