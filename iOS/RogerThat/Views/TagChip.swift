import SwiftUI

/// A tag as a small capsule, "#groceries". A selected chip is filled with the accent color. With `action` the chip is
/// a button; with `onRemove` it ends in a small cross that takes the tag off. Taps land in a band at least 44 points
/// tall around the capsule. With `.controlSize(.large)` the chip is bigger, for tapping while you walk.
struct TagChip: View {
    let tag: String
    let isSelected: Bool
    let action: (() -> Void)?
    let onRemove: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlSize) private var controlSize
    @ScaledMetric(relativeTo: .subheadline) private var regularHeight: CGFloat = 32
    @ScaledMetric(relativeTo: .body) private var largeHeight: CGFloat = 40

    init(_ tag: String, isSelected: Bool = false, action: (() -> Void)? = nil, onRemove: (() -> Void)? = nil) {
        self.tag = tag
        self.isSelected = isSelected
        self.action = action
        self.onRemove = onRemove
    }

    private var isLarge: Bool { self.controlSize >= .large }

    /// The capsule you see.
    private var capsuleHeight: CGFloat { self.isLarge ? self.largeHeight : self.regularHeight }

    /// The part you can tap.
    private var tapHeight: CGFloat { max(44, self.capsuleHeight) }

    var body: some View {
        HStack(spacing: 0) {
            if let action = self.action {
                Button(action: action) {
                    self.name
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(self.isSelected ? .isSelected : [])
            } else {
                self.name
                    .accessibilityAddTraits(self.isSelected ? .isSelected : [])
            }
            if let onRemove = self.onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .imageScale(.small)
                        .padding(.trailing, 4)
                        .frame(minWidth: 32, minHeight: self.tapHeight)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove tag \(self.tag)")
            }
        }
        .foregroundStyle(self.isSelected ? Color.white : self.textColor)
        .background {
            Capsule()
                .fill(self.isSelected ? Brand.accent : Brand.accent.opacity(0.14))
                .frame(height: self.capsuleHeight)
        }
        .overlay {
            Capsule()
                .strokeBorder(Brand.accent.opacity(self.isSelected ? 0 : 0.3), lineWidth: 1)
                .frame(height: self.capsuleHeight)
        }
        .animation(.snappy(duration: 0.2), value: self.isSelected)
    }

    private var name: some View {
        Text("#\(self.tag)")
            .font(self.isLarge ? .body.weight(.medium) : .subheadline.weight(.medium))
            .lineLimit(1)
            .padding(.leading, self.isLarge ? 15 : 12)
            .padding(.trailing, self.onRemove != nil ? 2 : self.isLarge ? 15 : 12)
            .frame(minHeight: self.tapHeight)
            .contentShape(.rect)
            .accessibilityLabel("Tag \(self.tag)")
    }

    /// The accent is too light for text on a light background, so light mode darkens it.
    private var textColor: Color {
        self.colorScheme == .dark ? Brand.accent : Brand.accent.mix(with: .black, by: 0.35)
    }
}
