import SwiftUI

// MARK: - Bottom Waveform View (reads from NotchContentState)

struct BottomWaveformView: View {
    let color: Color
    let layout: BottomOverlayView.LayoutConstants
    let visibleBarCount: Int?

    @ObservedObject private var contentState = NotchContentState.shared
    @ObservedObject private var audioLevel = OverlayAudioLevelState.shared
    private var isWaitingForMicrophone: Bool {
        !self.audioLevel.isLive && !self.contentState.isProcessing && !self.isReleaseAnimationActive
    }

    @State private var simulation = WaveformSimulation()
    @State private var noiseThreshold: CGFloat = .init(SettingsStore.shared.visualizerNoiseThreshold)

    private var barCount: Int {
        self.visibleBarCount ?? self.layout.barCount
    }

    private var barWidth: CGFloat {
        self.layout.barWidth
    }

    private var barSpacing: CGFloat {
        self.layout.barSpacing
    }

    private var minHeight: CGFloat {
        self.layout.minBarHeight
    }

    private var maxHeight: CGFloat {
        self.layout.maxBarHeight
    }

    private var isPillStyle: Bool {
        !self.layout.showsModeLabel
    }

    private var isProcessingVisualActive: Bool {
        self.contentState.isProcessing || self.isReleaseAnimationActive
    }

    private var currentGlowIntensity: CGFloat {
        if self.isPillStyle {
            return 0.0
        }
        return self.isProcessingVisualActive ? 0.0 : 0.5
    }

    private var currentGlowRadius: CGFloat {
        if self.isPillStyle {
            return 0.0
        }
        return self.isProcessingVisualActive ? 0.0 : 4
    }

    private var barFillColor: Color {
        if self.isPillStyle {
            return Color.white.opacity(self.isProcessingVisualActive ? 0.32 : 0.88)
        }
        return self.color.opacity(self.isProcessingVisualActive ? 0.16 : 1.0)
    }

    private var isReleaseAnimationActive: Bool {
        self.contentState.isBottomOverlayReleaseTransitioning || self.contentState.isBottomOverlayDismissing
    }

    var body: some View {
        ZStack {
            if self.contentState.isDictationMuted {
                DictationMutedIndicator(compact: self.layout.waveformWidth < 80)
            } else {
                self.barsView
                    .foregroundStyle(self.barFillColor)

                if self.isProcessingVisualActive {
                    CompositorShimmerSweep(duration: 1.05, peakOpacity: 0.9, isActive: self.contentState.isBottomOverlayPresented)
                        .mask {
                            self.barsView
                        }
                        .shadow(color: .white.opacity(0.28), radius: 2.5, x: 0, y: 0)
                }
            }
        }
        .opacity(self.isWaitingForMicrophone && !self.contentState.isDictationMuted ? 0.45 : 1)
        .animation(.easeOut(duration: 0.22), value: self.isWaitingForMicrophone)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            // Update threshold when user changes sensitivity setting
            let newThreshold = CGFloat(SettingsStore.shared.visualizerNoiseThreshold)
            if newThreshold != self.noiseThreshold {
                self.noiseThreshold = newThreshold
            }
        }
    }

    /// Drawn at display rate so the bars move on springs instead of stepping with each level tick.
    @ViewBuilder
    private var barsView: some View {
        // Waiting bars are static. Starting a 50 Hz Canvas before first PCM
        // needlessly competes with the capture-start continuation on main.
        if !self.contentState.isBottomOverlayPresented || self.isWaitingForMicrophone || self.isReleaseAnimationActive || self.contentState.isProcessing {
            self.bars(heights: Array(repeating: self.minHeight, count: self.barCount))
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 50.0)) { timeline in
                self.bars(heights: self.simulation.step(
                    at: timeline.date,
                    barCount: self.barCount,
                    minHeight: self.minHeight,
                    maxHeight: self.maxHeight,
                    level: self.audioLevel.isLive ? OverlayAudioLevelState.shared.level : 0,
                    noiseThreshold: self.noiseThreshold
                ))
            }
        }
    }

    private func bars(heights: [CGFloat]) -> some View {
        Canvas { context, size in
            let count = heights.count
            let totalWidth = CGFloat(count) * self.barWidth + CGFloat(max(count - 1, 0)) * self.barSpacing
            var x = (size.width - totalWidth) / 2
            for height in heights {
                let rect = CGRect(x: x, y: (size.height - height) / 2, width: self.barWidth, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: self.barWidth / 2), with: .foreground)
                x += self.barWidth + self.barSpacing
            }
        }
        .shadow(
            color: self.color.opacity(self.isReleaseAnimationActive ? 0 : self.currentGlowIntensity),
            radius: self.isReleaseAnimationActive ? 0 : self.currentGlowRadius
        )
    }
}

