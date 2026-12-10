import SwiftUI
import CorvanibCore

/// Settings › General section for opt-in, on-device dictation statistics.
struct StatsSettingsSection: View {
    @ObservedObject var stats: DictationStatsStore
    @State private var confirmReset = false

    private var baselineOptions: [Int] {
        let current = Int(stats.baselineTypingWPM.rounded())
        var options = DictationStats.baselineWPMOptions
        if !options.contains(current) {
            options.append(current)
            options.sort()
        }
        return options
    }

    private var baselineBinding: Binding<Int> {
        Binding(
            get: { Int(stats.baselineTypingWPM.rounded()) },
            set: { stats.baselineTypingWPM = Double($0) }
        )
    }

    var body: some View {
        let now = Date()
        let week = stats.last7Days(endingOn: now)
        let allTime = stats.stats.allTime
        let series = stats.dailySeries(lastDays: 7, endingOn: now)
        let saved = allTime.estimatedTimeSaved(baselineTypingWPM: stats.baselineTypingWPM)

        Section("Stats") {
            if let error = stats.persistenceError {
                StatsPersistenceBanner(message: error)
            }

            Toggle(isOn: $stats.isEnabled) {
                StatsSettingLabel(
                    title: "Keep local dictation stats",
                    subtitle: "Counts words and speaking time on your Mac only. Never stores transcripts, app names, or times of day."
                )
            }

            if stats.isEnabled {
                VStack(alignment: .leading, spacing: 10) {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                        spacing: 8
                    ) {
                        StatMetricCard(
                            title: "Words this week",
                            value: week.words.formatted(),
                            subtitle: sessionCountLabel(week.sessions, fallback: String(localized: "Last 7 days", comment: "Subtitle on weekly words card when no dictations were recorded this week."))
                        )
                        StatMetricCard(
                            title: "All-time words",
                            value: allTime.words.formatted(),
                            subtitle: sessionCountLabel(allTime.sessions, fallback: String(localized: "No dictations yet", comment: "Subtitle on all-time words card when no dictations have been recorded."))
                        )
                        StatMetricCard(
                            title: "Average WPM",
                            value: allTime.averageWPM.map { "\(Int($0.rounded()))" } ?? "—",
                            subtitle: String(localized: "Speaking pace", comment: "Subtitle on average WPM card.")
                        )
                        StatMetricCard(
                            title: "Estimated time saved",
                            value: saved > 0 ? "~\(DictationStats.formatDuration(saved))" : "—",
                            subtitle: String(localized: "vs \(Int(stats.baselineTypingWPM.rounded())) WPM typing", comment: "Subtitle on time saved card showing the baseline typing speed.")
                        )
                    }

                    SevenDaySparklineCard(points: series, weekWords: week.words)
                }
                .padding(.vertical, 2)

                LabeledContent {
                    Picker("Typing speed baseline", selection: baselineBinding) {
                        ForEach(baselineOptions, id: \.self) { wpm in
                            if wpm == Int(DictationStats.defaultBaselineTypingWPM) {
                                Text("\(wpm) WPM (Average)").tag(wpm)
                            } else {
                                Text("\(wpm) WPM").tag(wpm)
                            }
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                } label: {
                    StatsSettingLabel(
                        title: "Typing speed baseline",
                        subtitle: "Used to estimate time saved compared to typing by hand."
                    )
                }

                LabeledContent {
                    Button("Reset Stats…", role: .destructive) { confirmReset = true }
                        .controlSize(.small)
                        .disabled(!stats.hasData && stats.persistenceError == nil)
                } label: {
                    StatsSettingLabel(
                        title: "Reset local stats",
                        subtitle: "Deletes your saved word counts and speaking totals from this Mac."
                    )
                }
            } else if stats.hasData || stats.persistenceError != nil {
                LabeledContent {
                    Button("Reset Stats…", role: .destructive) { confirmReset = true }
                        .controlSize(.small)
                } label: {
                    StatsSettingLabel(
                        title: "Saved stats on this Mac",
                        subtitle: "Recording is off. Delete previously saved counters if you no longer want them stored."
                    )
                }
            }
        }
        .confirmationDialog("Reset local dictation stats?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset Stats", role: .destructive) { stats.reset() }
        } message: {
            Text("This permanently deletes your local stats file and resets all counters to zero.")
        }
    }

