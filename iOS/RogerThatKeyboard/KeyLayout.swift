import CoreGraphics
import Foundation

/// One key: what it does and where it sits.
struct Key: Identifiable, Equatable {
    enum Kind: Equatable {
        /// Types `text` (letters in lower case; shift makes them capitals).
        case character(String)
        case shift
        case delete
        /// Shows another set of keys.
        case layer(KeyboardModel.Layer, title: String)
        case emoji
        case globe
        case space
        case returnKey
    }

    let id: String
    let kind: Kind
    /// The visible key.
    let frame: CGRect
    /// The key and half the gap around it: a touch there belongs to this key.
    let cell: CGRect

    var character: String? {
        if case .character(let text) = self.kind { text } else { nil }
    }
}

/// The keys of one layer, laid out like Apple's iPhone keyboard. Sizes were measured from iOS 27 screenshots: keys
/// 43 pt tall on a 54 pt row pitch, 6 pt apart, 3.7 pt in from the screen edges, and the same key widths. The bottom
/// row ends at the bottom of the keyboard: iOS puts its globe and dictation strip right below a third-party keyboard.
struct KeyLayout {
    static let rowHeight: CGFloat = 54
    static let keyHeight: CGFloat = 43
    static let gap: CGFloat = 6
    static let edge: CGFloat = 3.7
    /// From the gap above the top row to the bottom of the bottom row's keys.
    static var height: CGFloat { 3 * self.rowHeight + (self.rowHeight - self.keyHeight) / 2 + self.keyHeight }

    let width: CGFloat
    let layer: KeyboardModel.Layer
    let showsGlobe: Bool
    let keys: [Key]

    init(width: CGFloat, layer: KeyboardModel.Layer, showsGlobe: Bool) {
        self.width = width
        self.layer = layer
        self.showsGlobe = showsGlobe
        let unit = (width - 2 * Self.edge) / 10
        var keys: [Key] = []
        for (row, items) in Self.rows(for: layer, showsGlobe: showsGlobe).enumerated() {
            keys += Self.place(items, row: row, unit: unit, width: width)
        }
        self.keys = keys
    }

    /// The key under `point`; between keys, the nearest one in that row.
    func key(at point: CGPoint) -> Key? {
        let row = min(max(Int(point.y / Self.rowHeight), 0), 3)
        let inRow = self.keys.filter { Int($0.cell.midY / Self.rowHeight) == row }
        if let hit = inRow.first(where: { $0.cell.minX <= point.x && point.x < $0.cell.maxX }) { return hit }
        return inRow.min { abs($0.cell.midX - point.x) < abs($1.cell.midX - point.x) }
    }

    func key(id: String) -> Key? {
        self.keys.first { $0.id == id }
    }

    // MARK: - Rows

    private enum Item {
        /// `units` of a letter key's width; nil takes the room left (the space bar).
        case key(Key.Kind, units: CGFloat?)
        /// Shares the room left with the other spacers of the row.
        case spacer
    }

    private static func rows(for layer: KeyboardModel.Layer, showsGlobe: Bool) -> [[Item]] {
        let punctuation: [Item] = [".", ",", "?", "!", "'"].map { .key(.character($0), units: 1.4) }
        switch layer {
        case .letters, .emoji:
            return [
                self.characters("qwertyuiop"),
                [.spacer] + self.characters("asdfghjkl") + [.spacer],
                [.key(.shift, units: 1.29), .spacer] + self.characters("zxcvbnm") + [.spacer, .key(.delete, units: 1.29)],
                self.bottomRow(layerKey: .layer(.numbers, title: "123"), showsGlobe: showsGlobe),
            ]
        case .numbers:
            return [
                self.characters("1234567890"),
                self.characters(["-", "/", ":", ";", "(", ")", Currency.local, "&", "@", "\""]),
                [.key(.layer(.symbols, title: "#+="), units: 1.29), .spacer] + punctuation
                    + [.spacer, .key(.delete, units: 1.29)],
                self.bottomRow(layerKey: .layer(.letters, title: "ABC"), showsGlobe: showsGlobe),
            ]
        case .symbols:
            return [
                self.characters(["[", "]", "{", "}", "#", "%", "^", "*", "+", "="]),
                self.characters(["_", "\\", "|", "~", "<", ">"] + Currency.others + ["•"]),
                [.key(.layer(.numbers, title: "123"), units: 1.29), .spacer] + punctuation
                    + [.spacer, .key(.delete, units: 1.29)],
                self.bottomRow(layerKey: .layer(.letters, title: "ABC"), showsGlobe: showsGlobe),
            ]
        }
    }

    private static func characters(_ text: String) -> [Item] {
        self.characters(text.map(String.init))
    }

    private static func characters(_ list: [String]) -> [Item] {
        list.map { .key(.character($0), units: 1) }
    }

