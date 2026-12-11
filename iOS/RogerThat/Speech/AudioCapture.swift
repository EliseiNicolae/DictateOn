import Accelerate
import AVFoundation
#if DEBUG
import FluidAudio
#endif

/// The microphone as 16 kHz mono samples, the format the model reads. The engine can run with nobody listening, which
/// keeps the app alive in the background so the keyboard can start a dictation without opening it; samples are kept
/// only between `beginCollecting()` and `endCollecting()`.
final class AudioCapture: @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case noMicrophone

        var errorDescription: String? { "No microphone is available." }
    }

    private let engine = AVAudioEngine()
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let lock = NSLock()
    private var collected: [Float] = []
    private var collecting = false
    private var latestLevel: Float = 0
    private var converter: AVAudioConverter?
    private var observers: [NSObjectProtocol] = []
    #if DEBUG
    /// Debug builds only: with `ROGERTHAT_TEST_AUDIO=<audio file>` the file's samples replace the microphone's, at
    /// the pace the microphone delivers them (then silence), so the simulator can run a whole dictation.
    private let testSamples: [Float]? = ProcessInfo.processInfo.environment["ROGERTHAT_TEST_AUDIO"].flatMap {
        try? AudioConverter().resampleAudioFile(URL(fileURLWithPath: $0))
    }
    private var testPosition = 0
    #endif

    /// Main thread only.
    private(set) var isRunning = false
    /// Called on the main thread when iOS takes the microphone away (a phone call, Siri) or it stops for good.
    var onInterruption: (() -> Void)?

    init() {
        let center = NotificationCenter.default
        self.observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began
            else { return }
            self.teardown()
            self.onInterruption?()
        })
        self.observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: self.engine, queue: .main
        ) { [weak self] _ in
            // A headset came or went: the input format may differ, so start again with a new converter.
            guard let self, self.isRunning else { return }
            self.teardown()
            do { try self.start() } catch { self.onInterruption?() }
        })
    }

    deinit {
        self.observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Loudness of the latest buffer, 0 to about 1.
    var level: Float { self.lock.withLock { self.latestLevel } }

    func start() throws {
        guard !self.isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        // Mix with others so music keeps playing while the microphone waits for the keyboard.
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
        let input = self.engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.noMicrophone }
        self.converter = AVAudioConverter(from: format, to: self.target)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.receive(buffer)
        }
        self.engine.prepare()
        do {
            try self.engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.isRunning = true
    }

    func stop() {
        guard self.isRunning else { return }
        self.teardown()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func beginCollecting() {
        self.lock.withLock {
            self.collected.removeAll(keepingCapacity: true)
            self.collecting = true
            #if DEBUG
            self.testPosition = 0
            #endif
        }
    }

    /// The samples since the last drain.
    func drain() -> [Float] {
        self.lock.withLock {
            let samples = self.collected
            self.collected.removeAll(keepingCapacity: true)
            return samples
        }
    }

    /// Stops keeping samples and returns the ones not drained yet.
    func endCollecting() -> [Float] {
        self.lock.withLock {
            self.collecting = false
            let samples = self.collected
            self.collected = []
            return samples
        }
    }

    private func teardown() {
        self.engine.inputNode.removeTap(onBus: 0)
        self.engine.stop()
        self.isRunning = false
        self.lock.withLock { self.latestLevel = 0 }
    }

    /// Audio thread.
    private func receive(_ buffer: AVAudioPCMBuffer) {
        guard let converter = self.converter else { return }
        let ratio = self.target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: self.target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = output.floatChannelData?[0], output.frameLength > 0 else { return }
        let count = Int(output.frameLength)
        var samples = Array(UnsafeBufferPointer(start: channel, count: count))
        #if DEBUG
        if let test = self.testSamples {
            let end = min(test.count, self.testPosition + count)
            let slice = self.testPosition < end ? Array(test[self.testPosition..<end]) : []
            self.testPosition += count
            samples = slice + [Float](repeating: 0, count: count - slice.count)
        }
        #endif
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        self.lock.withLock {
            self.latestLevel = rms
            if self.collecting { self.collected.append(contentsOf: samples) }
        }
    }
}