/// Per-bar spring physics for the overlay visualizer. Voice energy lands on the center bars
/// first and ripples outward and the spectrum tilts the shape; while the user is quiet the
/// bars settle at their resting height.
final class WaveformSimulation {
    // Explicitly nonisolated: on macOS 15.4+ the synthesized main-actor deinit can abort until the OS runtime has the fix (swiftlang/swift#88036).
    nonisolated deinit {}

    /// Normal speech lands around two thirds of the bar range; loud speech reaches the top.
    private static let voiceGain: CGFloat = 1.5
    /// The bars start moving at this fraction of the sensitivity setting. The default (0.4)
    /// alone sits near normal speaking volume and hid soft speech; 40% of it is about -46 dBFS,
    /// still above room noise, which the capture pipeline already zeroes below about -53 dBFS.
    private static let noiseFloorFraction: CGFloat = 0.4

    private var heights: [CGFloat] = []
    private var velocities: [CGFloat] = []
    private var energyHistory: [CGFloat] = Array(repeating: 0, count: 32)
    private var historyIndex = 0
    private var energy: CGFloat = 0
    private var lastDate: Date?
    private var clock: TimeInterval = 0

    func step(
        at date: Date,
        barCount: Int,
        minHeight: CGFloat,
        maxHeight: CGFloat,
        level: CGFloat,
        noiseThreshold: CGFloat
    ) -> [CGFloat] {
        if self.heights.count != barCount {
            self.heights = Array(repeating: minHeight, count: barCount)
            self.velocities = Array(repeating: 0, count: barCount)
        }
        let dt = CGFloat(min(max(date.timeIntervalSince(self.lastDate ?? date), 0), 1.0 / 30.0))
        self.lastDate = date
        self.clock += TimeInterval(dt)
        guard dt > 0 else { return self.heights }

        let floor = noiseThreshold * Self.noiseFloorFraction
        // Linear above the floor: a square root here lifted soft speech to half height and
        // filled the bars at ordinary volume once the floor was lowered.
        let gate = max(min((min(max(level, 0), 1) - floor) / max(1 - floor, 0.001), 1), 0)
        // Level arrives at ~20 Hz; glide toward it so the ripple source is continuous.
        self.energy += (gate - self.energy) * min(dt * 18, 1)
        self.historyIndex = (self.historyIndex + 1) % self.energyHistory.count
        self.energyHistory[self.historyIndex] = self.energy

        let bands = AudioSpectrumMeter.shared.bands(count: barCount)
        let half = max(CGFloat(barCount - 1) / 2, 1)
        let range = maxHeight - minHeight

        for i in 0..<barCount {
            let distance = abs(CGFloat(i) - half) / half
            // Outer bars hear the voice a few frames later than the center.
            let delayFrames = Int((distance * 0.09 / max(dt, 0.001)).rounded())
            let delayed = self.energyHistory[
                (self.historyIndex - min(delayFrames, self.energyHistory.count - 1) + self.energyHistory.count) % self.energyHistory.count
            ]
            let envelope = 0.42 + 0.58 * cos(distance * .pi / 2)
            let band = i < bands.count ? bands[i] : 0
            let wobble = 0.9 + 0.1 * sin(CGFloat(self.clock) * 9 + CGFloat(i) * 2.1)
            let voice = delayed * (0.5 + 0.5 * band) * wobble * envelope * Self.voiceGain
            let target = minHeight + range * min(voice, 1)

            // Slightly underdamped spring: lively on the way up, settles without buzzing.
            let acceleration = 260 * (target - self.heights[i]) - 21 * self.velocities[i]
            self.velocities[i] += acceleration * dt
            self.heights[i] = min(maxHeight, max(minHeight, self.heights[i] + self.velocities[i] * dt))
        }
        return self.heights
    }
}
