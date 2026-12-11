import Foundation

/// Decides whether a recording goes on for a moment after Stop is asked for.
///
/// People press Stop as they finish their last word, and a microphone hands over sound a little late (the built-in
/// one about 50 ms), so a recording closed at the press ends before the press does, and the end of the word is lost
/// or clipped. When the voice was still going as the keys that stop the recording began to be pressed, the recording
/// goes on for `seconds`, which brings it up to the press itself. When the speaker had already paused, it ends at
/// once.
///
/// Every millisecond here is a millisecond before the text appears, and the speaker feels it: 135 ms (80 ms of
/// speech after the press) was reported as slow on 2026-12-10. The wait also has a fixed length. Following the voice
/// until it goes quiet does not work next to a keyboard: the keys of the shortcut, pressed and released beside a
/// laptop's microphone, sound for about a quarter of a second, well above the level of a quiet speaker, and kept
/// every recording open to the limit (seven stops out of seven that day).
nonisolated struct RecordingTail {
    /// The speaker had paused when this many frames (100 ms) before the keys hold no voice; the gaps inside a word
    /// are shorter.
    static let quietFrames = 5
    /// A frame holds the voice from this share of the recording's loud frames up (12 dB below them). Someone in the
    /// middle of a word is close to their usual loudness. The softer sounds that come once they have finished (a
    /// breath, the hand reaching the keyboard) count as speech for `SpeechPauseDetector`, which must never drop a
    /// soft word; here a wrong "had paused" only costs the last 50 ms of audio, and a wrong "still talking" makes
    /// every Stop slower.
    static let voiceShareOfLoudFrames: Float = 0.25
    /// How long a recording goes on after Stop: the delay of a built-in microphone (50 ms, and up to 10 ms more
    /// for the packet being filled), so that the recording ends where the speaker pressed.
    static let seconds: TimeInterval = 0.06
    /// Of a long recording only the end is looked at (30 s): enough to tell how loud this speaker is.
    static let contextSamples = 480_000

    /// Whether the speaker was still talking when the keys that stop the recording began to be pressed: their voice
    /// in the `quietFrames` before them.
    let voiceWasGoing: Bool

    /// - Parameters:
    ///   - samples: the end of the recording so far, 16 kHz.
    ///   - shortcutStartSample: where in `samples` the keys that stop the recording began to be pressed, nil when
    ///     none was held. The audio from there on may hold their sound, which says nothing of the voice.
    init(samples: [Float], shortcutStartSample: Int?) {
        let detector = SpeechPauseDetector(samples: samples)
        let end = min(max(0, shortcutStartSample ?? samples.count), samples.count)
        guard let loud = detector.loudLevel,
              let state = detector.speechState(before: end, speechLevel: loud * Self.voiceShareOfLoudFrames)
        else {
            self.voiceWasGoing = false
            return
        }
        self.voiceWasGoing = state.framesSinceSpeech < Self.quietFrames
    }
}
