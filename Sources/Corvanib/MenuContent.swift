import AppKit
import CorvanibCore
import SwiftUI

/// Menu-bar popover: status first, errors inline as a banner, plain rows with right-aligned shortcuts.
struct MenuContent: View {
    @ObservedObject var controller: AppController
    @ObservedObject var updates: UpdateController
    @Environment(\.openSettings) private var openSettings
    @State private var showDetails = false
    @State private var contentHeight: CGFloat = 0

    private enum Status { case ready, setup, listening, working }
    private var status: Status {
        switch controller.status {
        case .listening: return .listening
        case .transcribing, .tidying, .rewriting: return .working
        default: return controller.permissionsReady && controller.modelsReady ? .ready : .setup
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if controller.isPreparing { preparingBanner.padding(.top, 10) }
            else if let banner { bannerView(banner).padding(.top, 10) }
            Rule()
            if controller.isDictating {
                MenuRow(symbol: "stop.circle.fill", title: "Stop Dictation",
                        subtitle: String(localized: "Discard the current dictation", comment: "Subtitle under the Stop Dictation menu item."),
                        shortcut: controller.status == .listening ? "⎋" : nil,
                        tint: .red) {
                    controller.stopDictation()
                }
                Rule()
            }
            MurderModeMenuSection(controller: controller, murderMode: controller.murderMode)
            TalonMenuRow(controller: controller)
            QuillMenuRow(controller: controller, quill: controller.quill)
            Rule()
            MenuToggleRow(symbol: "sparkles", title: "Clean-up", isOn: $controller.cleanupEnabled)
                .disabled(!controller.modelsReady).opacity(controller.modelsReady ? 1 : 0.45)
            MenuRow(symbol: "doc.on.clipboard", title: "Paste Last Dictation", subtitle: controller.lastInserted.map { "“\($0.replacingOccurrences(of: "\n", with: " "))”" },
                    shortcut: pasteLastShortcut, enabled: controller.lastInserted != nil) { controller.pasteLastDictation(fromMenu: true) }
            LastDictationQuickActions(controller: controller)
            if controller.historyLimit > 0 {
                HistorySubmenu(controller: controller)
            }
            MenuRow(symbol: "text.book.closed", title: "Add to Dictionary…", subtitle: controller.lastInserted == nil ? nil : String(localized: "Fix a misheard word from your last dictation")) {
                QuickDictionaryPresenter.shared.show(controller: controller)
            }
            Rule()
            MenuRow(symbol: "gearshape", title: "Settings…", shortcut: "⌘,") {
                DockPresence.retain(.settings)
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            }
                .keyboardShortcut(",")
            if !controller.setupComplete {
                MenuRow(symbol: "checkmark.shield", title: "Setup & Permissions…") { controller.showOnboarding = true }
            }
            MenuRow(symbol: "arrow.triangle.2.circlepath", title: "Check for Updates…", enabled: updates.canCheck) { updates.check() }
            Rule()
            MenuRow(symbol: "power", title: "Quit Corvanib", shortcut: "⌘Q") { controller.requestQuit() }
                .keyboardShortcut("q")
            MenuStatsFooter(stats: controller.stats)
        }
        .padding(10)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .onAppear { controller.openSettingsHandler = { openSettings() } }
        .background(MenuBarWindowResizer(height: contentHeight) { controller.menuBarWindow = $0 })
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 11) {
            AppIconView().frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Corvanib").font(.system(size: 14.5, weight: .semibold))
                    Spacer()
                    StatusBadge(status: badge)
                        .help(activeModelsTooltip)
                }
                if controller.modelsReady {
                    HStack(spacing: 5) {
                        Text(shortcutActionLabel).foregroundStyle(.secondary)
                        ForEach(Array(ShortcutLabel.parts(for: controller.hotkey).enumerated()), id: \.offset) { _, part in
                            Text(part.label)
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 5)
                                .frame(minWidth: 19, minHeight: 17)
                                .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                        }
                        Text("to dictate").foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12))
                } else {
                    Text("Local models not downloaded")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
    }

    private var shortcutActionLabel: LocalizedStringKey {
        switch controller.mode {
        case .hold: "Hold"
        case .toggle: "Press"
        case .hybrid: "Tap or hold"
        }
    }

    private var activeModelsTooltip: String {
        if !controller.modelsReady {
            return String(localized: "Local models not downloaded")
        }
        if controller.cleanupEnabled {
            return "\(controller.speechModel.shortName) · \(controller.cleanupModel.shortName)"
        }
        return controller.speechModel.shortName
    }

    private var badge: StatusBadge.Kind {
        switch status {
        case .ready: .ready
        case .setup: .setup
        case .listening: .listening
        case .working: .working
        }
    }

    /// The combo that re-pastes the last dictation, as the user recorded it.
    private var pasteLastShortcut: String {
        ShortcutLabel.name(of: controller.pasteLast)
    }

    // MARK: Banners

    private struct Banner {
        enum Kind { case severe, warning, info }
        let title: LocalizedStringKey
        let message: Text
        let detail: String?
        let kind: Kind
    }
    private var banner: Banner? {
        if let failure = controller.cleanupNotice {
            return Banner(title: "Clean-up skipped", message: Text("Clean-up failed, so Corvanib pasted the raw transcript."), detail: failure, kind: .warning)
        }
        if controller.status == .error, let message = controller.errorMessage {
            return Banner(title: "Dictation failed", message: Text(verbatim: message), detail: nil, kind: .severe)
        }
        if let notice = controller.notice {
            return Banner(title: "Recording stopped", message: Text(verbatim: notice), detail: nil, kind: .warning)
        }
        if let routing = controller.languageRoutingNotice {
            return Banner(title: "Language routing", message: Text(verbatim: routing), detail: nil, kind: .info)
        }
        return nil
    }

    private func bannerView(_ banner: Banner) -> some View {
        let tint: Color = switch banner.kind {
        case .severe: .red
        case .warning: .corvanibAmber
        case .info: .corvanibAccent
        }
        let symbol = banner.kind == .info ? "globe" : "exclamationmark.triangle.fill"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(tint)
                Text(banner.title).font(.system(size: 13, weight: .semibold))
                Spacer()
                if banner.detail != nil {
                    Button { withAnimation(.easeOut(duration: 0.15)) { showDetails.toggle() } } label: {
                        HStack(spacing: 2) { Text("Details"); Image(systemName: "chevron.right").rotationEffect(.degrees(showDetails ? 90 : 0)).font(.system(size: 9, weight: .semibold)) }
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }.buttonStyle(.plain)
                }
            }
            banner.message.font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if showDetails, let detail = banner.detail {
                Text(detail).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.tertiary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.25), lineWidth: 1))
    }

    private var preparingBanner: some View {
        let fraction = controller.prepareFraction
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "arrow.down.circle").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.corvanibAccent)
                Text("Preparing Local Models").font(.system(size: 13.5, weight: .semibold))
                Spacer()
                if let fraction { Text("\(Int(fraction * 100))%").font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Color.corvanibAccent).contentTransition(.numericText()) }
                Button { controller.cancelPreparing() } label: {
                    Text("Cancel").font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.text)
                        .padding(.horizontal, 10).frame(height: 22).background(OB.text.opacity(0.12), in: .capsule)
                }
                .buttonStyle(.plain)
                .help("Stop the download. It resumes from where it stopped next time.")
            }
            ZStack(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule().fill(OB.track)
                    Capsule().fill(Color.corvanibAccent).frame(width: max(6, proxy.size.width * CGFloat(fraction ?? 0.06)))
                }
            }.frame(height: 4)
            (controller.localizedPrepareDescription.isEmpty ? Text("Starting…") : Text(verbatim: controller.localizedPrepareDescription))
                .font(.system(size: 12)).foregroundStyle(OB.secondary)
        }
        .foregroundStyle(OB.text)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.corvanibAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.corvanibAccent.opacity(0.24), lineWidth: 1))
    }
}

