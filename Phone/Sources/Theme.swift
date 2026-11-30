import SwiftUI

/// Engelbart's look on a phone, from `engelbart-canvas/src/renderer/tokens`:
/// one ink, a few greys, one blue, red only for muted and for what can't be
/// undone, radii 8 to 12, no shadows, no dividers. Dark unless set to light.
struct Theme {
    var bg: Color      // --bg: the page
    var panel2: Color  // --panel2: groups of rows
    var hov: Color     // --hov: a row while pressed
    var ink: Color     // --ink: text, filled controls
    var mut: Color     // --mut: secondary text
    var fnt: Color     // --fnt: labels, faint text
    var bd: Color      // --bd: tracks, borders
    var bd2: Color     // --bd2
    var acc: Color     // --acc: the one blue
    var del: Color     // --del: red
    var onacc: Color   // --onacc: text on filled ink

    private static func hex(_ value: UInt32) -> Color {
        Color(red: Double(value >> 16 & 0xff) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }

    static let light = Theme(bg: hex(0xffffff), panel2: hex(0xfafafa), hov: hex(0xf2f2f2), ink: hex(0x171717),
                             mut: hex(0x4d4d4d), fnt: hex(0x8f8f8f), bd: hex(0xeaeaea), bd2: hex(0xc9c9c9),
                             acc: hex(0x0070f3), del: hex(0xe70022), onacc: hex(0xffffff))

    static let dark = Theme(bg: hex(0x0a0a0a), panel2: hex(0x1a1a1a), hov: hex(0x1f1f1f), ink: hex(0xededed),
                            mut: hex(0xa0a0a0), fnt: hex(0x8f8f8f), bd: hex(0x2e2e2e), bd2: hex(0x454545),
                            acc: hex(0x3291ff), del: hex(0xff5e63), onacc: hex(0x0a0a0a))

    static func of(_ scheme: ColorScheme) -> Theme { scheme == .light ? light : dark }
}

/// The Light/Dark choice, kept between launches. Dark until changed.
enum Appearance: String, CaseIterable {
    case dark, light

    static let key = "appearance"

    var scheme: ColorScheme { self == .light ? .light : .dark }
    var title: String { self == .light ? "Light" : "Dark" }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme.dark
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

/// Type: system sans throughout (`typography.css`), a size up for a phone.
enum Fonts {
    static let row = Font.system(size: 16)
    static let value = Font.system(size: 16).monospacedDigit()
    static let small = Font.system(size: 13)
    static let brand = Font.system(size: 17, weight: .medium)
    static let hero = Font.system(size: 34, weight: .medium)
    static let button = Font.system(size: 15, weight: .medium)
    static let mono = Font.system(size: 11, design: .monospaced)
}
