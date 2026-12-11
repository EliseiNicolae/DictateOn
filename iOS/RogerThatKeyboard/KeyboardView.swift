import SwiftUI
import UIKit

/// Apple's iPhone keyboard, with Roger That's microphone at the right of the bar above the keys. You type as usual and
/// talk only when you tap the microphone. iOS adds a 12 pt margin above third-party keyboards, so the bar is 12 pt
/// shorter than Apple's to keep the same overall height.
struct KeyboardView: View {
    let model: KeyboardModel
    /// Weak: the controller owns the view that shows this.
    weak var controller: UIInputViewController?

    static let barHeight: CGFloat = 32
    static var height: CGFloat { self.barHeight + KeyLayout.height }

    @Environment(\.colorScheme) private var systemScheme

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: self.model)
                .frame(height: Self.barHeight)
            Group {
                if self.model.layer == .emoji {
                    EmojiPanel(model: self.model)
                } else {
                    KeyArea(model: self.model, controller: self.controller)
                }
            }
            .frame(height: KeyLayout.height)
        }
        .environment(\.colorScheme, self.model.usesDarkKeys ? .dark : self.systemScheme)
    }
}

/// The colors of Apple's iOS 27 keyboard, sampled from screenshots.
enum KeyColors {
    static func key(_ scheme: ColorScheme, pressed: Bool = false) -> Color {
        switch (scheme == .dark, pressed) {
        case (false, false): .white
        case (false, true): Color(red: 0.67, green: 0.69, blue: 0.73)
        case (true, false): Color(white: 0.267)
        case (true, true): Color(white: 0.42)
        }
    }

    static let blue = Color(red: 0, green: 0.478, blue: 1)
    static let cornerRadius: CGFloat = 9
}

// MARK: - Bar

private struct TopBar: View {
    let model: KeyboardModel

    var body: some View {
        HStack(spacing: 0) {
            if let status = self.status {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(self.isLive ? .primary : .secondary)
                    .lineLimit(2)
                    .truncationMode(.head)
                    .padding(.leading, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .animation(.easeOut(duration: 0.2), value: status)
            } else {
                SuggestionStrip(model: self.model)
                    .opacity(self.model.isTrackpad ? 0 : 1)
            }
            MicButton(model: self.model)
                .padding(.leading, 4)
                // Clear of the keyboard's rounded top corner.
                .padding(.trailing, 14)
        }
    }

    private var isLive: Bool { self.model.phase == .listening && !self.model.liveText.isEmpty }

    private var status: String? {
        if let message = self.model.message { return message }
        switch self.model.phase {
        case .idle: return nil
        case .opening: return "Opening Roger That…"
        case .waiting: return "Starting…"
        case .listening: return self.model.liveText.isEmpty ? "Listening…" : self.model.liveText
        case .transcribing: return "Writing it down…"
        }
    }
}

/// Three slots with thin lines between them, as on Apple's keyboard: what you typed in quotes, the correction a space
/// will make (highlighted), and completions.
private struct SuggestionStrip: View {
    let model: KeyboardModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { slot in
                if slot > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.18))
                        .frame(width: 1 / 3, height: 24)
                }
                self.slot(slot)
            }
        }
    }

    @ViewBuilder private func slot(_ index: Int) -> some View {
        if index < self.model.suggestions.count {
            let suggestion = self.model.suggestions[index]
            Button {
                self.model.choose(suggestion)
            } label: {
                Text(self.title(suggestion))
                    .font(.system(size: 17))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        if suggestion.kind == .correction {
                            RoundedRectangle(cornerRadius: KeyColors.cornerRadius, style: .continuous)
                                .fill(KeyColors.key(self.scheme))
                                .padding(.vertical, 1)
                                .padding(.horizontal, 3)
                        }
                    }
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("suggestion.\(index)")
        } else {
            Color.clear.frame(maxWidth: .infinity)
        }
    }

    private func title(_ suggestion: Suggestion) -> String {
        switch suggestion.kind {
        case .keep, .revert: "“\(suggestion.text)”"
        case .typed, .correction, .completion: suggestion.text
        }
    }
}

private struct MicButton: View {
    let model: KeyboardModel

