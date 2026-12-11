//
//  NotchContentViews.swift
//  Fluid
//
//  Created by Assistant
//

import AppKit
import Combine
import QuartzCore
import SwiftUI

enum SpokenSendIndicatorState: Equatable {
    case hidden
    case detected
    case countingDown
    case sending
    case sent
    case failed

    var isVisible: Bool {
        self != .hidden
    }
}

struct SpokenSendIndicatorView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat = 0

    let state: SpokenSendIndicatorState
    let color: Color
    let size: CGFloat

    var body: some View {
        Group {
            switch self.state {
            case .hidden:
                EmptyView()
            case .detected:
                self.symbol("paperplane.fill", color: self.color, accessibilityLabel: "Send detected")
            case .countingDown:
                ZStack {
                    Circle()
                        .stroke(self.color.opacity(0.22), lineWidth: self.lineWidth)

                    Circle()
                        .trim(from: 0, to: self.progress)
                        .stroke(
                            self.color,
                            style: StrokeStyle(lineWidth: self.lineWidth, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))

                    self.symbol("paperplane.fill", color: self.color, accessibilityLabel: "Waiting to send")
                }
                .onAppear {
                    guard !self.reduceMotion else {
                        self.progress = 1
                        return
                    }
                    withAnimation(.linear(duration: SpokenSendParser.immediateStopSettleDuration)) {
                        self.progress = 1
                    }
                }
            case .sending:
                ZStack {
                    Circle()
                        .stroke(self.color, lineWidth: self.lineWidth)
                    self.symbol("paperplane.fill", color: self.color, accessibilityLabel: "Sending")
                }
            case .sent:
                self.symbol("checkmark.circle.fill", color: self.color, accessibilityLabel: "Sent")
            case .failed:
                self.symbol("exclamationmark.circle.fill", color: .orange, accessibilityLabel: "Send skipped")
            }
        }
        .frame(width: self.size, height: self.size)
    }

    private var lineWidth: CGFloat {
        max(1, self.size * 0.085)
    }

    private func symbol(_ name: String, color: Color, accessibilityLabel: String) -> some View {
        Image(systemName: name)
            .font(.fluidSystem(size: max(6, self.size * 0.46), weight: .semibold))
            .foregroundStyle(color)
            .accessibilityLabel(accessibilityLabel)
    }
}

// MARK: - Observable state for notch content (Singleton)

@MainActor
class NotchContentState: ObservableObject {
    static let shared = NotchContentState()
    /// Keep overlay state bounded even during very long recordings.
    private static let maxStoredTranscriptionCharacters = SettingsStore.transcriptionPreviewCharLimitRange.upperBound

    @Published var transcriptionText: String = ""
    @Published var mode: OverlayMode = .dictation
    @Published var isProcessing: Bool = false // Processing state
    @Published var isDictationMuted = false
    @Published private(set) var spokenSendIndicatorState: SpokenSendIndicatorState = .hidden
    @Published private(set) var spokenSendCountdownID: UInt64 = 0
    @Published var isTextDeliveryFailureVisible: Bool = false
    @Published private(set) var textDeliveryFailureMessage: String = "Text could not be inserted"
    private(set) var textDeliveryFailureID = UUID()
    private(set) var textDeliveryFailureTranscript: String = ""
    private(set) var textDeliveryFailure: TextDeliveryFailure?

    /// Icon of the target app (where text will be typed)
    @Published var targetAppIcon: NSImage?

    /// The PID of the app we should restore focus to after interacting with overlays.
    /// Captured at recording start to keep the target stable for the session.
    @Published var recordingTargetPID: pid_t? = nil
    var recordingTargetContext: TypingService.RecordingTargetContext?

    /// The preview keeps its source position so trimming cannot move wrapped caption lines.
    @Published private(set) var captionPreview: OverlayCaptionText = .empty
    var cachedPreviewText: String { self.captionPreview.text }
    private var transcriptionSourceOffset = 0

