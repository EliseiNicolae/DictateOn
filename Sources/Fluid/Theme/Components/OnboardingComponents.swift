import AppKit
import SwiftUI

enum FluidOnboardingLayout {
    static let footerHorizontalInset: CGFloat = 56
    static let footerBottomInset: CGFloat = 56
}

/// The app icon and name in the corner of the welcome page.
struct FluidOnboardingBrandMark: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: FluidOnboardingCompactAppIconMark.appIconImage)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 32, height: 32)

            Text("Roger That")
                .font(.fluidSystem(size: 15, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.84))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Roger That")
    }
}

/// The welcome page's moving picture: words drift in as faint speech, pass through the waveform
/// capsule and leave it as crisp text on a white band.
struct FluidOnboardingRibbon: View {
    static let height = FluidOnboardingWaveformCapsule.size.height

    private static let phrases = [
        "Remind me to send the notes before five.",
        "Tell Ana I am running ten minutes late.",
        "Add a section about pricing after the intro.",
        "Move the launch review to Thursday morning.",
    ]
    private static let bandHeight: CGFloat = 46
    /// Points per second: slow enough to read a phrase as it passes.
    private static let speed: Double = 40
    private static let ink = Color(red: 0.039, green: 0.051, blue: 0.078)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appearedAt = Date()

    var body: some View {
        GeometryReader { proxy in
            let half = proxy.size.width / 2

            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: self.reduceMotion)) { timeline in
                // Under Reduce Motion the ribbon is a still picture of its first moment.
                let elapsed = self.reduceMotion ? 0 : timeline.date.timeIntervalSince(self.appearedAt)
                let travelled = CGFloat(elapsed * Self.speed)

                ZStack {
                    HStack(spacing: 0) {
                        FluidOnboardingRibbonTrack(
                            phrases: Self.phrases,
                            travelled: travelled,
                            leadingEdge: 0,
                            ink: Color.white.opacity(0.40)
                        )
                        .frame(width: half, height: Self.bandHeight)
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.08),
                                    .init(color: .black, location: 0.55),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )

                        FluidOnboardingRibbonTrack(
                            phrases: Self.phrases,
                            travelled: travelled,
                            leadingEdge: half,
                            ink: Self.ink
                        )
                        .frame(width: half, height: Self.bandHeight)
                        .background(Color.white)
                    }

                    FluidOnboardingWaveformCapsule(elapsed: elapsed)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .frame(height: Self.height)
        .accessibilityHidden(true)
    }
}

/// One half of the ribbon's line of phrases. Both halves draw the same line, each clipped to its own
/// side of the capsule, so a phrase changes look as it passes through.
private struct FluidOnboardingRibbonTrack: View {
    private static let phraseSpacing: CGFloat = 44

    let phrases: [String]
    /// How far the line has moved to the right since it appeared.
    let travelled: CGFloat
    /// Where this half starts on the ribbon, so both halves place the line identically.
    let leadingEdge: CGFloat
    let ink: Color

    var body: some View {
        Canvas { context, size in
            let texts = self.phrases.map {
                context.resolve(
                    Text($0)
                        .font(.fluidSystem(size: 20, weight: .semibold))
                        .foregroundStyle(self.ink)
                )
            }
            let widths = texts.map {
                $0.measure(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: size.height)).width
            }
            let lineWidth = widths.reduce(0, +) + Self.phraseSpacing * CGFloat(widths.count)
            guard lineWidth > 0 else { return }

            // The line repeats end to end; start one repeat to the left so it always covers this half.
            var x = self.travelled.truncatingRemainder(dividingBy: lineWidth) - lineWidth - self.leadingEdge
            while x < size.width {
                for (index, text) in texts.enumerated() {
                    if x + widths[index] > 0, x < size.width {
                        context.draw(text, at: CGPoint(x: x, y: size.height / 2), anchor: .leading)
                    }
                    x += widths[index] + Self.phraseSpacing
                }
            }
        }
    }
}

/// A white-outlined capsule holding a moving waveform: the listening mark at the middle of the ribbon.
struct FluidOnboardingWaveformCapsule: View {
    static let size = CGSize(width: 176, height: 76)

    private static let barCount = 23
    private static let barWidth: CGFloat = 2.5
    private static let barSpacing: CGFloat = 3.5
    private static let fill = Color(red: 0.024, green: 0.035, blue: 0.059)

    /// Seconds since the ribbon appeared. The bars are drawn from it alone, so a fixed value holds them still.
    let elapsed: TimeInterval