    var body: some View {
        Button(action: self.model.micTapped) {
            Group {
                switch self.model.phase {
                case .idle:
                    Image(systemName: "mic.fill")
                case .listening:
                    Image(systemName: "stop.fill")
                case .opening, .waiting, .transcribing:
                    ProgressView().controlSize(.small).tint(.white)
                }
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .glassEffect(.regular.tint(self.model.phase == .listening ? Brand.stop : Brand.accent).interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(self.model.phase == .listening ? "Stop dictation" : "Dictate")
        .accessibilityIdentifier("rogerthat.mic")
    }
}

// MARK: - Keys

private struct KeyArea: View {
    let model: KeyboardModel
    weak var controller: UIInputViewController?

    var body: some View {
        GeometryReader { geometry in
            let layout = self.model.layout(width: geometry.size.width)
            ZStack(alignment: .topLeading) {
                ForEach(layout.keys) { key in
                    KeyCap(key: key, model: self.model)
                }
                if self.model.alternates == nil, let id = self.model.previewKey, let key = layout.key(id: id),
                   let character = key.character {
                    KeyPreview(key: key, label: self.model.shift == .off ? character : character.uppercased(), width: layout.width)
                }
                if let popup = self.model.alternates {
                    AlternatesView(popup: popup, width: layout.width)
                }
                TouchSurface(model: self.model, controller: self.controller)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct KeyCap: View {
    let key: Key
    let model: KeyboardModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let pressed = self.model.pressedKeys.contains(self.key.id) && self.key.character == nil
        RoundedRectangle(cornerRadius: KeyColors.cornerRadius, style: .continuous)
            .fill(self.background(pressed: pressed))
            .overlay {
                self.label
                    .foregroundStyle(self.isProminent ? Color.white : Color.primary)
                    .opacity(self.model.isTrackpad ? 0 : 1)
            }
            .frame(width: self.key.frame.width, height: self.key.frame.height)
            .position(x: self.key.frame.midX, y: self.key.frame.midY)
            .accessibilityElement()
            .accessibilityLabel(self.accessibilityLabel)
            .accessibilityIdentifier(self.key.id)
            .accessibilityAddTraits(.isKeyboardKey)
            .accessibilityAction { self.model.activate(self.key) }
    }

    private var isProminent: Bool {
        self.key.kind == .returnKey && self.model.returnStyle.isProminent
    }

    private func background(pressed: Bool) -> Color {
        if self.isProminent { return pressed ? KeyColors.blue.opacity(0.7) : KeyColors.blue }
        return KeyColors.key(self.scheme, pressed: pressed)
    }

    @ViewBuilder private var label: some View {
        switch self.key.kind {
        case .character(let character):
            Text(self.model.shift == .off ? character : character.uppercased())
                .font(.system(size: 25))
                .offset(y: character.first?.isLowercase == true && self.model.shift == .off ? -1.5 : 0)
        case .shift:
            Image(systemName: self.shiftSymbol)
                .font(.system(size: 19, weight: .regular))
        case .delete:
            Image(systemName: self.model.pressedKeys.contains(self.key.id) ? "delete.left.fill" : "delete.left")
                .font(.system(size: 19, weight: .regular))
        case .layer(_, let title):
            Text(title).font(.system(size: title == "#+=" ? 14 : 18))
        case .emoji:
            Image(systemName: "face.smiling").font(.system(size: 23, weight: .medium))
        case .globe:
            Image(systemName: "globe").font(.system(size: 19))
        case .space:
            EmptyView()
        case .returnKey:
            Image(systemName: self.model.returnStyle.symbol).font(.system(size: 19, weight: .regular))
        }
    }

    private var shiftSymbol: String {
        switch self.model.shift {
        case .off: "shift"
        case .once: "shift.fill"
        case .locked: "capslock.fill"
        }
    }

    private var accessibilityLabel: String {
        switch self.key.kind {
        case .character(let character): self.model.shift == .off ? character : character.uppercased()
        case .shift: "shift"
        case .delete: "delete"
        case .layer(_, let title): title == "ABC" ? "letters" : title == "123" ? "numbers" : "symbols"
        case .emoji: "emoji"
        case .globe: "next keyboard"
        case .space: "space"
        case .returnKey: self.model.returnStyle.label
        }
    }
}

/// The enlarged letter above the finger: a bubble joined to the key.
private struct KeyPreview: View {
    let key: Key
    let label: String
    let width: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let bubble = Popup.bubble(over: self.key.frame, width: self.key.frame.width + 18, maxHeight: 44, screenWidth: self.width)
        ZStack(alignment: .topLeading) {
            BalloonShape(key: self.key.frame, bubble: bubble)
                .fill(KeyColors.key(self.scheme))
                .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
            Text(self.label)
                .font(.system(size: min(36, bubble.height * 0.8)))
                .foregroundStyle(.primary)
                .position(x: bubble.midX, y: bubble.midY - 1)
        }
        .allowsHitTesting(false)
    }
}

/// Where a bubble above a key goes. Third-party keyboards cannot draw above themselves, so over the top row the bubble
/// is shorter: it reaches into the bar and the system's margin above the keyboard, clear of its rounded corners.
enum Popup {
    /// The highest a bubble may reach, in the key area's coordinates.
    static var top: CGFloat { -(KeyboardView.barHeight + 4) }
    static let neck: CGFloat = 4

    static func bubble(over key: CGRect, width: CGFloat, maxHeight: CGFloat, screenWidth: CGFloat, x: CGFloat? = nil) -> CGRect {
        let bottom = key.minY - self.neck
        let height = min(maxHeight, bottom - self.top)
        var bubble = CGRect(x: x ?? key.midX - width / 2, y: bottom - height, width: width, height: height)
        if bubble.minX < 1 { bubble.origin.x = 1 }
        if bubble.maxX > screenWidth - 1 { bubble.origin.x = screenWidth - 1 - bubble.width }
        return bubble
    }
}

/// The accents offered by a long press, the chosen one in blue.
private struct AlternatesView: View {
    let popup: KeyboardModel.AlternatesPopup
    let width: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let key = self.popup.keyFrame
        let bubble = Popup.bubble(
            over: key, width: self.popup.cellWidth * CGFloat(self.popup.options.count) + 8, maxHeight: 48,
            screenWidth: self.width, x: self.popup.originX - 4)
        ZStack(alignment: .topLeading) {
            BalloonShape(key: key, bubble: bubble)
                .fill(KeyColors.key(self.scheme))
                .shadow(color: .black.opacity(0.3), radius: 2, y: 0.5)
            ForEach(Array(self.popup.options.enumerated()), id: \.offset) { index, option in
                let selected = index == self.popup.selected
                Text(option)
                    .font(.system(size: min(26, bubble.height * 0.62)))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .frame(width: self.popup.cellWidth - 2, height: bubble.height - 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(selected ? KeyColors.blue : Color.clear))
                    .position(
                        x: self.popup.originX + self.popup.cellWidth * (CGFloat(index) + 0.5),
                        y: bubble.midY)
            }
        }
        .allowsHitTesting(false)
    }
}

/// A rounded bubble above a key, joined to it by a curved neck.
private struct BalloonShape: Shape {
    let key: CGRect
    let bubble: CGRect
    var radius: CGFloat = KeyColors.cornerRadius

    func path(in _: CGRect) -> Path {
        let k = self.key, b = self.bubble, r = self.radius
        let neckTop = b.maxY
        var path = Path()
        path.move(to: CGPoint(x: k.minX, y: k.maxY - r))
        path.addLine(to: CGPoint(x: k.minX, y: k.minY + 2))
        path.addCurve(
            to: CGPoint(x: b.minX, y: neckTop - r),
            control1: CGPoint(x: k.minX, y: neckTop + 2),
            control2: CGPoint(x: b.minX, y: neckTop))
        path.addLine(to: CGPoint(x: b.minX, y: b.minY + r))
        path.addArc(tangent1End: CGPoint(x: b.minX, y: b.minY), tangent2End: CGPoint(x: b.minX + r, y: b.minY), radius: r)
        path.addLine(to: CGPoint(x: b.maxX - r, y: b.minY))
        path.addArc(tangent1End: CGPoint(x: b.maxX, y: b.minY), tangent2End: CGPoint(x: b.maxX, y: b.minY + r), radius: r)
        path.addLine(to: CGPoint(x: b.maxX, y: neckTop - r))
        path.addCurve(
            to: CGPoint(x: k.maxX, y: k.minY + 2),
            control1: CGPoint(x: b.maxX, y: neckTop),
            control2: CGPoint(x: k.maxX, y: neckTop + 2))
        path.addLine(to: CGPoint(x: k.maxX, y: k.maxY - r))
        path.addArc(tangent1End: CGPoint(x: k.maxX, y: k.maxY), tangent2End: CGPoint(x: k.maxX - r, y: k.maxY), radius: r)
        path.addLine(to: CGPoint(x: k.minX + r, y: k.maxY))
        path.addArc(tangent1End: CGPoint(x: k.minX, y: k.maxY), tangent2End: CGPoint(x: k.minX, y: k.maxY - r), radius: r)
        path.closeSubpath()
        return path
    }
}

// MARK: - Touches

/// Takes every touch on the keys, so fingers can slide between keys and type fast with two thumbs, as on Apple's
/// keyboard. The keys underneath only draw.
private struct TouchSurface: UIViewRepresentable {
    let model: KeyboardModel
    weak var controller: UIInputViewController?

    func makeUIView(context: Context) -> KeyTouchView {
        let view = KeyTouchView()
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: KeyTouchView, context: Context) {
        view.model = self.model
        view.controller = self.controller
    }
}

final class KeyTouchView: UIView {
    weak var model: KeyboardModel?
    weak var controller: UIInputViewController?
    /// Touches on the globe key go to the system, which switches keyboards or lists them.
    private var globeTouches: Set<ObjectIdentifier> = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model = self.model else { return }
        for touch in touches {
            let point = touch.location(in: self)
            let id = ObjectIdentifier(touch)
            if model.layout(width: self.bounds.width).key(at: point)?.kind == .globe {
                self.globeTouches.insert(id)
                if let event { self.controller?.handleInputModeList(from: self, with: event) }
                continue
            }
            model.touchBegan(id, at: point, width: self.bounds.width)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if self.globeTouches.contains(id) {
                if let event { self.controller?.handleInputModeList(from: self, with: event) }
                continue
            }
            self.model?.touchMoved(id, to: touch.location(in: self), width: self.bounds.width)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if self.globeTouches.remove(id) != nil {
                if let event { self.controller?.handleInputModeList(from: self, with: event) }
                continue
            }
            self.model?.touchEnded(id)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if self.globeTouches.remove(id) != nil { continue }
            self.model?.touchCancelled(id)
        }
    }
}

// MARK: - Emoji

private struct EmojiPanel: View {
    let model: KeyboardModel
    @State private var selectedGroup = ""
    @State private var recents = EmojiRecents.list
    @Environment(\.colorScheme) private var scheme

    private var groups: [EmojiGroup] {
        let recents = self.recents.isEmpty ? [] : [EmojiGroup(id: "recents", symbol: "clock", emoji: self.recents)]
        return recents + EmojiCatalog.groups
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(rows: Array(repeating: GridItem(.fixed(33), spacing: 0), count: 5), spacing: 0) {
                        ForEach(self.groups) { group in
                            ForEach(Array(group.emoji.enumerated()), id: \.offset) { index, emoji in
                                Button {
                                    self.model.typeEmoji(emoji)
                                } label: {
                                    Text(emoji)
                                        .font(.system(size: 28))
                                        .frame(width: 41, height: 33)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .id(index == 0 ? group.id : "\(group.id).\(index)")
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .scrollEdgeEffectHidden(true, for: .all)
                .onChange(of: self.selectedGroup) { _, group in
                    reader.scrollTo(group, anchor: .leading)
                }
            }
            .frame(height: 166)
            HStack(spacing: 0) {
                Button {
                    self.model.show(.letters)
                } label: {
                    Text("ABC")
                        .font(.system(size: 16))
                        .foregroundStyle(.primary)
                        .frame(width: 50, height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: KeyColors.cornerRadius, style: .continuous)
                                .fill(KeyColors.key(self.scheme)))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("key.ABC")
                ForEach(self.groups) { group in
                    Button {
                        self.selectedGroup = group.id
                    } label: {
                        Image(systemName: group.symbol)
                            .font(.system(size: 15))
                            .foregroundStyle(self.selectedGroup == group.id ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    UIDevice.current.playInputClick()
                    self.model.deleteBackward()
                } label: {
                    Image(systemName: "delete.left")
                        .font(.system(size: 18))
                        .foregroundStyle(.primary)
                        .frame(width: 50, height: 34)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("delete")
            }
            .padding(.horizontal, 4)
            .frame(height: 44)
        }
        .onAppear { self.recents = EmojiRecents.list }
    }
}
