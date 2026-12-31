import SwiftUI

/// Minimal host-side Quill design tokens retained in `Corvanib.app` for `MenuContent.swift`
/// and `SyncSettingsView.swift`. The full Quill window UI lives in `Quill.app` (`Sources/QuillApp/`).
enum QuillUI {
    static let emerald = Color.corvanibGreen
    static let emeraldFill = Color.corvanibGreen.opacity(0.14)
}

extension View {
    func quillHoverTooltip(
        _ title: String,
        detail: String? = nil,
        shortcut: String? = nil,
        alignment: HorizontalAlignment = .center
    ) -> some View {
        let base: String
        if let detail, !detail.isEmpty {
            base = "\(title) — \(detail)"
        } else {
            base = title
        }
        let full = shortcut.map { $0.isEmpty ? base : "\(base) (\($0))" } ?? base
        return help(full)
    }
}