    var body: some View {
        let shape = Capsule()

        return Canvas { context, size in
            let span = CGFloat(Self.barCount) * Self.barWidth + CGFloat(Self.barCount - 1) * Self.barSpacing
            var x = (size.width - span) / 2
            for index in 0..<Self.barCount {
                let height = Self.barHeight(index: index, elapsed: self.elapsed)
                let bar = CGRect(x: x, y: (size.height - height) / 2, width: Self.barWidth, height: height)
                context.fill(Path(roundedRect: bar, cornerRadius: Self.barWidth / 2), with: .color(.white))
                x += Self.barWidth + Self.barSpacing
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(shape.fill(Self.fill))
        .overlay(shape.strokeBorder(Color.white, lineWidth: 2))
        .shadow(color: Color.black.opacity(0.55), radius: 17, x: 0, y: 12)
        .shadow(color: FluidOnboardingLandingColors.blue.opacity(0.28), radius: 20, x: 0, y: 0)
    }

    /// Tall in the middle and short at the ends, with each bar breathing at its own pace
    /// between a quarter of its height and all of it.
    private static func barHeight(index: Int, elapsed: TimeInterval) -> CGFloat {
        let position = (Double(index) + 0.5) / Double(self.barCount)
        let envelope = sin(position * .pi)
        let variation = 0.55 + 0.45 * abs(sin(Double(index) * 2.4 + 1))
        let fullHeight = 8 + 36 * envelope * variation

        let period = 1.1 + abs(sin(Double(index) * 1.7))
        let phase = abs(cos(Double(index) * 3.1)) * 2 * .pi
        let swing = 0.5 + 0.5 * sin(elapsed / period * 2 * .pi + phase)
        return CGFloat(fullHeight * (0.25 + 0.75 * swing))
    }
}

struct FluidOnboardingLandingBackdrop: View {
    /// A fixed, soft light behind the app icon. It does not follow the pointer.
    private static let glowCenter = UnitPoint(x: 0.5, y: 0.18)

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)

            Color(red: 0.012, green: 0.019, blue: 0.031)
                .opacity(0.88)

            RadialGradient(
                colors: [
                    FluidOnboardingLandingColors.blue.opacity(0.18),
                    Color(red: 0.014, green: 0.032, blue: 0.068).opacity(0.30),
                    .clear,
                ],
                center: Self.glowCenter,
                startRadius: 0,
                endRadius: 620
            )

            RadialGradient(
                colors: [
                    Color.white.opacity(0.026),
                    .clear,
                ],
                center: .center,
                startRadius: 0,
                endRadius: 520
            )
        }
        // A crisp card edge: the old feathered mask let the window's rectangle show through
        // the fade, which read as a second, uglier boundary on light desktops.
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        }
        .ignoresSafeArea()
    }
}

struct FluidOnboardingWindowTransparency: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSView {
        FluidOnboardingWindowTransparencyView()
    }

    func updateNSView(_: NSView, context _: Context) {}
}

private final class FluidOnboardingWindowTransparencyView: NSView {
    private struct WindowSnapshot {
        let isOpaque: Bool
        let backgroundColor: NSColor
        let hasShadow: Bool
        let hiddenButtons: [NSWindow.ButtonType: Bool]
    }

    private static let windowButtons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    private weak var observedWindow: NSWindow?
    private var snapshot: WindowSnapshot?

    deinit {
        self.restoreWindow()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if self.observedWindow !== newWindow {
            self.restoreWindow()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }

        if self.observedWindow !== window {
            self.observedWindow = window
            self.snapshot = WindowSnapshot(
                isOpaque: window.isOpaque,
                backgroundColor: window.backgroundColor,
                hasShadow: window.hasShadow,
                hiddenButtons: Dictionary(uniqueKeysWithValues: Self.windowButtons.map {
                    ($0, window.standardWindowButton($0)?.isHidden ?? false)
                })
            )
        }

        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        // Onboarding is a single guided flow; the traffic lights only break the card illusion.
        for button in Self.windowButtons {
            window.standardWindowButton(button)?.isHidden = true
        }
    }

    private func restoreWindow() {
        guard let window = self.observedWindow, let snapshot else { return }
        window.isOpaque = snapshot.isOpaque
        window.backgroundColor = snapshot.backgroundColor
        window.hasShadow = snapshot.hasShadow
        for (button, wasHidden) in snapshot.hiddenButtons {
            window.standardWindowButton(button)?.isHidden = wasHidden
        }
        self.observedWindow = nil
        self.snapshot = nil
    }
}

/// Hides the window's title for as long as it is on screen. The welcome page shows the app's
/// name itself, in the same corner.
struct FluidOnboardingWindowTitleHidden: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSView {
        FluidOnboardingWindowTitleHiddenView()
    }

    func updateNSView(_: NSView, context _: Context) {}
}

private final class FluidOnboardingWindowTitleHiddenView: NSView {
    private weak var observedWindow: NSWindow?
    private var previousVisibility: NSWindow.TitleVisibility?

    deinit {
        self.restoreTitle()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if self.observedWindow !== newWindow {
            self.restoreTitle()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, self.observedWindow !== window else { return }

        self.observedWindow = window
        self.previousVisibility = window.titleVisibility
        window.titleVisibility = .hidden
    }

    private func restoreTitle() {
        guard let window = self.observedWindow, let previousVisibility else { return }
        window.titleVisibility = previousVisibility
        self.observedWindow = nil
        self.previousVisibility = nil
    }
}

struct FluidOnboardingCompactProgress: View {
    let value: Double

