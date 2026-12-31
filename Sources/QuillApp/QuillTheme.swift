import AppKit
import CorvanibCore
import SwiftUI

// MARK: - Design Tokens (subset mirrored for Quill.app without pulling MurderModeView)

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

    static func formatSidebarTime(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) || cal.isDateInYesterday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

// MARK: - Lightweight IPC-Backed Git Sync Sidebar Button

/// Quiet circular Git Sync status & manual trigger button backed by `WorkspaceGitSyncState`
/// synced from `Corvanib.app` over IPC.
struct RemoteGitSyncSidebarButton: View {
    let state: WorkspaceGitSyncState
    let onSyncNow: () -> Void
    @State private var isHovered = false

    private var dotColor: Color? {
        switch state.activity {
        case .disabled, .syncing:
            return nil
        case .error:
            return MurderUI.crimson
        case .offline, .pausedForActivity:
            return Color.corvanibAmber
        case .idle:
            if state.unresolvedConflictCount > 0 {
                return Color.corvanibAmber
            }
            return QuillUI.emerald
        }
    }

    private var iconColor: Color {
        switch state.activity {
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
                onSyncNow()
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(iconColor)
                        .symbolEffect(.rotate, options: .repeating, isActive: state.isSyncing)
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
            .disabled(state.isSyncing)
            .onHover { isHovered = $0 }
            .quillHoverTooltip(
                title,
                detail: state.tooltipDetail,
                alignment: .trailing
            )
            .accessibilityLabel(title)
        }
    }

    private func tooltipTitle(at date: Date) -> String {
        if case .idle = state.activity, state.unresolvedConflictCount == 0,
           let lastSyncedAt = state.lastSyncedAt {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            let rel = formatter.localizedString(for: lastSyncedAt, relativeTo: date)
            return String(localized: "Git Sync · Synced \(rel)", comment: "Hover tooltip title showing relative last sync time.")
        }
        return state.tooltipTitle
    }
}