// MARK: - Pieces

private struct Rule: View {
    var body: some View { Divider().opacity(0.5).padding(.vertical, 6).padding(.horizontal, 4) }
}

private struct MurderModeMenuSection: View {
    let controller: AppController
    @ObservedObject var murderMode: MurderModeController

    var body: some View {
        if murderMode.isRecording {
            let statusSubtitle = murderMode.recordingState == .paused
                ? String(localized: "Paused · \(murderMode.formattedElapsed)", comment: "Subtitle in menu bar when a Conspiracy meeting is paused.")
                : String(localized: "Recording · \(murderMode.formattedElapsed)", comment: "Subtitle in menu bar showing active Conspiracy recording elapsed time.")
            MenuRow(
                symbol: "record.circle.fill",
                assetIcon: "MurderModeIcon",
                title: "Conspiracy…",
                subtitle: statusSubtitle,
                shortcut: "⌘M",
                tint: MurderUI.crimson
            ) {
                controller.openMurderMode()
            }
            .keyboardShortcut("m")

            if murderMode.recordingState == .recording || murderMode.recordingState == .paused {
                MenuRow(
                    symbol: "stop.circle.fill",
                    title: "Stop & Save Meeting",
                    subtitle: String(localized: "Finalize and save Markdown transcript", comment: "Subtitle under the Stop & Save Meeting menu item."),
                    tint: MurderUI.crimson
                ) {
                    murderMode.stopAndSave()
                    controller.openMurderMode()
                }
            }
        } else {
            MenuRow(
                symbol: "waveform.and.person.filled",
                assetIcon: "MurderModeIcon",
                title: "Conspiracy…",
                subtitle: String(localized: "On-device meeting transcription", comment: "Subtitle under Conspiracy menu bar item."),
                shortcut: "⌘M"
            ) {
                controller.openMurderMode()
            }
            .keyboardShortcut("m")
        }
    }
}

