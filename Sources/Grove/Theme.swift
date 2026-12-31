import AppKit
import GroveCore
import SwiftUI

enum Theme {
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        func rgb(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light) }
    }

    static let nsBackground = dynamic(0xFFFFFF, 0x1B1F27)
    static let nsPanel = dynamic(0xF3F5F8, 0x232833)
    static let nsChrome = dynamic(0xE6E9EF, 0x161920)
    static let nsBorder = dynamic(0xD5DAE2, 0x333A47)
    static let nsText = dynamic(0x1C222C, 0xDDE2EA)
    static let nsSecondary = dynamic(0x5C6675, 0x929DAE)
    static let nsAccent = dynamic(0x0B7F79, 0x2FBFB4)
    static let nsAdded = dynamic(0x1E7F3C, 0x5CC97B)
    static let nsRemoved = dynamic(0xBE2F37, 0xF0757C)

    static let background = Color(nsColor: nsBackground)
    static let panel = Color(nsColor: nsPanel)
    static let chrome = Color(nsColor: nsChrome)
    static let border = Color(nsColor: nsBorder)
    static let text = Color(nsColor: nsText)
    static let secondary = Color(nsColor: nsSecondary)
    static let accent = Color(nsColor: nsAccent)
    /// The accent behind white text.
    static let fill = Color(nsColor: dynamic(0x0B7F79, 0x16857D))
    static let added = Color(nsColor: nsAdded)
    static let removed = Color(nsColor: nsRemoved)
    static let warning = Color(nsColor: dynamic(0xA96200, 0xF0B04C))

    /// One colour per graph lane. Neighbours are far apart in hue so crossing lines stay readable.
    static let lanes: [NSColor] = [
        dynamic(0x0B8F88, 0x2EC4B6), dynamic(0x7A4FD0, 0xA98BF5), dynamic(0xC77700, 0xF5B041),
        dynamic(0xC2347F, 0xF06BAA), dynamic(0x2773D6, 0x5AA9F5), dynamic(0x5C8F14, 0x9BCF4B),
        dynamic(0xCB4B28, 0xF5835F), dynamic(0x5661C9, 0x8C97F2),
    ]
    static func lane(_ column: Int) -> NSColor { lanes[column % lanes.count] }

    /// Readable on added and removed lines too, in both appearances.
    static func syntax(_ kind: SyntaxSpan.Kind) -> Color { syntaxColors[kind]! }
    private static let syntaxColors: [SyntaxSpan.Kind: Color] = [
        .keyword: Color(nsColor: dynamic(0x7426B5, 0xCFA8FF)), .string: Color(nsColor: dynamic(0x8A4300, 0xF3BC85)),
        .comment: Color(nsColor: dynamic(0x535D6B, 0xA3AEBE)), .number: Color(nsColor: dynamic(0x0A58A6, 0x86C8FF)),
        .type: Color(nsColor: dynamic(0x07615D, 0x6EDCD1)), .function: Color(nsColor: dynamic(0x3843A8, 0xB3BEFF)),
        .attribute: Color(nsColor: dynamic(0x94205F, 0xF9A8CF)),
    ]

    static let mono = Font.system(size: 12, design: .monospaced)
    static let monoAdvance: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        return ("0" as NSString).size(withAttributes: [.font: font]).width
    }()
}

extension Date {
    // The interface is in English, so dates are too. The 12/24-hour choice still follows the system.
    private static let locale: Locale = {
        var parts = Locale.Components(identifier: "en")
        parts.region = Locale.current.region
        parts.hourCycle = Locale.current.hourCycle
        return Locale(components: parts)
    }()
    private static let formatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        f.locale = locale
        return f
    }()
    var relative: String {
        -timeIntervalSinceNow < 45 ? "just now" : Self.formatter.localizedString(for: self, relativeTo: Date())
    }
    var full: String { formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Self.locale)) }
}

extension FileChange {
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

extension ChangeKind {
    var symbol: String {
        switch self {
        case .added, .untracked, .copied: "plus.square.fill"
        case .modified, .typeChanged: "m.square.fill"
        case .deleted: "minus.square.fill"
        case .renamed: "arrow.right.square.fill"
        case .conflicted: "exclamationmark.triangle.fill"
        }
    }
    var color: Color {
        switch self {
        case .added, .untracked, .copied: Theme.added
        case .modified, .typeChanged, .conflicted: Theme.warning
        case .deleted: Theme.removed
        case .renamed: Theme.accent
        }
    }
    var label: String {
        switch self {
        case .added: "Added"
        case .untracked: "New, not tracked yet"
        case .copied: "Copied"
        case .modified: "Modified"
        case .typeChanged: "Type changed"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .conflicted: "Conflicted"
        }
    }
}
