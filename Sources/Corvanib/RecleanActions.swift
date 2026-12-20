import AppKit
import CorvanibCore
import SwiftUI

// MARK: - Settings › Models: Language-Aware Clean-up Routing

struct LanguageRoutingSettingsRows: View {
    @ObservedObject var controller: AppController

    private var isNonEnglishLocale: Bool {
        Locale.preferredLanguages.first.map { !$0.lowercased().hasPrefix("en") } ?? false
    }

    private var routingSubtitle: String {
        if !controller.cleanupModel.isEnglishOnly {
            return String(
                localized: "Applies when using an English-only built-in clean-up model.",
                comment: "Subtitle for the language routing toggle when a custom clean-up model is active."
            )
        }
        if controller.useCustomCleanupFallback && controller.canUseCustomCleanupFallback {
            let customName = CleanupModel.custom.displayName
            return String(
                localized: "Routes non-English dictations to \(customName) instead of \(controller.cleanupModel.shortName).",
                comment: "Subtitle for the language routing toggle when a custom multilingual fallback is enabled."
            )
        }
        if controller.speechModel.supportsTranscriptModes {
            if controller.speechTranscriptMode == .clean {
                return String(
                    localized: "Skips English-only \(controller.cleanupModel.shortName) for other languages and keeps \(controller.speechModel.shortName)’s Clean output plus your dictionary.",
                    comment: "Subtitle for language routing when Cohere is already in Clean mode."
                )
            }
            return String(
                localized: "Skips English-only \(controller.cleanupModel.shortName) for other languages (keeping your dictionary), and uses \(controller.speechModel.shortName)’s Clean mode when a non-English language is selected.",
                comment: "Subtitle for language routing when Cohere is in Verbatim mode."
            )
        }
        return String(
            localized: "Detects non-English transcripts on your Mac and skips English-only \(controller.cleanupModel.shortName) instead of mangling them, while still applying your dictionary.",
            comment: "Subtitle for the language routing toggle."
        )
    }

