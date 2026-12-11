import Foundation

/// Temporary switches for settling how long a recording goes on after Stop (`RecordingTail`), set from Terminal and
/// read at every Stop. Both are off unless set; remove this file and its three uses in `ASRService` once the length
/// is settled.
///
///     defaults write com.fluidminimal.app StopTailMilliseconds -int 100     (0 turns the wait off)
///     defaults write com.fluidminimal.app StopTailCaptureEnabled -bool YES
///
/// With capture on, every dictation goes on for `captureSeconds` after Stop and its audio is written, with where Stop
/// came and the text it gave, to `~/Library/Logs/Fluid/StopCaptures`, so the same recordings can be cut at other
/// lengths and transcribed again. Nothing is written otherwise.
nonisolated enum StopTailDiagnostics {
    static let captureSeconds: TimeInterval = 0.45

    static var isCapturing: Bool {
        UserDefaults.standard.bool(forKey: "StopTailCaptureEnabled")
    }

    static var overrideSeconds: TimeInterval? {
        guard UserDefaults.standard.object(forKey: "StopTailMilliseconds") != nil else { return nil }
        return Double(min(1000, max(0, UserDefaults.standard.integer(forKey: "StopTailMilliseconds")))) / 1000
    }

    /// How loud the end of a recording was, for the log: each 20 ms frame from 0.7 s before Stop to the end, in dB
    /// against the recording's loud frames (0 is the speaker's usual loudness). `[` is where the keys that stop the
    /// recording began to be pressed, `|` where Stop came. Loudness only: nothing of what was said can be read from it.
    static func levels(samples: [Float], samplesAtStop: Int, shortcutStartSample: Int?) -> String {
        let kept = Array(samples.suffix(RecordingTail.contextSamples))
        let dropped = samples.count - kept.count
        let detector = SpeechPauseDetector(samples: kept)
        guard let loud = detector.loudLevel, !detector.levels.isEmpty else { return "Stop levels: no speech" }
        let frame = SpeechPauseDetector.frameSamples
        let stopFrame = max(0, samplesAtStop - dropped) / frame
        let shortcutFrame = shortcutStartSample.map { max(0, $0 - dropped) / frame }
        let first = max(0, min(stopFrame, shortcutFrame ?? stopFrame) - 35)
        var parts: [String] = []
        for index in first..<detector.levels.count {
            if index == shortcutFrame { parts.append("[") }
            if index == stopFrame { parts.append("|") }
            parts.append(String(Int((20 * log10(max(detector.levels[index], 0.000_001) / loud)).rounded())))
        }
        if stopFrame >= detector.levels.count { parts.append("|") }
        return String(
            format: "Stop levels, dB against loud %.4f (speech from %d dB, voice from %d dB): %@",
            loud,
            Int((20 * log10((detector.speechLevel ?? loud) / loud)).rounded()),
            Int((20 * log10(RecordingTail.voiceShareOfLoudFrames)).rounded()),
            parts.joined(separator: " ")
        )
    }

    /// Writes the last 30 s of a recording as a 16-bit WAV with a JSON file beside it.
    static func save(samples: [Float], samplesAtStop: Int, shortcutStartSample: Int?, speakerWasTalking: Bool, text: String) {
        let kept = Array(samples.suffix(RecordingTail.contextSamples))
        let dropped = samples.count - kept.count
        Task.detached(priority: .utility) {
            do {
                let folder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Logs/Fluid/StopCaptures", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
                let base = folder.appendingPathComponent(formatter.string(from: Date()))

                var wav = Data()
                func append<T: FixedWidthInteger>(_ value: T) {
                    withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
                }
                let dataBytes = UInt32(kept.count * 2)
                wav.append(contentsOf: Array("RIFF".utf8))
                append(36 + dataBytes)
                wav.append(contentsOf: Array("WAVEfmt ".utf8))
                append(UInt32(16))
                append(UInt16(1))
                append(UInt16(1))
                append(UInt32(16_000))
                append(UInt32(32_000))
                append(UInt16(2))
                append(UInt16(16))
                wav.append(contentsOf: Array("data".utf8))
                append(dataBytes)
                for sample in kept {
                    append(Int16(max(-1, min(1, sample)) * 32_767))
                }
                try wav.write(to: base.appendingPathExtension("wav"))

                var info: [String: Any] = [
                    "sampleRate": 16_000,
                    "samples": kept.count,
                    "samplesAtStop": samplesAtStop - dropped,
                    "speakerWasTalking": speakerWasTalking,
                    "text": text,
                ]
                if let shortcutStartSample {
                    info["shortcutStartSample"] = shortcutStartSample - dropped
                }
                try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys])
                    .write(to: base.appendingPathExtension("json"))
            } catch {
                DebugLogger.shared.warning("Stop capture was not saved: \(error.localizedDescription)", source: "ASRService")
            }
        }
    }
}
