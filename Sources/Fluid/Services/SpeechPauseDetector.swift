import Foundation

/// Tells from loudness alone whether anything was said after a given moment of a recording.
///
/// It exists so a transcript made while the speaker pauses can serve as the final one when Stop comes next. It leans
/// toward hearing speech: taking quiet for speech only costs one more transcription pass, while taking speech for
/// quiet would drop words. Speech is sound that lasts: a word keeps its loudness for a run of frames, while the click
/// of a key, a tap on the desk or a crackle of the room is over within a few.
nonisolated struct SpeechPauseDetector {
    /// 20 ms of 16 kHz audio.
    static let frameSamples = 320
    /// A frame counts as speech from this share of the recording's loud frames up (about 22 dB below them).
    static let speechShareOfLoudFrames: Float = 0.08
    /// In a room with its own noise, a frame counts as speech from this many times the room's loudness (8 dB above it),
    /// and never from more than this share of the loud frames (14 dB below them).
    static let speechOverBackground: Float = 2.5
    static let highestSpeechShareOfLoudFrames: Float = 0.2
    /// The room's loudness is read from a stretch this long (200 ms) whose frames stay within a factor of two.
    static let backgroundFrames = 10
    /// Frames below this carry no signal at all, like the first moments after capture starts; they say nothing of the room.
    static let noSignalLevel: Float = 0.0001
    /// A frame is clearly audible from this loudness (about -50 dBFS), so a quiet microphone still counts. With too few
    /// such frames nothing is judged quiet.
    static let minimumLoudLevel: Float = 0.003
    /// Loud frames in a row that make speech (80 ms). Fewer are a click or a crackle; even short words last longer.
    static let speechRunFrames = 4
    /// Quiet this long after speech is a pause (280 ms).
    static let pauseFrames = 14
    /// A transcript holds the soft end of the last word only if the quiet began this long before it was made (260 ms;
    /// at least 200 ms once the end of the word that may count as a click is left out).
    static let settledFrames = 13
    /// The very end of a finished recording may hold the click of the key that stopped it (80 ms).
    static let keyClickFrames = 4

    /// Loudness (RMS) of each whole frame so far.
    private(set) var levels: [Float] = []
    /// Samples given so far, whole frames or not.
    private(set) var sampleCount = 0
    private var pending: [Float] = []

    init() {}

    init(samples: [Float]) {
        self.append(samples)
    }

    mutating func append(_ samples: [Float]) {
        self.sampleCount += samples.count
        self.pending.append(contentsOf: samples)
        var start = 0
        while start + Self.frameSamples <= self.pending.count {
            var energy: Float = 0
            for sample in self.pending[start..<(start + Self.frameSamples)] {
                energy += sample * sample
            }
            self.levels.append((energy / Float(Self.frameSamples)).squareRoot())
            start += Self.frameSamples
        }
        self.pending.removeFirst(start)
    }

    /// The loudness of the recording's loud frames, or nil while it holds too few clearly audible frames.
    var loudLevel: Float? {
        let audible = self.levels.filter { $0 >= Self.minimumLoudLevel }.sorted()
        guard audible.count >= Self.settledFrames else { return nil }
        return audible[audible.count * 9 / 10]
    }

    /// The room's own loudness: the quietest steady stretch of the recording well below its loud frames. Speech is
    /// rarely steady for that long, and a steady stretch as loud as the speech is taken for speech, not for the room.
    /// Nil when the recording has no such stretch.
    var backgroundLevel: Float? {
        guard let loud = self.loudLevel, self.levels.count >= Self.backgroundFrames else { return nil }
        let ceiling = loud * Self.highestSpeechShareOfLoudFrames
        var quietest: Float?
        for start in 0...(self.levels.count - Self.backgroundFrames) {
            let stretch = self.levels[start..<(start + Self.backgroundFrames)]
            guard let low = stretch.min(), let high = stretch.max(), low >= Self.noSignalLevel, high <= 2 * low else { continue }
            let mean = stretch.reduce(0, +) / Float(Self.backgroundFrames)
            guard mean < ceiling else { continue }
            quietest = min(quietest ?? mean, mean)
        }
        return quietest
    }

    /// The loudness from which a frame counts as speech, or nil while the recording holds no clear speech. It is set
    /// against the clearly audible frames only, so long silences do not lower it, and it rises with the room's own
    /// loudness, but never close to the speech itself.
    var speechLevel: Float? {
        guard let loud = self.loudLevel else { return nil }
        let lowest = loud * Self.speechShareOfLoudFrames
        guard let background = self.backgroundLevel else { return lowest }
        return min(max(background * Self.speechOverBackground, lowest), loud * Self.highestSpeechShareOfLoudFrames)
    }

    /// Whether the speaker has just paused: the recording holds speech and its last `pauseFrames` hold none.
    var endsInPause: Bool {
        guard let speechLevel = self.speechLevel, self.levels.count >= Self.pauseFrames else { return false }
        return !self.hasSpeech(in: (self.levels.count - Self.pauseFrames)..<self.levels.count, above: speechLevel)
    }

    /// Whether a transcript of the first `transcribedSamples` samples holds everything said so far: no speech from
    /// `settledFrames` before that point to the end.
    /// - Parameter ignoringKeyClick: leaves out the very end, for a recording a key press just stopped.
    func nothingSaid(afterTranscriptOf transcribedSamples: Int, ignoringKeyClick: Bool) -> Bool {
        let keyClick = ignoringKeyClick ? Self.keyClickFrames * Self.frameSamples : 0
        return self.nothingSaid(afterTranscriptOf: transcribedSamples, before: self.sampleCount - keyClick)
    }

    /// The same, checking only up to `endSample`: the audio after it is known not to be speech, like the sound of the
    /// keys that stop the recording.
    func nothingSaid(afterTranscriptOf transcribedSamples: Int, before endSample: Int) -> Bool {
        guard let speechLevel = self.speechLevel else { return false }
        let first = max(0, transcribedSamples / Self.frameSamples - Self.settledFrames)
        let end = min(self.levels.count, max(0, endSample) / Self.frameSamples)
        guard first < end else { return false }
        return !self.hasSpeech(in: first..<end, above: speechLevel)
    }

    /// Where the voice stands just before `endSample`: how many frames have passed since speech was last heard
    /// (0 while it runs up to there), and whether the audio ends there in a loud stretch still too short to tell a
    /// word that is beginning from a click. Nil when nothing before `endSample` is speech.
    func speechState(before endSample: Int, speechLevel: Float) -> (framesSinceSpeech: Int, undecided: Bool)? {
        let end = min(self.levels.count, max(0, endSample) / Self.frameSamples)
        var run = 0
        var speechEnd: Int?
        for index in 0..<end {
            if self.levels[index] >= speechLevel {
                run += 1
                if run >= Self.speechRunFrames {
                    speechEnd = index + 1
                }
            } else {
                run = 0
            }
        }
        guard let speechEnd else { return nil }
        return (end - speechEnd, run > 0 && run < Self.speechRunFrames)
    }

    /// The loud stretches after a transcript, for logs: when each began, in seconds before the end of the recording,
    /// and how many frames it lasted. The latest eight.
    func loudRuns(afterTranscriptOf transcribedSamples: Int) -> String {
        guard let speechLevel = self.speechLevel else { return "none" }
        let first = max(0, transcribedSamples / Self.frameSamples - Self.settledFrames)
        guard first < self.levels.count else { return "none" }
        var runs: [String] = []
        var start: Int?
        for index in first...self.levels.count {
            let loud = index < self.levels.count && self.levels[index] >= speechLevel
            if loud, start == nil {
                start = index
            } else if !loud, let runStart = start {
                let before = Double((self.levels.count - runStart) * Self.frameSamples) / 16_000
                runs.append(String(format: "-%.2fs:%d", before, index - runStart))
                start = nil
            }
        }
        return runs.isEmpty ? "none" : runs.suffix(8).joined(separator: ",")
    }

    private func hasSpeech(in range: Range<Int>, above speechLevel: Float) -> Bool {
        var run = 0
        for level in self.levels[range] {
            run = level >= speechLevel ? run + 1 : 0
            if run >= Self.speechRunFrames {
                return true
            }
        }
        return false
    }
}
