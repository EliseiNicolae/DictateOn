@testable import Roger_That_Debug
import XCTest

final class StreamingResamplerTests: XCTestCase {
    /// Microphone rates seen on Macs and headsets, and one below 16 kHz.
    private let rates = [48_000.0, 44_100.0, 32_000.0, 24_000.0, 22_050.0, 8000.0]

    func testCallbackSizesDoNotChangeTheOutput() {
        for rate in self.rates {
            let input = self.noise(count: Int(rate * 2), seed: 7)
            var whole = StreamingResampler(sourceRate: rate)
            let expected = whole.process(input)
            var chunked = StreamingResampler(sourceRate: rate)
            var output: [Float] = []
            var offset = 0
            var sizes = [83, 517, 4096, 512, 1, 160, 9000].makeIterator()
            while offset < input.count {
                let size = sizes.next() ?? 512
                let end = min(input.count, offset + size)
                output += chunked.process(Array(input[offset..<end]))
                offset = end
            }
            XCTAssertEqual(output, expected, "Output depends on callback sizes at \(rate)")
            XCTAssertEqual(output.count, 32_000, accuracy: 1, "Two seconds should give 32,000 samples at \(rate)")
        }
    }

    func testSpeechBandPassesAndWhatWouldFoldIntoItIsRemoved() {
        for rate in [48_000.0, 44_100.0, 32_000.0] {
            // 1 kHz is speech; 9.5 kHz would fold to 6.5 kHz, onto speech, if the rate dropped unfiltered.
            let kept = self.level(ofTone: 1000, rate: rate)
            let folded = self.level(ofTone: 9500, rate: rate)
            XCTAssertEqual(kept, 1, accuracy: 0.01, "1 kHz level changed at \(rate)")
            XCTAssertLessThan(folded, 0.001, "9.5 kHz folds into the speech band at \(rate)")
        }
    }

    func testASteadySignalStartsWithoutAClick() {
        for rate in self.rates {
            var resampler = StreamingResampler(sourceRate: rate)
            let output = resampler.process([Float](repeating: 0.2, count: Int(rate / 10)))
            XCTAssertFalse(output.isEmpty)
            XCTAssertTrue(output.allSatisfy { abs($0 - 0.2) < 0.00_001 }, "Level moved at the start at \(rate)")
        }
    }

    func testSixteenKilohertzPassesThroughUnchanged() {
        let input = self.noise(count: 16_000, seed: 3)
        var resampler = StreamingResampler(sourceRate: 16_000)
        XCTAssertEqual(resampler.process(input), input)
    }

    /// RMS of a unit-RMS tone after resampling, past the filter's start.
    private func level(ofTone frequency: Double, rate: Double) -> Float {
        let input = (0..<Int(rate)).map { Float(2.0.squareRoot() * sin(2 * Double.pi * frequency * Double($0) / rate)) }
        var resampler = StreamingResampler(sourceRate: rate)
        let output = resampler.process(input).dropFirst(800)
        return (output.reduce(0) { $0 + $1 * $1 } / Float(output.count)).squareRoot()
    }

    private func noise(count: Int, seed: UInt64) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int64(bitPattern: state >> 1) % 20_000) / 20_000 - 0.5
        }
    }
}