    var body: some View {
        GeometryReader { proxy in
            let clampedValue = min(max(self.value, 0), 1)
            let width = proxy.size.width

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.08))

                Capsule()
                    .fill(FluidOnboardingLandingColors.blue)
                    .frame(width: width * clampedValue)
                    .shadow(color: FluidOnboardingLandingColors.blue.opacity(0.38), radius: 8, x: 0, y: 0)
            }
        }
        .frame(width: 292, height: 4)
        .accessibilityHidden(true)
    }
}

struct FluidOnboardingCompactAppIconMark: View {
    static let appIconImage: NSImage = NSApplication.shared.applicationIconImage
        ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

    let size: CGFloat

    init(size: CGFloat = 66) {
        self.size = size
    }

    var body: some View {
        Image(nsImage: Self.appIconImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: self.size, height: self.size)
            .shadow(color: FluidOnboardingLandingColors.blue.opacity(0.45), radius: 24, x: 0, y: 0)
            .shadow(color: Color.black.opacity(0.42), radius: 14, x: 0, y: 9)
            .accessibilityHidden(true)
    }
}

struct FluidOnboardingLandingPrimaryButton: NSViewRepresentable {
    static let size = CGSize(width: 168, height: 48)

    let title: String
    let action: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: self.action)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = LandingPrimaryNSButton()
        button.target = context.coordinator
        button.action = #selector(Coordinator.performAction)
        button.setButtonType(.momentaryPushIn)
        button.isBordered = false
        button.wantsLayer = true
        button.focusRingType = .none
        button.keyEquivalent = "\r"
        button.keyEquivalentModifierMask = []
        button.setAccessibilityLabel(self.title)
        button.update(title: self.title, isHighlighted: false)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = self.action

        guard let button = button as? LandingPrimaryNSButton else {
            button.title = self.title
            button.setAccessibilityLabel(self.title)
            return
        }

        button.setAccessibilityLabel(self.title)
        button.update(title: self.title, isHighlighted: button.isHighlighted)
    }

    final class Coordinator: NSObject {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func performAction() {
            self.action()
        }
    }
}

private final class LandingPrimaryNSButton: NSButton {
    private static let normalColor = NSColor(srgbRed: 0.16, green: 0.49, blue: 1.0, alpha: 1.0)
    private static let highlightedColor = NSColor(srgbRed: 0.10, green: 0.40, blue: 0.92, alpha: 1.0)
    private static let hoverColor = NSColor(srgbRed: 0.20, green: 0.54, blue: 1.0, alpha: 1.0)
    private var trackingArea: NSTrackingArea?
    private var isHovering = false

    override var isHighlighted: Bool {
        didSet {
            self.update(title: self.title, isHighlighted: self.isHighlighted)
        }
    }

    override var intrinsicContentSize: NSSize {
        FluidOnboardingLandingPrimaryButton.size
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard self.isEnabled, !self.isHidden, self.alphaValue > 0, self.bounds.contains(point) else {
            return nil
        }

        return self
    }

    override func layout() {
        super.layout()
        self.layer?.cornerRadius = self.bounds.height / 2
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let trackingArea {
            self.removeTrackingArea(trackingArea)
        }

        let options: NSTrackingArea.Options = [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect]
        let trackingArea = NSTrackingArea(rect: .zero, options: options, owner: self)
        self.addTrackingArea(trackingArea)
        self.trackingArea = trackingArea
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        self.isHovering = true
        self.update(title: self.title, isHighlighted: self.isHighlighted)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        self.isHovering = false
        self.update(title: self.title, isHighlighted: self.isHighlighted)
    }

    func update(title: String, isHighlighted: Bool) {
        self.title = title
        self.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.fluidSystemFont(ofSize: 16, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
        )
        self.alignment = .center
        self.layer?.masksToBounds = false
        self.layer?.backgroundColor = self.backgroundColor(isHighlighted: isHighlighted).cgColor
        self.layer?.cornerRadius = self.bounds.height > 0 ? self.bounds.height / 2 : 24
        self.layer?.shadowColor = Self.normalColor.withAlphaComponent(0.34).cgColor
        self.layer?.shadowOpacity = isHighlighted ? 0.20 : 0.34
        self.layer?.shadowRadius = isHighlighted ? 7 : 12
        self.layer?.shadowOffset = NSSize(width: 0, height: isHighlighted ? 3 : 6)
    }

    private func backgroundColor(isHighlighted: Bool) -> NSColor {
        if isHighlighted {
            return Self.highlightedColor
        }

        return self.isHovering ? Self.hoverColor : Self.normalColor
    }
}

enum FluidOnboardingLandingColors {
    static let blue = FluidBrandColors.blue
    /// The brand blue lightened for large text on the dark card.
    static let accentText = Color(red: 0.357, green: 0.616, blue: 1.0)
}
