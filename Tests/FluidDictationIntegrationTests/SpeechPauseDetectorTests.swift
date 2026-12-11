@testable import Roger_That_Debug
import Foundation
import XCTest

final class SpeechPauseDetectorTests: XCTestCase {
    private func tone(_ seconds: Double, level: Float) -> [Float] {
        (0..<Int(seconds * 16_000)).map { level * Float(sin(2 * Double.pi * 220 * Double($0) / 16_000)) }
    }

    private func speech(_ seconds: Double) -> [Float] {
        self.tone(seconds, level: 0.1)
    }

    private func quiet(_ seconds: Double) -> [Float] {
        self.tone(seconds, level: 0.0008)
    }

    func testQuietAfterSpeechIsAPauseOnlyOnceItHasLasted() {
        XCTAssertTrue(SpeechPauseDetector(samples: self.speech(1) + self.quiet(0.3)).endsInPause)
        XCTAssertFalse(SpeechPauseDetector(samples: self.speech(1) + self.quiet(0.2)).endsInPause)
        XCTAssertFalse(SpeechPauseDetector(samples: self.speech(1)).endsInPause)
    }

    func testATranscriptMadeWellIntoTheQuietHoldsEverythingSaid() {
        let detector = SpeechPauseDetector(samples: self.speech(1) + self.quiet(0.6))
        // 300 ms into the quiet: the soft end of the last word is in it.
        XCTAssertTrue(detector.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: false))
        // Before the end of the last word is too early.
        XCTAssertFalse(detector.nothingSaid(afterTranscriptOf: 14_400, ignoringKeyClick: false))
    }

    func testSpeechAfterTheTranscriptIsHeardEvenWhenSoft() {
        let earlier = self.speech(1) + self.quiet(0.5)
        let loudLater = SpeechPauseDetector(samples: earlier + self.speech(0.3) + self.quiet(0.4))
        XCTAssertFalse(loudLater.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: false))
        // A word at a sixth of the usual loudness still counts.
        let softLater = SpeechPauseDetector(samples: earlier + self.tone(0.3, level: 0.016) + self.quiet(0.4))
        XCTAssertFalse(softLater.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: false))
        XCTAssertTrue(softLater.endsInPause)
    }

    func testKeyClicksAreNotSpeechButAShortWordIs() {
        let said = self.speech(1) + self.quiet(0.6)
        // Two clicks of 40 ms, louder than the speech, as when pressing a modifier and then the key.
        let clicks = self.tone(0.04, level: 0.3) + self.quiet(0.2) + self.tone(0.04, level: 0.3)
        let clicked = SpeechPauseDetector(samples: said + clicks)
        XCTAssertTrue(clicked.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: false))
        XCTAssertTrue(clicked.endsInPause)
        // A word of 100 ms after the transcript, even soft, is speech.
        let word = SpeechPauseDetector(samples: said + self.tone(0.1, level: 0.02) + self.quiet(0.2))
        XCTAssertFalse(word.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: false))
        // A click right at the end is left out when asked, even a long one.
        let longClick = SpeechPauseDetector(samples: said + self.tone(0.08, level: 0.3))
        XCTAssertTrue(longClick.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: true))
        XCTAssertFalse(longClick.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: false))
    }

    func testTheSoundOfTheStopShortcutIsLeftOut() {
        // Modifier down 240 ms before the end, then the key: two thuds of 100 ms each, louder than the voice.
        let said = self.speech(1) + self.quiet(0.6)
        let keys = self.tone(0.1, level: 0.3) + self.quiet(0.04) + self.tone(0.1, level: 0.3)
        let detector = SpeechPauseDetector(samples: said + keys)
        XCTAssertFalse(detector.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: true))
        XCTAssertTrue(detector.nothingSaid(afterTranscriptOf: 20_800, before: said.count))
        // Speech before the keys still counts.
        let spoke = SpeechPauseDetector(samples: said + self.speech(0.3) + keys)
        XCTAssertFalse(spoke.nothingSaid(afterTranscriptOf: 20_800, before: said.count + 4800))
    }

    @MainActor
    func testTheStopShortcutStartsAtItsFirstKeyEvenOnceReleased() {
        StopShortcutTiming.resetForTesting()
        defer { StopShortcutTiming.resetForTesting() }
        XCTAssertNil(StopShortcutTiming.pressStart(before: 10))
        // Command down at 9.80, the key down at 9.85, Command up at 9.95, the key up (Stop) at 10.
        StopShortcutTiming.note(flags: .maskCommand, at: 9.80)
        StopShortcutTiming.note(flags: [.maskCommand, .maskShift], at: 9.82)
        StopShortcutTiming.noteShortcutDown(at: 9.85)
        StopShortcutTiming.note(flags: [], at: 9.95)
        XCTAssertEqual(StopShortcutTiming.pressStart(before: 10), 9.80)
        // A modifier pressed long before does not count; the key does.
        StopShortcutTiming.note(flags: .maskCommand, at: 20)
        StopShortcutTiming.note(flags: [], at: 20.1)
        StopShortcutTiming.noteShortcutDown(at: 22.7)
        XCTAssertEqual(StopShortcutTiming.pressStart(before: 23), 22.7)
        // Caps Lock is not a modifier being pressed.
        StopShortcutTiming.note(flags: .maskAlphaShift, at: 30)
        XCTAssertNil(StopShortcutTiming.pressStart(before: 30.2))
        // 0.25 s before a recording of 4 s that ended at uptime 20.
        XCTAssertEqual(StopShortcutTiming.sample(atUptime: 19.75, recordingEndedAt: 20, sampleCount: 64_000), 60_000)
        XCTAssertEqual(StopShortcutTiming.sample(atUptime: 10, recordingEndedAt: 20, sampleCount: 64_000), 0)
    }

    func testTheEndOfTheLastWordMustBeWellBeforeTheTranscript() {
        let detector = SpeechPauseDetector(samples: self.speech(1) + self.quiet(0.6))
        // Made 200 ms after the last word ended: the few loud frames left in the check are the word's end, not a word.
        XCTAssertTrue(detector.nothingSaid(afterTranscriptOf: 19_200, ignoringKeyClick: false))
        // Made 100 ms after: too close.
        XCTAssertFalse(detector.nothingSaid(afterTranscriptOf: 17_600, ignoringKeyClick: false))
    }

    func testAQuietMicrophoneStillHasPauses() {
        // Speech at about -37 dBFS over a room at -65 dBFS.
        let detector = SpeechPauseDetector(samples: self.tone(1, level: 0.02) + self.tone(0.6, level: 0.0008))
        XCTAssertNotNil(detector.speechLevel)
        XCTAssertTrue(detector.endsInPause)
        XCTAssertTrue(detector.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: false))
    }

    func testARecordingWithoutClearSpeechIsNeverJudgedQuiet() {
        let detector = SpeechPauseDetector(samples: self.tone(2, level: 0.003))
        XCTAssertNil(detector.speechLevel)
        XCTAssertFalse(detector.endsInPause)
        XCTAssertFalse(detector.nothingSaid(afterTranscriptOf: 16_000, ignoringKeyClick: false))
    }

    func testLongSilenceAroundAShortPhraseDoesNotHideIt() {
        let detector = SpeechPauseDetector(samples: self.quiet(10) + self.speech(0.5) + self.quiet(10))
        XCTAssertNotNil(detector.speechLevel)
        XCTAssertTrue(detector.endsInPause)
        XCTAssertFalse(detector.nothingSaid(afterTranscriptOf: 160_000, ignoringKeyClick: false))
        XCTAssertTrue(detector.nothingSaid(afterTranscriptOf: 176_000, ignoringKeyClick: false))
    }

    func testARoomWithItsOwnNoiseStillHasPauses() {
        // Steady room noise 18 dB below the speech, before, between and after the words.
        let room = self.tone(0.5, level: 0.012)
        let detector = SpeechPauseDetector(samples: room + self.speech(1) + room + room)
        XCTAssertNotNil(detector.backgroundLevel)
        XCTAssertTrue(detector.endsInPause)
        XCTAssertTrue(detector.nothingSaid(afterTranscriptOf: 30_000, ignoringKeyClick: false))
        // A soft word in that room is still heard.
        let softWord = SpeechPauseDetector(samples: room + self.speech(1) + room + self.tone(0.3, level: 0.03) + room)
        XCTAssertFalse(softWord.nothingSaid(afterTranscriptOf: 30_000, ignoringKeyClick: false))
    }

    func testSoftSpeechIsNotTakenForTheRoom() {
        // No silence anywhere: loud speech, then soft speech whose loudness keeps moving, as speech does.
        var trailingOff: [Float] = []
        for index in 0..<30 {
            trailingOff += self.tone(0.02, level: index.isMultiple(of: 2) ? 0.03 : 0.009)
        }
        let detector = SpeechPauseDetector(samples: self.speech(1) + trailingOff)
        XCTAssertNil(detector.backgroundLevel)
        XCTAssertFalse(detector.endsInPause)
        XCTAssertFalse(detector.nothingSaid(afterTranscriptOf: 20_800, ignoringKeyClick: false))
    }

    /// Whole 20 ms frames of a tone.
    private func frames(_ count: Int, level: Float) -> [Float] {
        (0..<(count * SpeechPauseDetector.frameSamples)).map { level * Float(sin(2 * Double.pi * 220 * Double($0) / 16_000)) }
    }

    func testARecordingEndsAtOnceWhenTheSpeakerHadPaused() {
        let paused = RecordingTail(samples: self.frames(50, level: 0.1) + self.frames(15, level: 0.0008), shortcutStartSample: nil)
        XCTAssertFalse(paused.voiceWasGoing)
        // Nothing was said at all.
        XCTAssertFalse(RecordingTail(samples: self.frames(50, level: 0.0008), shortcutStartSample: nil).voiceWasGoing)
        XCTAssertFalse(RecordingTail(samples: [], shortcutStartSample: nil).voiceWasGoing)
    }

    func testARecordingGoesOnWhenTheSpeakerWasStillTalking() {
        XCTAssertTrue(RecordingTail(samples: self.frames(50, level: 0.1), shortcutStartSample: nil).voiceWasGoing)
        // Quiet for just under 100 ms is still the same word.
        let barely = RecordingTail(samples: self.frames(50, level: 0.1) + self.frames(4, level: 0.0008), shortcutStartSample: nil)
        XCTAssertTrue(barely.voiceWasGoing)
        // A word said at half the usual loudness is the voice too.
        let softer = self.frames(50, level: 0.1) + self.frames(20, level: 0.0008) + self.frames(10, level: 0.05)
        XCTAssertTrue(RecordingTail(samples: softer, shortcutStartSample: nil).voiceWasGoing)
    }

    func testSoftSoundsAfterTheLastWordAreNotTheVoice() {
        let said = self.frames(50, level: 0.1) + self.frames(20, level: 0.0008)
        // A breath or the hand reaching the keys: 200 ms at a tenth of the voice. The pause detector hears speech in
        // it, as it must; the recording still ends at once.
        let breath = said + self.frames(10, level: 0.01)
        XCTAssertFalse(SpeechPauseDetector(samples: breath).endsInPause)
        XCTAssertFalse(RecordingTail(samples: breath, shortcutStartSample: nil).voiceWasGoing)
        // A touch of the keyboard just before the key registers, loud but over in 60 ms.
        let touch = said + self.frames(3, level: 0.3)
        XCTAssertFalse(RecordingTail(samples: touch, shortcutStartSample: nil).voiceWasGoing)
    }

    func testTheSoundOfTheKeysIsNotTakenForTheVoice() {
        // Paused, then the stop shortcut: two thuds of 100 ms, louder than the voice.
        let said = self.frames(50, level: 0.1) + self.frames(15, level: 0.0008)
        let keys = self.frames(5, level: 0.3) + self.frames(2, level: 0.0008) + self.frames(5, level: 0.3)
        XCTAssertFalse(RecordingTail(samples: said + keys, shortcutStartSample: said.count).voiceWasGoing)
        // Without knowing where the keys began, thuds that long would pass for a word.
        XCTAssertTrue(RecordingTail(samples: said + keys, shortcutStartSample: nil).voiceWasGoing)
    }

    func testAudioMayArriveInPiecesOfAnySize() {
        let samples = self.speech(0.7) + self.quiet(0.45)
        var pieces = SpeechPauseDetector()
        var start = 0
        for size in [1, 319, 320, 321, 4000, 777, 100_000] where start < samples.count {
            let end = min(samples.count, start + size)
            pieces.append(Array(samples[start..<end]))
            start = end
        }
        let whole = SpeechPauseDetector(samples: samples)
        XCTAssertEqual(pieces.levels, whole.levels)
        XCTAssertEqual(pieces.sampleCount, samples.count)
    }
}