    /// Bounded recovery context for a revision or a chunk that skips past the short preview.
    var captionContext: OverlayCaptionText {
        OverlayCaptionText(text: self.transcriptionText, sourceOffset: self.transcriptionSourceOffset)
    }

    private var cancellables = Set<AnyCancellable>()

    private init() {
        let previewLimitChanged = NotificationCenter.default.publisher(
            for: NSNotification.Name("TranscriptionPreviewCharLimitChanged")
        )
        let defaultsChanged = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)

        Publishers.Merge(previewLimitChanged, defaultsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recomputeTranscriptionLines()
            }
            .store(in: &self.cancellables)
    }

    /// Set processing state
    func setProcessing(_ processing: Bool) {
        if processing {
            self.clearTextDeliveryFailure()
        }
        self.isProcessing = processing
    }

    func setSpokenSendIndicatorState(_ state: SpokenSendIndicatorState) {
        guard self.spokenSendIndicatorState != state else { return }
        self.spokenSendIndicatorState = state
    }

    @discardableResult
    func beginSpokenSendCountdown() -> UInt64 {
        self.spokenSendCountdownID &+= 1
        self.spokenSendIndicatorState = .countingDown
        return self.spokenSendCountdownID
    }

    func recordTextDeliveryFailure(_ failure: TextDeliveryFailure, transcript: String) {
        self.textDeliveryFailureID = UUID()
        self.textDeliveryFailureTranscript = transcript
        self.textDeliveryFailure = failure
        self.textDeliveryFailureMessage = failure.userFacingMessage ?? ""
        self.isTextDeliveryFailureVisible = failure.userFacingMessage != nil
    }

    func clearTextDeliveryFailure() {
        self.isTextDeliveryFailureVisible = false
        self.textDeliveryFailure = nil
    }

    @discardableResult
    func clearTextDeliveryFailure(ifPresentationID id: UUID) -> Bool {
        guard self.isTextDeliveryFailureVisible, self.textDeliveryFailureID == id else { return false }
        self.clearTextDeliveryFailure()
        return true
    }

    /// Update transcription and recompute cached lines
    func updateTranscription(_ text: String) {
        let bounded = OverlayCaptionText.tail(text, limit: Self.maxStoredTranscriptionCharacters)
        guard bounded.text != self.transcriptionText || bounded.sourceOffset != self.transcriptionSourceOffset else { return }

        self.transcriptionSourceOffset = bounded.sourceOffset
        self.transcriptionText = bounded.text
        self.recomputeTranscriptionLines()
    }

    /// Recompute cached transcription lines (called only when text changes)
    private func recomputeTranscriptionLines() {
        let preview = OverlayCaptionText.tail(
            self.transcriptionText,
            limit: SettingsStore.shared.transcriptionPreviewCharLimit,
            sourceOffset: self.transcriptionSourceOffset
        )
        guard preview != self.captionPreview else { return }
        self.captionPreview = preview
    }

    // MARK: - Bottom Overlay Audio Level

    @Published var bottomOverlayAudioLevel: CGFloat = 0 // Audio level for bottom overlay waveform
    @Published var isBottomOverlayPresented: Bool = false
    @Published var isBottomOverlayReleaseTransitioning: Bool = false
    @Published var isBottomOverlayDismissing: Bool = false
    @Published var bottomOverlayDismissOffsetY: CGFloat = 8

    /// Called when the user requests reprocessing the latest saved dictation entry.
    var onReprocessLastRequested: (() -> Void)?
    /// Called when the user requests copying the latest saved transcription entry.
    var onCopyLastRequested: (() -> Void)?
    /// Called when the user requests re-pasting the latest saved transcription entry.
    var onPasteLastRequested: (() -> Void)?
    /// Called when the user retries the exact transcript from a delivery failure.
    var onRetryTextDeliveryRequested: ((String) -> Void)?
    /// Called when the user requests opening Preferences.
    var onOpenPreferencesRequested: (() -> Void)?
    /// Called when the user requests cancelling the current recording or overlay session.
    var onCancelRequested: (() -> Void)?

    func setBottomOverlayReleaseTransitioning(_ transitioning: Bool) {
        guard self.isBottomOverlayReleaseTransitioning != transitioning else { return }
        self.isBottomOverlayReleaseTransitioning = transitioning
    }

    func setBottomOverlayPresented(_ presented: Bool) {
        guard self.isBottomOverlayPresented != presented else { return }
        self.isBottomOverlayPresented = presented
    }

    func setBottomOverlayDismissing(_ dismissing: Bool) {
        guard self.isBottomOverlayDismissing != dismissing else { return }
        self.isBottomOverlayDismissing = dismissing
    }

    func setBottomOverlayDismissOffsetY(_ offset: CGFloat) {
        let normalizedOffset = max(offset, 8)
        guard abs(self.bottomOverlayDismissOffsetY - normalizedOffset) > 0.5 else { return }
        self.bottomOverlayDismissOffsetY = normalizedOffset
    }
}