private struct TalonMenuRow: View {
    @ObservedObject var controller: AppController
    @State private var hovering = false

    private var shortcutHint: String? {
        controller.screenshotHotkey.isEmpty ? nil : ShortcutLabel.name(of: controller.screenshotHotkey)
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                controller.triggerScreenshotCapture(mode: .region)
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    PixelTalonIcon(size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Talon…")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.primary)
                        Text("Capture & annotate screenshots")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                    if let shortcutHint {
                        Text(shortcutHint)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button("Capture Region") { controller.triggerScreenshotCapture(mode: .region) }
                Button("Capture Window") { controller.triggerScreenshotCapture(mode: .window) }
                Button("Capture Full Screen") { controller.triggerScreenshotCapture(mode: .fullScreen) }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.trailing, 4)
            .help("Choose Talon capture mode")
            .accessibilityLabel("Talon capture mode")
        }
        .background(hovering ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovering = $0 }
    }
}

private struct QuillMenuRow: View {
    @ObservedObject var controller: AppController
    @ObservedObject var quill: QuillController
    @State private var hovering = false
    @State private var hoveringVoiceButton = false

    private var shortcutHint: String? {
        controller.quillHotkey.isEmpty ? nil : ShortcutLabel.name(of: controller.quillHotkey)
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                controller.openQuill()
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    PixelQuillIcon(size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Quill…")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(quill.isDictating ? MurderUI.crimson : .primary)
                        Text(quill.isDictating ? "Dictating into note…" : "Voice-ready Markdown notes")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                    if let shortcutHint {
                        Text(shortcutHint)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                controller.openQuillAndStartVoiceNote()
            } label: {
                Image(systemName: "mic.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hoveringVoiceButton ? QuillUI.emerald : .secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        hoveringVoiceButton ? QuillUI.emeraldFill : .clear,
                        in: Circle()
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringVoiceButton = $0 }
            .padding(.trailing, 4)
            .help("New Voice Note in Quill")
            .accessibilityLabel("New Voice Note in Quill")
        }
        .background(hovering ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovering = $0 }
    }
}

private struct StatusBadge: View {
    enum Kind { case ready, setup, listening, working }
    let status: Kind
    private var label: LocalizedStringKey {
        switch status {
        case .ready: "Ready"
        case .setup: "Setup needed"
        case .listening: "Listening"
        case .working: "Working…"
        }
    }
    private var dotColor: Color {
        switch status {
        case .ready: .corvanibGreen
        case .setup: .corvanibAmber
        case .listening, .working: .corvanibAccent
        }
    }
    private var textColor: Color {
        switch status {
        case .ready: OB.greenText
        case .setup: OB.amberText
        case .listening, .working: OB.accentText
        }
    }
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(dotColor).frame(width: 6.5, height: 6.5)
            Text(label).font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(textColor)
    }
}

