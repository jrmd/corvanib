import SwiftUI

enum LivePreviewFormatter {
    /// Trims and flattens a partial transcript to its latest readable tail so SwiftUI layout stays fast
    /// even across 15–30 minute dictations.
    static func displayText(_ transcript: String, maxCharacters: Int = 140) -> String {
        let flat = transcript
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard flat.count > maxCharacters else { return flat }
        return "…" + String(flat.suffix(maxCharacters))
    }
}

/// Subtle single-line live transcript preview rendered inside the listening overlay.
struct LivePreviewLine: View {
    let text: String
    var fontSize: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            Text(text)
                .font(.system(size: fontSize, weight: .regular))
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentTransition(.numericText(countsDown: false))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: text)
        }
        .transition(.opacity)
    }
}