// MARK: - Shared Mode Color Helper

extension OverlayMode {
    /// Mode-specific color for notch UI elements
    var notchColor: Color {
        switch self {
        case .dictation:
            return Color.white.opacity(0.85)
        }
    }
}

// MARK: - Shimmer Text (Cursor-style thinking animation)

struct ShimmerText: View {
    let text: String
    let color: Color
    var font: Font = .fluidSystem(size: 9, weight: .medium)

    var body: some View {
        Text(self.text)
            .font(self.font)
            .foregroundStyle(self.color.opacity(0.35))
            .overlay {
                CompositorShimmerSweep(duration: 0.72, peakOpacity: 0.9)
                    .mask {
                        Text(self.text)
                            .font(self.font)
                    }
            }
    }
}

struct CompositorShimmerSweep: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var duration: CFTimeInterval = 1.0
    var peakOpacity: CGFloat = 0.88
    var isActive = true

    func makeNSView(context: Context) -> CompositorShimmerSweepView {
        let view = CompositorShimmerSweepView()
        view.configure(duration: self.duration, peakOpacity: self.peakOpacity, isActive: self.isActive && !self.reduceMotion)
        return view
    }

    func updateNSView(_ nsView: CompositorShimmerSweepView, context: Context) {
        nsView.configure(duration: self.duration, peakOpacity: self.peakOpacity, isActive: self.isActive && !self.reduceMotion)
    }

    static func dismantleNSView(_ nsView: CompositorShimmerSweepView, coordinator: ()) {
        nsView.configure(duration: 1, peakOpacity: 0, isActive: false)
    }
}

final class CompositorShimmerSweepView: NSView {
    private let gradientLayer = CAGradientLayer()
    private var animationDuration: CFTimeInterval = 1.0
    private var peakOpacity: CGFloat = 0.88
    private var isActive = true
    private var visibilitySubscriptions = Set<AnyCancellable>()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true

        let backingLayer = CALayer()
        backingLayer.masksToBounds = true
        self.layer = backingLayer