private struct MenuRow: View {
    let symbol: String
    var assetIcon: String? = nil
    let title: LocalizedStringKey
    /// Already-formatted text, such as the last dictation, shown verbatim.
    var subtitle: String?
    var shortcut: String?
    var tint: Color?
    var enabled = true
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: assetIcon != nil ? .center : .top, spacing: assetIcon != nil ? 10 : 12) {
                if let assetIcon {
                    Image(assetIcon)
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 34, height: 34)
                } else {
                    Image(systemName: symbol).font(.system(size: 13))
                        .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                        .frame(width: 18).padding(.top, 1)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13.5, weight: assetIcon != nil ? .medium : .regular))
                        .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
                    if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail) }
                }
                Spacer(minLength: 8)
                if let shortcut { Text(shortcut).font(.system(size: 12.5)).foregroundStyle(.tertiary).padding(.top, assetIcon != nil ? 0 : 1) }
            }
            .padding(.horizontal, 10).padding(.vertical, assetIcon != nil ? 5 : 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering && enabled ? (tint ?? Color.primary).opacity(tint == nil ? 0.08 : 0.12) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .onHover { hovering = $0 }
    }
}

/// "Recent Dictations" row that opens a flyout beside the menu, like a submenu, so the menu itself never changes size.
private struct HistorySubmenu: View {
    @ObservedObject var controller: AppController
    @State private var open = false
    @State private var overRow = false
    @State private var overFlyout = false
    @State private var pending: Task<Void, Never>?
    private var hasEntries: Bool { !controller.history.entries.isEmpty }

    var body: some View {
        Button { pending?.cancel(); open.toggle() } label: {
            HStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
                Text("Recent Dictations").font(.system(size: 13.5))
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(overRow || open ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasEntries)
        .opacity(hasEntries ? 1 : 0.45)
        .onHover { overRow = $0 }
        // Clearing the history from inside the flyout leaves nothing to show, so close it.
        .onChange(of: hasEntries) { _, has in if !has { pending?.cancel(); open = false } }
        .onChange(of: overRow || overFlyout) { _, over in
            // Open shortly after the pointer arrives and close shortly after it leaves both the row and the flyout,
            // so crossing the gap between them does not dismiss it.
            pending?.cancel()
            guard hasEntries else { return }
            pending = Task {
                try? await Task.sleep(for: .milliseconds(over ? 150 : 350))
                if !Task.isCancelled { open = over }
            }
        }
        .popover(isPresented: $open, arrowEdge: .leading) {
            HistoryFlyout(controller: controller).onHover { overFlyout = $0 }
        }
    }
}

private struct HistoryFlyout: View {
    @ObservedObject var controller: AppController
    @State private var flash: (id: UUID, label: LocalizedStringKey)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(controller.history.entries) { entry in
                        HistoryRow(entry: entry, flash: flash?.id == entry.id ? flash?.label : nil,
                                   recleanAlternatives: controller.recleanAlternatives(for: entry),
                                   recleanDisabled: controller.isRecleaning || controller.isDictating || controller.isPreparing,
                                   copy: { NSEvent.modifierFlags.contains(.option) ? controller.paste(entry) : show("Copied", for: entry) { controller.copy(entry) } },
                                   paste: { controller.paste(entry) },
                                   useRaw: {
                                       let paste = NSEvent.modifierFlags.contains(.option)
                                       if paste { controller.useRaw(entry, paste: true) }
                                       else { show("Raw copied", for: entry) { controller.useRaw(entry, paste: false) } }
                                   },
                                   reclean: { model in
                                       let paste = NSEvent.modifierFlags.contains(.option)
                                       Task {
                                           let ok = await controller.reclean(entry, using: model, paste: paste)
                                           if ok && !paste { showFlash("Re-cleaned", for: entry.id) }
                                       }
                                   },
                                   addToDictionary: { QuickDictionaryPresenter.shared.show(dictionary: controller.dictionary, raw: entry.raw, final: entry.text) })
                    }
                }
            }
            .frame(maxHeight: 300).fixedSize(horizontal: false, vertical: true)
            Rule()
            HStack {
                Button { flash = nil; controller.clearHistory() } label: {
                    Text("Clear History").font(.system(size: 12.5)).foregroundStyle(.secondary).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 8)
                Text("⌥-click to paste").font(.system(size: 11.5)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
        }
        .padding(8)
        .frame(width: 300)
    }

    private func show(_ label: LocalizedStringKey, for entry: DictationHistoryEntry, _ action: () -> Void) {
        action()
        showFlash(label, for: entry.id)
    }

    private func showFlash(_ label: LocalizedStringKey, for id: UUID) {
        flash = (id, label)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if flash?.id == id { flash = nil } }
    }
}

