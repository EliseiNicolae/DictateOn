import Foundation

/// One local debug-log line that sums up how long a dictation took.
enum DictationPerformanceLogSummary {
    static func line(
        asrMilliseconds: Int?,
        readyMilliseconds: Int,
        outcome: String
    ) -> String {
        let asr = asrMilliseconds ?? -1
        let appOverhead = max(readyMilliseconds - max(asr, 0), 0)
        let slowest = asr >= appOverhead && asr >= 0 ? "asr" : "app_overhead"
        return "DICTATION_SUMMARY asrMs=\(asr) "
            + "appOverheadMs=\(appOverhead) readyMs=\(readyMilliseconds) "
            + "slowest=\(slowest) outcome=\(outcome)"
    }
}