    private func sessionCountLabel(_ sessions: Int, fallback: String) -> String {
        guard sessions > 0 else { return fallback }
        return sessions == 1
            ? String(localized: "1 dictation", comment: "Singular dictation count on stats card.")
            : String(localized: "\(sessions.formatted()) dictations", comment: "Plural dictation count on stats card.")
    }
}

/// Subtle, compact one-line footer in the menu-bar popover shown only when local stats are enabled and non-empty.
struct MenuStatsFooter: View {
    @ObservedObject var stats: DictationStatsStore

    var body: some View {
        if stats.isEnabled, stats.hasData {
            let summary = footerText
            if !summary.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Divider().opacity(0.5).padding(.vertical, 6).padding(.horizontal, 4)
                    HStack(spacing: 6) {
                        Image(systemName: "chart.bar.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                        Text(verbatim: summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 1)
                    .padding(.bottom, 2)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var footerText: String {
        let week = stats.last7Days()
        if week.words > 0 {
            let wordsText = week.words == 1
                ? String(localized: "1 word this week", comment: "Menu footer singular weekly word count.")
                : String(localized: "\(week.words.formatted()) words this week", comment: "Menu footer plural weekly word count.")
            let saved = week.estimatedTimeSaved(baselineTypingWPM: stats.baselineTypingWPM)
            if saved >= 60 {
                let savedText = String(localized: "~\(DictationStats.formatDuration(saved)) saved", comment: "Menu footer estimated time saved, e.g. ~22 min saved.")
                return "\(wordsText) · \(savedText)"
            } else if saved > 0 {
                let savedText = String(localized: "<1 min saved", comment: "Menu footer estimated time saved when under one minute.")
                return "\(wordsText) · \(savedText)"
            }
            return wordsText
        }
        let all = stats.stats.totalWords
        guard all > 0 else { return "" }
        return all == 1
            ? String(localized: "1 word all time", comment: "Menu footer singular all-time word count.")
            : String(localized: "\(all.formatted()) words all time", comment: "Menu footer plural all-time word count.")
    }
}

// MARK: - Pieces

private struct StatsSettingLabel: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct StatMetricCard: View {
    let title: LocalizedStringKey
    let value: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 18, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(verbatim: subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(OB.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(OB.cardStroke, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

private struct SevenDaySparklineCard: View {
    let points: [DailyDictationPoint]
    let weekWords: Int

    private var maxWords: Int {
        max(1, points.map(\.words).max() ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Last 7 days")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: weekWords == 1
                     ? String(localized: "1 word", comment: "Singular word count in 7-day sparkline header.")
                     : String(localized: "\(weekWords.formatted()) words", comment: "Plural word count in 7-day sparkline header."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }

            HStack(alignment: .bottom, spacing: 8) {
                ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                    let isToday = index == points.count - 1
                    let fraction = point.words > 0 ? CGFloat(point.words) / CGFloat(maxWords) : 0
                    let barHeight: CGFloat = point.words > 0 ? max(6, 38 * fraction) : 3
                    let weekday = point.date.formatted(.dateTime.weekday(.abbreviated))
                    let wordLabel = point.words == 1
                        ? String(localized: "1 word", comment: "Singular word count for a single day in the 7-day sparkline.")
                        : String(localized: "\(point.words.formatted()) words", comment: "Plural word count for a single day in the 7-day sparkline.")

                    VStack(spacing: 4) {
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(point.words > 0 ? Color.corvanibAccent.opacity(isToday ? 0.95 : 0.65) : OB.track)
                            .frame(maxWidth: .infinity)
                            .frame(height: barHeight)
                        Text(verbatim: weekday)
                            .font(.system(size: 10, weight: isToday ? .semibold : .regular))
                            .foregroundStyle(isToday ? .primary : .tertiary)
                            .lineLimit(1)
                    }
                    .frame(height: 54)
                    .help(String(localized: "\(weekday): \(wordLabel)", comment: "Tooltip on a bar in the 7-day stats sparkline."))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "\(weekday), \(wordLabel)", comment: "VoiceOver label for a single day in the 7-day stats sparkline."))
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(OB.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(OB.cardStroke, lineWidth: 1))
    }
}

private struct StatsPersistenceBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(OB.amberText)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .font(.callout)
                .foregroundStyle(OB.amberText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.corvanibAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.corvanibAmber.opacity(0.25), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}