private struct HistoryRow: View {
    let entry: DictationHistoryEntry
    /// Confirmation shown in place of the hover actions right after one ran.
    let flash: LocalizedStringKey?
    let recleanAlternatives: [CleanupModel]
    let recleanDisabled: Bool
    let copy: () -> Void
    let paste: () -> Void
    let useRaw: () -> Void
    let reclean: (CleanupModel) -> Void
    let addToDictionary: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            Button(action: copy) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: entry.text.replacingOccurrences(of: "\n", with: " ")).font(.system(size: 12.5)).lineLimit(2).truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 4) {
                        TimelineView(.everyMinute) { _ in
                            Text(entry.date, format: .relative(presentation: .named, unitsStyle: .abbreviated)).font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                        HistoryEntryMetadataLabel(entry: entry)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy to clipboard. ⌥-click to paste.")
            .accessibilityLabel(Text(verbatim: entry.text))
            .accessibilityHint("Copies this dictation to the clipboard")
            .accessibilityAction(named: Text("Paste")) { paste() }
            if let flash {
                Label { Text(flash) } icon: { Image(systemName: "checkmark") }.labelStyle(.titleAndIcon)
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color.corvanibGreen).padding(.top, 1)
            } else if hovering {
                HStack(spacing: 2) {
                    HistoryRowRecleanButton(alternatives: recleanAlternatives, disabled: recleanDisabled, onReclean: reclean)
                    if entry.hasDistinctRaw {
                        iconButton("waveform", help: "Use raw transcript (⌥-click to paste)", hint: "Reverts to what was said before clean-up", action: useRaw)
                    }
                    iconButton("text.book.closed", help: "Add to Dictionary…", hint: "Adds a word from this dictation to your dictionary", action: addToDictionary)
                    iconButton("arrow.down.doc", help: "Paste into the app you were using", hint: "Pastes this dictation into the previous app", action: paste)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Use raw transcript")) { if entry.hasDistinctRaw { useRaw() } }
        .accessibilityAction(named: Text("Add to Dictionary…")) { addToDictionary() }
    }

    private func iconButton(_ symbol: String, help: LocalizedStringKey, hint: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).frame(width: 22, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(Text(help)).accessibilityHint(Text(hint))
    }
}

private struct MenuToggleRow: View {
    let symbol: String
    let title: LocalizedStringKey
    @Binding var isOn: Bool
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
            Text(title).font(.system(size: 13.5))
            Spacer()
            Toggle(isOn: $isOn) { EmptyView() }.toggleStyle(.switch).labelsHidden().tint(.corvanibAccent).controlSize(.small)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}

/// Keeps the MenuBarExtra window, its glass border, and its shadow fitted to `height`.
/// On macOS 26, shrinking a `.window`-styled MenuBarExtra can leave the outer Liquid Glass
/// border and shadow at the previous taller height unless the window frame and chrome refresh.
private struct MenuBarWindowResizer: NSViewRepresentable {
    let height: CGFloat
    var onWindow: (NSWindow?) -> Void = { _ in }

    final class HelperView: NSView {
        var latestHeight: CGFloat = 0
        var lastSyncedHeight: CGFloat = 0
        var pendingSync: DispatchWorkItem?
        var windowObserver: NSObjectProtocol?
        var onWindow: (NSWindow?) -> Void = { _ in }

        deinit {
            pendingSync?.cancel()
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver); self.windowObserver = nil }
            onWindow(window)
            guard let window else { return }
            windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleSync(forceShrinkRefresh: false) }
            }
            scheduleSync(forceShrinkRefresh: false)
        }

        @MainActor
        func scheduleSync(forceShrinkRefresh: Bool) {
            guard latestHeight > 0 else { return }
            let target = latestHeight
            let shrank = forceShrinkRefresh || (lastSyncedHeight > 0 && target + 0.5 < lastSyncedHeight)
            pendingSync?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.isVisible, let contentView = window.contentView else { return }
                    self.lastSyncedHeight = target
                    Self.sync(window: window, contentView: contentView, contentHeight: target, shrank: shrank)
                }
            }
            pendingSync = work
            DispatchQueue.main.async(execute: work)
        }

        @MainActor
        private static func sync(window: NSWindow, contentView: NSView, contentHeight: CGFloat, shrank: Bool) {
            let safe = contentView.safeAreaInsets.top + contentView.safeAreaInsets.bottom
            let targetContentHeight = ceil(contentHeight + safe)
            let targetContentRect = NSRect(origin: .zero, size: CGSize(width: contentView.bounds.width, height: targetContentHeight))
            let targetHeight = ceil(window.frameRect(forContentRect: targetContentRect).height)

            if window.contentMinSize.height > targetContentHeight {
                window.contentMinSize.height = targetContentHeight
            }
            if window.minSize.height > targetHeight {
                window.minSize.height = targetHeight
            }

            var targetFrame = window.frame
            let top = targetFrame.maxY
            targetFrame.size.height = targetHeight
            targetFrame.origin.y = top - targetHeight

            let needsResize = abs(window.frame.height - targetHeight) > 0.5
            let needsMacOS26BorderRefresh = shrank && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
            guard needsResize || needsMacOS26BorderRefresh else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if needsResize {
                window.setFrame(targetFrame, display: true, animate: false)
            } else if needsMacOS26BorderRefresh {
                // SwiftUI already shrank the window frame via Auto Layout, which on macOS 26 can leave
                // the outer Liquid Glass border cached at the old height. setFrame with an identical rect
                // is a no-op in AppKit, so bounce by 1 pt and restore atomically in the same transaction.
                var nudge = targetFrame
                nudge.size.height += 1
                nudge.origin.y -= 1
                window.setFrame(nudge, display: false, animate: false)
                window.setFrame(targetFrame, display: true, animate: false)
            }
            if let frameView = contentView.superview {
                refreshChrome(in: frameView, excluding: contentView)
                window.updateConstraintsIfNeeded()
                frameView.layoutSubtreeIfNeeded()
            }
            window.display()
            CATransaction.commit()
            window.invalidateShadow()
        }

        @MainActor
        private static func refreshChrome(in view: NSView, excluding contentView: NSView) {
            view.needsUpdateConstraints = true
            view.needsLayout = true
            view.needsDisplay = true
            view.layer?.setNeedsLayout()
            view.layer?.setNeedsDisplay()
            for subview in view.subviews where subview !== contentView {
                refreshChrome(in: subview, excluding: contentView)
            }
        }
    }

    func makeNSView(context: Context) -> HelperView {
        let view = HelperView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ view: HelperView, context: Context) {
        view.onWindow = onWindow
        guard height > 0 else { return }
        let previous = view.latestHeight
        guard abs(height - previous) > 0.5 else { return }
        view.latestHeight = height
        view.scheduleSync(forceShrinkRefresh: previous > 0 && height + 0.5 < previous)
    }
}