        self.gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        self.gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        self.gradientLayer.locations = [-0.45, -0.15, 0.15]
        backingLayer.addSublayer(self.gradientLayer)
        self.updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.gradientLayer.frame = self.bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        self.visibilitySubscriptions.removeAll()
        if let window {
            NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
                .filter { [weak window] in $0.object as? NSWindow === window }
                .sink { [weak self] _ in self?.updateAnimation() }
                .store(in: &self.visibilitySubscriptions)
            // Alpha-zero panels remain ordered in. Stop on that property change
            // immediately; occlusion notifications arrive later from WindowServer.
            window.publisher(for: \.alphaValue, options: [.new])
                .sink { [weak self] _ in self?.updateAnimation() }
                .store(in: &self.visibilitySubscriptions)
            window.publisher(for: \.isVisible, options: [.new])
                .sink { [weak self] _ in self?.updateAnimation() }
                .store(in: &self.visibilitySubscriptions)
        }
        self.updateAnimation()
    }

    override func viewDidHide() {
        super.viewDidHide()
        self.updateAnimation()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        self.updateAnimation()
    }

    func configure(duration: CFTimeInterval, peakOpacity: CGFloat, isActive: Bool = true) {
        let clampedDuration = max(duration, 0.2)
        let clampedOpacity = min(max(peakOpacity, 0.0), 1.0)
        let shouldRestart = abs(self.animationDuration - clampedDuration) > 0.01
        let shouldUpdateColors = abs(self.peakOpacity - clampedOpacity) > 0.01

        self.animationDuration = clampedDuration
        self.peakOpacity = clampedOpacity
        self.isActive = isActive
        if shouldUpdateColors {
            self.updateColors()
        }
        if shouldRestart {
            self.gradientLayer.removeAnimation(forKey: "fluid.shimmer.locations")
        }
        self.updateAnimation()
    }

    private func updateColors() {
        self.gradientLayer.colors = [
            NSColor.white.withAlphaComponent(0).cgColor,
            NSColor.white.withAlphaComponent(self.peakOpacity).cgColor,
            NSColor.white.withAlphaComponent(0).cgColor,
        ]
    }

    private func updateAnimation() {
        guard self.isActive, !self.isHiddenOrHasHiddenAncestor,
              let window = self.window, window.isVisible, window.alphaValue > 0,
              window.occlusionState.contains(.visible)
        else {
            self.gradientLayer.removeAnimation(forKey: "fluid.shimmer.locations")
            return
        }
        guard self.gradientLayer.animation(forKey: "fluid.shimmer.locations") == nil else { return }

        let animation = CABasicAnimation(keyPath: "locations")
        animation.fromValue = [-0.45, -0.15, 0.15]
        animation.toValue = [0.85, 1.15, 1.45]
        animation.duration = self.animationDuration
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.isRemovedOnCompletion = false

        self.gradientLayer.add(animation, forKey: "fluid.shimmer.locations")
    }
}

// MARK: - Expanded View (Main Content) - Minimal Design

struct NotchExpandedView: View {
    let audioPublisher: AnyPublisher<CGFloat, Never>
    @ObservedObject private var contentState = NotchContentState.shared
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var activeAppMonitor = ActiveAppMonitor.shared
    @Environment(\.theme) private var theme

    private var modeColor: Color {
        self.contentState.mode.notchColor
    }

    private var showsSpokenSendIndicator: Bool {
        self.contentState.mode == .dictation &&
            self.settings.spokenSendEnabled &&
            self.contentState.spokenSendIndicatorState.isVisible
    }

    private var presentationPolicy: NotchOverlayManager.NotchPresentationPolicy {
        NotchOverlayManager.shared.currentNotchPresentationPolicy
    }

    private var processingLabel: String {
        switch self.contentState.mode {
        case .dictation: return "Transcribing"
        }
    }

    private static let transientOverlayStatusTexts: Set<String> = [
        "Transcribing",
        "Transcribing...",
    ]

    /// ContentView writes transient status strings into transcriptionText while processing
    /// (e.g. "Transcribing..."). Prefer that when present.
    private var processingStatusText: String {
        let t = self.contentState.transcriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.transientOverlayStatusTexts.contains(t) else { return self.processingLabel }
        return t
    }

    private var hasTranscription: Bool {
        !self.visiblePreviewText.isEmpty
    }

    private var visiblePreviewText: String {
        let previewText = self.contentState.cachedPreviewText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.transientOverlayStatusTexts.contains(previewText) else { return "" }
        return previewText
    }

