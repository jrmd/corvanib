import Foundation
import CorvanibCore

extension AppController {
    /// Elapsed speaking seconds for the active listening session, captured right before transcription begins.
    func currentSpeakingDuration(now: Date = Date()) -> TimeInterval {
        guard status == .listening, let startedAt = listeningStartedAt else { return 0 }
        let elapsed = now.timeIntervalSince(startedAt)
        guard elapsed.isFinite else { return 0 }
        return min(DictationPipeline.maximumDuration, max(0, elapsed))
    }

    /// Records aggregate word count and speaking time when local stats are opted in.
    /// Never stores or logs transcript content.
    func recordDictationStats(text: String, speakingDuration: TimeInterval) {
        guard stats.isEnabled else { return }
        let words = DictationStats.wordCount(in: text)
        guard words > 0 else { return }
        stats.record(wordCount: words, speakingDuration: speakingDuration)
    }
}
