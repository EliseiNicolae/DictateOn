import Accelerate
import Foundation

/// Brings one stretch of mono microphone audio to the 16 kHz the speech models take, one capture callback at a time.
///
/// A low-pass filter (windowed sinc, Kaiser window) removes what 16 kHz cannot hold before the rate drops. Without
/// it, sound above 8 kHz folds back into the band the model hears: at 48 kHz, keeping every third sample turns 9 kHz
/// into 7 kHz, and the hiss of the microphone and the top of "s", "f" and "th" land on the speech.
///
/// Each output sample is made from input up to its own position, so the output runs `delaySeconds` behind the input
/// and, after every callback, is as long as the input allows: nothing waits for later input and nothing is left to
/// flush at the end. A stretch starts as if its first sample had been sounding before it, so a stretch that begins
/// mid-word (after a mute) has no step for the filter to ring on. 16 kHz input passes through unchanged.
nonisolated struct StreamingResampler {
    static let targetRate = 16_000.0
    /// Half the filter's length, and how far the output lags the input.
    static let delaySeconds = 0.00_225
    /// The filter's edge as a share of the lower rate's Nyquist frequency: 7.76 kHz when the rate drops to 16 kHz.
    static let cutoffShare = 0.97
    /// Kaiser window shape for about 70 dB of attenuation past the filter's edge.
    static let kaiserBeta = 6.76
    /// Filter phases per input sample. A position is rounded down to one of them, under 25 ns at 44.1 kHz.
    static let phases = 1024

    let sourceRate: Double
    /// Input samples per output sample.
    private let step: Double
    /// Taps on each side of an output sample's centre, in input samples.
    private let halfWidth: Int
    /// Twice the filter's edge over the input rate.
    private let normalizedCutoff: Double
    private var weightsByPhase: [Int: [Float]] = [:]
    /// Input from `historyStart` on, `received - historyStart` samples. Indexes below 0 hold the lead-in.
    private var history: [Float] = []
    private var historyStart = 0
    private var received = 0
    private var produced = 0

    init(sourceRate: Double) {
        self.sourceRate = sourceRate
        self.step = sourceRate / Self.targetRate
        self.halfWidth = max(1, Int((sourceRate * Self.delaySeconds).rounded(.up)))
        self.normalizedCutoff = Self.cutoffShare * min(sourceRate, Self.targetRate) / sourceRate
    }

    /// The 16 kHz samples the input so far completes.
    mutating func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        guard self.sourceRate != Self.targetRate else { return samples }
        if self.received == 0 {
            self.history = [Float](repeating: samples[0], count: 2 * self.halfWidth)
            self.historyStart = -2 * self.halfWidth
        }
        self.history.append(contentsOf: samples)
        self.received += samples.count

        let taps = 2 * self.halfWidth
        var output: [Float] = []
        output.reserveCapacity(Int(Double(samples.count) / self.step) + 2)
        while true {
            // The output sample's centre in the input, `halfWidth` samples behind its own position.
            let centre = Double(self.produced) * self.step - Double(self.halfWidth)
            let base = Int(centre.rounded(.down))
            // The newest tap, `base + halfWidth`, is at most the output's own position.
            guard base + self.halfWidth < self.received else { break }
            let phase = min(Self.phases - 1, Int((centre - Double(base)) * Double(Self.phases)))
            let weights = self.weights(phase: phase)
            let first = base - self.halfWidth + 1 - self.historyStart
            var value: Float = 0
            self.history.withUnsafeBufferPointer { input in
                weights.withUnsafeBufferPointer { weight in
                    guard let inputStart = input.baseAddress, let weightStart = weight.baseAddress else { return }
                    vDSP_dotpr(inputStart + first, 1, weightStart, 1, &value, vDSP_Length(taps))
                }
            }
            output.append(value)
            self.produced += 1
        }

        // Input that no later output reaches, dropped in batches.
        let nextCentre = Double(self.produced) * self.step - Double(self.halfWidth)
        let unneeded = Int(nextCentre.rounded(.down)) - self.halfWidth + 1 - self.historyStart
        if unneeded >= 4096 {
            self.history.removeFirst(unneeded)
            self.historyStart += unneeded
        }
        return output
    }

    /// The taps for an output sample whose centre lies `phase / phases` of a sample after its `base` input sample,
    /// oldest first, summing to 1 so that a steady signal keeps its level.
    private mutating func weights(phase: Int) -> [Float] {
        if let cached = self.weightsByPhase[phase] {
            return cached
        }
        let fraction = Double(phase) / Double(Self.phases)
        let edge = Double(self.halfWidth) + 1
        let windowScale = 1 / Self.besselI0(Self.kaiserBeta)
        let weights = (0..<(2 * self.halfWidth)).map { tap -> Double in
            let distance = fraction + Double(self.halfWidth - 1 - tap)
            let x = Double.pi * self.normalizedCutoff * distance
            let sinc = x == 0 ? 1 : sin(x) / x
            let ratio = distance / edge
            return sinc * Self.besselI0(Self.kaiserBeta * (1 - ratio * ratio).squareRoot()) * windowScale
        }
        let sum = weights.reduce(0, +)
        let normalized = weights.map { Float($0 / sum) }
        self.weightsByPhase[phase] = normalized
        return normalized
    }

    /// The modified Bessel function of the first kind, order 0, for the Kaiser window.
    private static func besselI0(_ x: Double) -> Double {
        let half = x / 2
        var sum = 1.0
        var term = 1.0
        for k in 1...50 {
            let factor = half / Double(k)
            term *= factor * factor
            sum += term
            if term < sum * 1e-15 {
                break
            }
        }
        return sum
    }
}