    private var previewMaxHeight: CGFloat {
        60
    }

    private var previewMaxWidth: CGFloat {
        180
    }

    private var notchContentWidth: CGFloat {
        176
    }

    @ViewBuilder
    private var appIconView: some View {
        if let appIcon = self.contentState.targetAppIcon ?? self.activeAppMonitor.activeAppIcon {
            Image(nsImage: appIcon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 18, height: 18)
                .clipShape(RoundedRectangle(cornerRadius: 3))
        }
    }

    var body: some View {
        self.notchBodyContent
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: self.hasTranscription)
            .animation(.easeInOut(duration: 0.2), value: self.contentState.mode)
            .animation(.easeInOut(duration: 0.25), value: self.contentState.isProcessing)
    }

    private var notchBodyContent: some View {
        VStack(alignment: .center, spacing: 6) {
            HStack(spacing: 4) {
                self.appIconView

                CompactNotchWaveformView(
                    audioPublisher: self.audioPublisher,
                    color: self.modeColor
                )
                .frame(width: 48, height: 18)

                if self.showsSpokenSendIndicator {
                    SpokenSendIndicatorView(
                        state: self.contentState.spokenSendIndicatorState,
                        color: self.modeColor,
                        size: 14
                    )
                    .id(self.contentState.spokenSendCountdownID)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .offset(x: 4, y: 0)
            .animation(.easeOut(duration: 0.14), value: self.contentState.spokenSendIndicatorState)

            if self.contentState.isTextDeliveryFailureVisible && !self.contentState.isProcessing {
                HStack(spacing: 6) {
                    Text(self.contentState.textDeliveryFailureMessage)
                        .font(.fluidSystem(size: 10, weight: .semibold))
                        .foregroundStyle(Color.orange.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 2)

                    Button {
                        _ = ClipboardService.copyToClipboard(self.contentState.textDeliveryFailureTranscript)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.fluidSystem(size: 9, weight: .bold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("Copy transcript")

                    Button {
                        let transcript = self.contentState.textDeliveryFailureTranscript
                        self.contentState.clearTextDeliveryFailure()
                        self.contentState.onRetryTextDeliveryRequested?(transcript)
                    } label: {
                        Image(systemName: "arrow.down.doc")
                            .font(.fluidSystem(size: 9, weight: .bold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("Paste last transcript")

                    Button {
                        self.contentState.clearTextDeliveryFailure()
                        NotchOverlayManager.shared.hide()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.fluidSystem(size: 9, weight: .bold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: self.previewMaxWidth, alignment: .leading)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            } else if self.presentationPolicy.showsStreamingPreview && self.hasTranscription && !self.contentState.isProcessing {
                let previewText = self.visiblePreviewText
                if !previewText.isEmpty {
                    OverlayCaptionView(
                        caption: self.contentState.captionPreview,
                        context: self.contentState.captionContext,
                        fontSize: 10,
                        maxHeight: self.previewMaxHeight,
                        opacity: 0.75
                    )
                    .frame(width: self.previewMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
        }
        .frame(width: self.notchContentWidth)
        .padding(.horizontal, 6)
        .padding(.top, 0)
        .padding(.bottom, 4)
        .background(Color.black)
    }
}

// MARK: - Minimal Notch Waveform (Color-matched)

struct NotchWaveformView: View {
    let audioPublisher: AnyPublisher<CGFloat, Never>
    let color: Color

    @StateObject private var data: AudioVisualizationData
    @ObservedObject private var contentState = NotchContentState.shared
    @State private var barHeights: [CGFloat] = Array(repeating: 3, count: 5)
    @State private var noiseThreshold: CGFloat = .init(SettingsStore.shared.visualizerNoiseThreshold)

    private let barCount = 5
    private let barWidth: CGFloat = 2.5
    private let barSpacing: CGFloat = 2
    private let minHeight: CGFloat = 3
    private let maxHeight: CGFloat = 12
    private let processingFlatHeight: CGFloat = 3

    private var currentGlowIntensity: CGFloat {
        self.contentState.isProcessing ? 0.0 : 0.35
    }

    private var currentGlowRadius: CGFloat {
        self.contentState.isProcessing ? 0.0 : 1.5
    }

    private var currentOuterGlowRadius: CGFloat {
        0
    }

    init(audioPublisher: AnyPublisher<CGFloat, Never>, color: Color, isProcessing: Bool = false) {
        self.audioPublisher = audioPublisher
        self.color = color
        _data = StateObject(wrappedValue: AudioVisualizationData(audioLevelPublisher: audioPublisher))
    }

    var body: some View {
        ZStack {
            self.barsView(using: { index in
                self.displayHeight(for: index)
            })
            .foregroundStyle(self.color.opacity(self.contentState.isProcessing ? 0.16 : 1.0))

            if self.contentState.isProcessing {
                CompositorShimmerSweep(duration: 1.05, peakOpacity: 0.9)
                    .mask {
                        self.barsView(using: { index in
                            self.displayHeight(for: index)
                        })
                    }
                    .shadow(color: .white.opacity(0.28), radius: 2.5, x: 0, y: 0)
            }
        }
        .onChange(of: self.data.audioLevel) { _, level in
            if !self.contentState.isProcessing {
                self.updateBars(level: level)
            }
        }
        .onChange(of: self.contentState.isProcessing) { _, processing in
            if processing {
                self.resetBarsToBaseline(animated: false)
            } else {
                self.updateBars(level: self.data.audioLevel)
            }
        }
        .onAppear {
            if self.contentState.isProcessing {
                self.resetBarsToBaseline(animated: false)
            } else {
                self.updateBars(level: self.data.audioLevel)
            }
        }
        .onDisappear {
            // No timers to clean up.
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            // Update threshold when user changes sensitivity setting
            let newThreshold = CGFloat(SettingsStore.shared.visualizerNoiseThreshold)
            if newThreshold != self.noiseThreshold {
                self.noiseThreshold = newThreshold
            }
        }
    }

    private func barsView(using height: @escaping (Int) -> CGFloat) -> some View {
        HStack(spacing: self.barSpacing) {
            ForEach(0..<self.barCount, id: \.self) { index in
                RoundedRectangle(cornerRadius: self.barWidth / 2)
                    .frame(width: self.barWidth, height: height(index))
                    .shadow(color: self.color.opacity(self.currentGlowIntensity), radius: self.currentGlowRadius, x: 0, y: 0)
                    .shadow(color: self.color.opacity(self.currentGlowIntensity * 0.5), radius: self.currentOuterGlowRadius, x: 0, y: 0)
            }
        }
    }

    private func displayHeight(for index: Int) -> CGFloat {
        guard self.contentState.isProcessing else {
            return self.barHeights[index]
        }
        return self.processingFlatHeight
    }

    private func resetBarsToBaseline(animated: Bool) {
        let update = {
            for index in 0..<self.barCount {
                self.barHeights[index] = self.minHeight
            }
        }

        if animated {
            withAnimation(.easeOut(duration: 0.1)) {
                update()
            }
        } else {
            update()
        }
    }

    private func updateBars(level: CGFloat) {
        let normalizedLevel = min(max(level, 0), 1)
        let adjustedLevel = normalizedLevel > self.noiseThreshold
            ? (normalizedLevel - self.noiseThreshold) / (1.0 - self.noiseThreshold)
            : 0

        guard adjustedLevel > 0 else {
            self.resetBarsToBaseline(animated: false)
            return
        }

        withAnimation(.easeOut(duration: 0.1)) {
            for index in 0..<self.barCount {
                let centerDistance = abs(CGFloat(index) - CGFloat(self.barCount - 1) / 2)
                let centerFactor = 1.0 - (centerDistance / CGFloat(self.barCount / 2)) * 0.28
                self.barHeights[index] = self.minHeight + (self.maxHeight - self.minHeight) * adjustedLevel * centerFactor
            }
        }
    }
}

// MARK: - Compact Views (Small States)

struct NotchCompactLeadingView: View {
    @ObservedObject private var contentState = NotchContentState.shared
    @ObservedObject private var activeAppMonitor = ActiveAppMonitor.shared

    var body: some View {
        Group {
            if let appIcon = self.contentState.targetAppIcon ?? self.activeAppMonitor.activeAppIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 16, height: 16)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else {
                Circle()
                    .fill(self.contentState.mode.notchColor.opacity(0.9))
                    .frame(width: 8, height: 8)
            }
        }
        .frame(width: 34, height: 16)
    }
}

struct NotchCompactTrailingView: View {
    let audioPublisher: AnyPublisher<CGFloat, Never>
    @ObservedObject private var contentState = NotchContentState.shared
    @ObservedObject private var settings = SettingsStore.shared

    private var showsSpokenSendIndicator: Bool {
        self.contentState.mode == .dictation &&
            self.settings.spokenSendEnabled &&
            self.contentState.spokenSendIndicatorState.isVisible
    }

    var body: some View {
        HStack(spacing: self.showsSpokenSendIndicator ? 4 : 0) {
            CompactNotchWaveformView(
                audioPublisher: self.audioPublisher,
                color: self.contentState.mode.notchColor,
                barCount: self.showsSpokenSendIndicator ? 4 : 8
            )
            .frame(width: self.showsSpokenSendIndicator ? 16 : 34, height: 16)

            if self.showsSpokenSendIndicator {
                SpokenSendIndicatorView(
                    state: self.contentState.spokenSendIndicatorState,
                    color: self.contentState.mode.notchColor,
                    size: 13
                )
                .id(self.contentState.spokenSendCountdownID)
            }
        }
        .frame(width: 34, height: 16)
        .animation(.easeOut(duration: 0.14), value: self.contentState.spokenSendIndicatorState)
    }
}

struct NotchCompactBottomView: View {
    @ObservedObject private var contentState = NotchContentState.shared

    private let previewWidth: CGFloat = 250
    private let previewHeight: CGFloat = 20
    private static let transientOverlayStatusTexts: Set<String> = [
        "Transcribing",
        "Transcribing...",
    ]

    private var compactPreviewText: String {
        let source = self.contentState.isProcessing
            ? self.contentState.transcriptionText
            : self.contentState.cachedPreviewText
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.transientOverlayStatusTexts.contains(trimmed) else { return "" }
        return trimmed
    }

    private var shouldShowPreview: Bool {
        SettingsStore.shared.enableStreamingPreview && !self.compactPreviewText.isEmpty
    }

    var body: some View {
        ZStack(alignment: .leading) {
            OverlayCaptionView(
                caption: self.contentState.captionPreview,
                context: self.contentState.captionContext,
                fontSize: 9,
                maxHeight: self.previewHeight,
                opacity: 0.82,
                maxLines: 1,
                isActive: self.shouldShowPreview
            )
            .offset(y: self.shouldShowPreview ? 0 : -4)
            .opacity(self.shouldShowPreview ? 1 : 0)
        }
        .frame(width: self.previewWidth, height: SettingsStore.shared.enableStreamingPreview ? self.previewHeight : 0, alignment: .leading)
        .padding(.horizontal, SettingsStore.shared.enableStreamingPreview ? 10 : 0)
        .padding(.bottom, SettingsStore.shared.enableStreamingPreview ? 8 : 0)
        .clipped()
        .animation(.easeOut(duration: 0.2), value: self.shouldShowPreview)
    }
}

struct CompactNotchWaveformView: View {
    private static let storedBarCount = 8

    let audioPublisher: AnyPublisher<CGFloat, Never>
    let color: Color
    var barCount: Int = 8

    @StateObject private var data: AudioVisualizationData
    @ObservedObject private var contentState = NotchContentState.shared
    @State private var barHeights: [CGFloat] = Array(
        repeating: 3,
        count: CompactNotchWaveformView.storedBarCount
    )

    private let barWidth: CGFloat = 2.5
    private let barSpacing: CGFloat = 2
    private let minHeight: CGFloat = 3
    private let maxHeight: CGFloat = 15
    private let noiseThreshold: CGFloat = 0.05
    private let processingFlatHeight: CGFloat = 3

    init(audioPublisher: AnyPublisher<CGFloat, Never>, color: Color, barCount: Int = 8) {
        self.audioPublisher = audioPublisher
        self.color = color
        self.barCount = min(max(barCount, 1), Self.storedBarCount)
        _data = StateObject(wrappedValue: AudioVisualizationData(audioLevelPublisher: audioPublisher))
    }

    var body: some View {
        ZStack {
            if self.contentState.isDictationMuted {
                DictationMutedIndicator(compact: true)
            } else {
                self.barsView(using: { index in
                    self.displayHeight(for: index)
                })
                .foregroundStyle(self.color.opacity(self.contentState.isProcessing ? 0.16 : 1.0))

                if self.contentState.isProcessing {
                    CompositorShimmerSweep(duration: 1.05, peakOpacity: 0.9)
                        .mask {
                            self.barsView(using: { index in
                                self.displayHeight(for: index)
                            })
                        }
                        .shadow(color: .white.opacity(0.28), radius: 2.5, x: 0, y: 0)
                }
            }
        }
        .onChange(of: self.data.audioLevel) { _, level in
            if !self.contentState.isProcessing {
                self.updateBars(level: level)
            }
        }
        .onChange(of: self.contentState.isProcessing) { _, processing in
            if processing {
                self.resetBarsToBaseline(animated: false)
            } else {
                self.updateBars(level: self.data.audioLevel)
            }
        }
        .onAppear {
            if self.contentState.isProcessing {
                self.resetBarsToBaseline(animated: false)
            } else {
                self.updateBars(level: self.data.audioLevel)
            }
        }
    }

    private func barsView(using height: @escaping (Int) -> CGFloat) -> some View {
        HStack(spacing: self.barSpacing) {
            ForEach(0..<self.barCount, id: \.self) { index in
                RoundedRectangle(cornerRadius: self.barWidth / 2)
                    .frame(width: self.barWidth, height: height(index))
            }
        }
    }

    private func displayHeight(for index: Int) -> CGFloat {
        guard self.contentState.isProcessing else {
            return self.barHeights[index]
        }

        return self.processingFlatHeight
    }

    private func updateBars(level: CGFloat) {
        let normalizedLevel = min(max(level, 0), 1)
        let adjustedLevel = normalizedLevel > self.noiseThreshold
            ? (normalizedLevel - self.noiseThreshold) / (1.0 - self.noiseThreshold)
            : 0

        guard adjustedLevel > 0 else {
            self.resetBarsToBaseline(animated: false)
            return
        }

        withAnimation(.easeOut(duration: 0.1)) {
            for index in 0..<self.barCount {
                let centerDistance = abs(CGFloat(index) - CGFloat(self.barCount - 1) / 2)
                let centerFactor = 1.0 - (centerDistance / CGFloat(self.barCount / 2)) * 0.28
                self.barHeights[index] = self.minHeight + (self.maxHeight - self.minHeight) * adjustedLevel * centerFactor
            }
        }
    }

    private func resetBarsToBaseline(animated: Bool) {
        let apply = {
            self.barHeights = Array(repeating: self.minHeight, count: Self.storedBarCount)
        }

        if animated {
            withAnimation(.easeOut(duration: 0.08)) {
                apply()
            }
        } else {
            apply()
        }
    }
}