    private static func bottomRow(layerKey: Key.Kind, showsGlobe: Bool) -> [Item] {
        var row: [Item] = [.key(layerKey, units: 1.234)]
        if showsGlobe { row.append(.key(.globe, units: 1.234)) }
        row += [.key(.emoji, units: 1.234), .key(.space, units: nil), .key(.returnKey, units: 2.49)]
        return row
    }

    private static func place(_ items: [Item], row: Int, unit: CGFloat, width: CGFloat) -> [Key] {
        let available = width - 2 * self.edge
        var fixed: CGFloat = 0
        var flexibleKeys = 0
        var spacers = 0
        for item in items {
            switch item {
            case .key(_, let units?): fixed += units * unit
            case .key(_, nil): flexibleKeys += 1
            case .spacer: spacers += 1
            }
        }
        let room = max(available - fixed, 0)
        let flexibleWidth = flexibleKeys > 0 ? room / CGFloat(flexibleKeys) : 0
        let spacerWidth = flexibleKeys == 0 && spacers > 0 ? room / CGFloat(spacers) : 0

        var x = self.edge
        let y = CGFloat(row) * self.rowHeight
        var keys: [Key] = []
        for item in items {
            switch item {
            case .spacer:
                x += spacerWidth
            case .key(let kind, let units):
                let cellWidth = units.map { $0 * unit } ?? flexibleWidth
                let cell = CGRect(x: x, y: y, width: cellWidth, height: self.rowHeight)
                let frame = cell.insetBy(dx: self.gap / 2, dy: (self.rowHeight - self.keyHeight) / 2)
                keys.append(Key(id: self.id(for: kind), kind: kind, frame: frame, cell: cell))
                x += cellWidth
            }
        }
        // Spacers are part of the neighbouring keys' cells, so touches there still count.
        return keys.enumerated().map { index, key in
            let left = index == 0 ? 0 : (keys[index - 1].cell.maxX + key.cell.minX) / 2
            let right = index == keys.count - 1 ? width : (key.cell.maxX + keys[index + 1].cell.minX) / 2
            let cell = CGRect(x: left, y: key.cell.minY, width: right - left, height: key.cell.height)
            return Key(id: key.id, kind: key.kind, frame: key.frame, cell: cell)
        }
    }

    /// Stable names, also used by the UI tests (`key.a`, `key.space`, `key.123`…).
    private static func id(for kind: Key.Kind) -> String {
        switch kind {
        case .character(let text): "key.\(text)"
        case .shift: "key.shift"
        case .delete: "key.delete"
        case .layer(_, let title): "key.\(title)"
        case .emoji: "key.emoji"
        case .globe: "key.globe"
        case .space: "key.space"
        case .returnKey: "key.return"
        }
    }
}

/// The currency key on the numbers layer follows the region, as Apple's keyboard does.
enum Currency {
    static let local: String = switch Locale.current.region?.identifier ?? "US" {
    case "US", "CA", "AU", "NZ", "SG", "HK", "MX", "AR", "CL", "CO": "$"
    case "GB": "£"
    case "JP", "CN": "¥"
    case "IN": "₹"
    case "KR": "₩"
    default: "€"
    }

    static var others: [String] {
        Array(["$", "€", "£", "¥"].filter { $0 != self.local }.prefix(3))
    }
}

/// What a long press on a key offers, as on Apple's keyboard (plus the Romanian letters).
enum Alternates {
    static func options(for character: String) -> [String] {
        self.table[character] ?? []
    }

    private static let table: [String: [String]] = [
        "a": ["à", "á", "â", "ä", "æ", "ã", "å", "ā", "ă", "ą"],
        "c": ["ç", "ć", "č"],
        "e": ["è", "é", "ê", "ë", "ē", "ė", "ę"],
        "i": ["î", "ï", "í", "ī", "į", "ì"],
        "l": ["ł"],
        "n": ["ñ", "ń"],
        "o": ["ô", "ö", "ò", "ó", "œ", "ø", "ō", "õ"],
        "s": ["ß", "ś", "š", "ș", "ş"],
        "t": ["ț", "ţ"],
        "u": ["û", "ü", "ù", "ú", "ū"],
        "y": ["ÿ"],
        "z": ["ž", "ź", "ż"],
        "0": ["°"],
        "-": ["–", "—", "•"],
        "/": ["\\"],
        "$": ["₽", "¥", "€", "¢", "£", "₩"],
        "€": ["₽", "¥", "$", "¢", "£", "₩"],
        "&": ["§"],
        "\"": ["„", "“", "”", "«", "»"],
        ".": ["…"],
        "?": ["¿"],
        "!": ["¡"],
        "'": ["‘", "’", "`"],
        "%": ["‰"],
    ]
}