    var body: some View {
        Toggle(isOn: $controller.autoRouteCleanupByLanguage) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Auto-route clean-up by language")
                Text(verbatim: routingSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if controller.autoRouteCleanupByLanguage && controller.cleanupModel.isEnglishOnly {
            if controller.canUseCustomCleanupFallback {
                Toggle(isOn: $controller.useCustomCleanupFallback) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label {
                            Text("Use \(CleanupModel.custom.displayName) for other languages")
                        } icon: {
                            Image(systemName: "arrow.turn.down.right")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        Text("Routes non-English dictations to your installed custom GGUF instead of skipping clean-up.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 20)
                    }
                    .padding(.leading, 12)
                }
            }
            if controller.speechModel.supportsTranscriptModes && controller.speechTranscriptMode == .verbatim && controller.speechLanguage == .auto {
                HStack(alignment: .center, spacing: 10) {
                    Label("Tip: \(controller.speechModel.shortName) has a built-in Clean mode that tidies all 14 languages during transcription.", systemImage: "globe")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Use Clean Mode") {
                        controller.speechTranscriptMode = .clean
                    }
                    .controlSize(.small)
                }
            } else if !controller.speechModel.supportsTranscriptModes && !controller.canUseCustomCleanupFallback && isNonEnglishLocale {
                Label("Corvanib Clean is English-only. Non-English dictations will keep your dictionary replacements, or you can add a multilingual custom GGUF above as a fallback.", systemImage: "globe")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Menu Bar: One-Action Last Dictation Controls

struct LastDictationQuickActions: View {
    @ObservedObject var controller: AppController

    private var alternatives: [CleanupModel] { controller.lastDictationRecleanAlternatives }
    private var rawShortcutLabel: String? {
        controller.pasteRawLast.isEmpty ? nil : ShortcutLabel.name(of: controller.pasteRawLast)
    }

    var body: some View {
        if controller.lastDictationHasDistinctRaw {
            RecleanMenuRow(
                symbol: "waveform",
                title: controller.outputMode == .paste
                    ? String(localized: "Paste Raw Transcript", comment: "Menu action to paste the uncleaned raw transcript of the last dictation.")
                    : String(localized: "Copy Raw Transcript", comment: "Menu action to copy the uncleaned raw transcript of the last dictation."),
                subtitle: controller.lastDictationRaw.map { "“\($0.replacingOccurrences(of: "\n", with: " "))”" },
                shortcut: rawShortcutLabel,
                enabled: !controller.isRecleaning && !controller.isDictating
            ) {
                controller.useRawLastDictation(fromMenu: true)
            }
        }
        if let primary = alternatives.first {
            RecleanPrimaryMenuRow(
                controller: controller,
                primary: primary,
                others: Array(alternatives.dropFirst())
            )
        }
    }
}

private struct RecleanPrimaryMenuRow: View {
    @ObservedObject var controller: AppController
    let primary: CleanupModel
    let others: [CleanupModel]
    @State private var hovering = false

    private var enabled: Bool {
        !controller.isRecleaning && !controller.isDictating && !controller.isPreparing
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                controller.recleanLastDictation(using: primary, fromMenu: true)
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    if controller.isRecleaning {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 18, height: 16)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                            .padding(.top, 1)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(controller.isRecleaning
                             ? String(localized: "Re-cleaning…", comment: "Menu row status while re-cleaning the last dictation.")
                             : String(localized: "Re-clean with \(primary.shortName)", comment: "One-click menu action to re-clean the last dictation with another installed model."))
                            .font(.system(size: 13.5))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(controller.outputMode == .paste
                             ? "Re-runs clean-up on the raw transcript and pastes"
                             : "Re-runs clean-up on the raw transcript and copies")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)

            if !others.isEmpty {
                Menu {
                    ForEach(others) { model in
                        Button("Re-clean with \(model.shortName)") {
                            controller.recleanLastDictation(using: model, fromMenu: true)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(!enabled)
                .padding(.trailing, 6)
                .help("Choose another installed clean-up model")
                .accessibilityLabel("More clean-up models")
            }
        }
        .background(hovering && enabled ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .opacity(enabled ? 1 : 0.45)
        .onHover { hovering = $0 }
    }
}

private struct RecleanMenuRow: View {
    let symbol: String
    let title: String
    var subtitle: String?
    var shortcut: String?
    var enabled = true
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title).font(.system(size: 13.5)).foregroundStyle(.primary)
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 8)
                if let shortcut {
                    Text(shortcut).font(.system(size: 12.5)).foregroundStyle(.tertiary).padding(.top, 1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering && enabled ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .onHover { hovering = $0 }
    }
}

// MARK: - History Flyout: Metadata Badge & Per-Row Re-clean Control

struct HistoryEntryMetadataLabel: View {
    let entry: DictationHistoryEntry

    private var label: String? {
        if let model = entry.cleanupModel {
            return model.shortName
        }
        if entry.cleanupSkippedReason != nil {
            return String(localized: "Language routed", comment: "Short metadata badge in dictation history when language routing skipped or handled clean-up.")
        }
        if entry.isRaw {
            return String(localized: "Raw", comment: "Short metadata badge in dictation history when an entry is uncleaned raw text.")
        }
        return nil
    }

    var body: some View {
        if let label {
            Text(verbatim: "· \(label)")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .help(entry.cleanupSkippedReason ?? label)
        }
    }
}

struct HistoryRowRecleanButton: View {
    let alternatives: [CleanupModel]
    let disabled: Bool
    let onReclean: (CleanupModel) -> Void

    var body: some View {
        if alternatives.count == 1, let target = alternatives.first {
            Button {
                onReclean(target)
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .help("Re-clean with \(target.shortName) (⌥-click to paste)")
            .accessibilityLabel("Re-clean with \(target.shortName)")
            .accessibilityHint("Re-cleans this dictation using \(target.shortName)")
        } else if alternatives.count > 1 {
            Menu {
                ForEach(alternatives) { model in
                    Button("Re-clean with \(model.shortName)") {
                        onReclean(model)
                    }
                }
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 20)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(disabled)
            .help("Re-clean with another installed model")
            .accessibilityLabel("Re-clean dictation")
        }
    }
}

// MARK: - Floating Companion: Post-Dictation Quick Actions & Context Menu

struct FloatingPillPastedActions: View {
    @ObservedObject var controller: AppController
    let suppressClick: () -> Bool

    private var primaryRecleanModel: CleanupModel? {
        controller.lastDictationRecleanAlternatives.first
    }

    var body: some View {
        let canUseRaw = controller.lastDictationHasDistinctRaw
        if canUseRaw || primaryRecleanModel != nil {
            HStack(spacing: 4) {
                if canUseRaw {
                    PillQuickIconButton(
                        symbol: "waveform",
                        help: String(localized: "Use raw transcript", comment: "Tooltip on the floating companion quick action to replace with the raw transcript."),
                        accessibilityLabel: String(localized: "Use Raw Transcript", comment: "Accessibility label for the floating companion Use Raw quick action.")
                    ) {
                        guard !suppressClick() else { return }
                        controller.useRawLastDictation(fromMenu: false)
                    }
                    .disabled(controller.isRecleaning || controller.isDictating)
                }
                if let model = primaryRecleanModel {
                    PillQuickIconButton(
                        symbol: "arrow.triangle.2.circlepath",
                        help: String(localized: "Re-clean with \(model.shortName)", comment: "Tooltip on the floating companion quick action to re-clean the last dictation with an alternative model."),
                        accessibilityLabel: String(localized: "Re-clean with \(model.shortName)", comment: "Accessibility label for the floating companion Re-clean quick action.")
                    ) {
                        guard !suppressClick() else { return }
                        controller.recleanLastDictation(using: model, fromMenu: false)
                    }
                    .disabled(controller.isRecleaning || controller.isDictating)
                }
            }
        }
    }
}

private struct PillQuickIconButton: View {
    let symbol: String
    let help: String
    let accessibilityLabel: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(hovering ? Color.white.opacity(0.22) : Color.white.opacity(0.10))
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(hovering ? 0.98 : 0.78))
            }
            .frame(width: 24, height: 24)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Builds right-click `NSMenuItem`s for the Floating Companion to revert to raw or re-clean the last dictation.
@MainActor
enum FloatingPillRecleanMenu {
    static func appendItems(
        to menu: NSMenu,
        controller: AppController,
        target: AnyObject,
        useRawAction: Selector,
        recleanAction: Selector
    ) {
        if controller.lastDictationHasDistinctRaw {
            let rawItem = NSMenuItem(
                title: controller.outputMode == .paste
                    ? String(localized: "Paste Raw Transcript", comment: "Floating companion context menu item to paste the uncleaned raw transcript.")
                    : String(localized: "Use Raw Transcript", comment: "Floating companion context menu item to copy the uncleaned raw transcript."),
                action: useRawAction,
                keyEquivalent: ""
            )
            rawItem.target = target
            rawItem.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
            rawItem.isEnabled = !controller.isRecleaning && !controller.isDictating
            menu.addItem(rawItem)
        }

        let alternatives = controller.lastDictationRecleanAlternatives
        let enabled = !controller.isRecleaning && !controller.isDictating && !controller.isPreparing
        if alternatives.count == 1, let model = alternatives.first {
            let item = NSMenuItem(
                title: String(localized: "Re-clean with \(model.shortName)", comment: "Floating companion context menu item to re-clean the last dictation with another installed model."),
                action: recleanAction,
                keyEquivalent: ""
            )
            item.target = target
            item.representedObject = model.rawValue
            item.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
            item.isEnabled = enabled
            menu.addItem(item)
        } else if alternatives.count > 1 {
            let submenuItem = NSMenuItem(
                title: String(localized: "Re-clean Last Dictation", comment: "Floating companion context menu submenu to pick a clean-up model for re-cleaning."),
                action: nil,
                keyEquivalent: ""
            )
            submenuItem.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
            submenuItem.isEnabled = enabled
            let submenu = NSMenu()
            for model in alternatives {
                let item = NSMenuItem(title: model.shortName, action: recleanAction, keyEquivalent: "")
                item.target = target
                item.representedObject = model.rawValue
                item.isEnabled = enabled
                submenu.addItem(item)
            }
            submenuItem.submenu = submenu
            menu.addItem(submenuItem)
        }
    }
}
