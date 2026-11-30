import AppKit
import SwiftUI

/// Engelbart's look: one ink, a few greys, one blue, no shadows. Every
/// colour has a light and a dark value (Engelbart's own two sets) and
/// follows the window's appearance, which `Theme` sets.
enum Palette {
    static let page = Color(light: 0xFFFFFF, dark: 0x0A0A0A)
    static let rail = Color(light: 0xFAFAFA, dark: 0x141414)
    static let tint = Color(light: 0xF5F5F5, dark: 0x1A1A1A)
    static let hover = Color(light: 0xF2F2F2, dark: 0x1F1F1F)
    static let active = Color(light: 0xEAEAEA, dark: 0x2A2A2A)
    static let edge = Color(light: 0xE2E2E2, dark: 0x2E2E2E)
    static let faint = Color(light: 0xC9C9C9, dark: 0x454545)
    static let grey = Color(light: 0x8F8F8F, dark: 0x8F8F8F)
    static let dim = Color(light: 0x4D4D4D, dark: 0xA0A0A0)
    static let ink = Color(light: 0x171717, dark: 0xEDEDED)
    /// Text on a filled ink button.
    static let onInk = Color(light: 0xFFFFFF, dark: 0x0A0A0A)
    static let red = Color(light: 0xE70022, dark: 0xFF5E63)
    static let blue = Color(light: 0x0070F3, dark: 0x3291FF)
    static let blueWash = Color(light: 0xE6F0FD, dark: 0x13243A)
}

/// Light or dark, chosen in Setup; dark unless changed.
enum Theme: String, Codable, CaseIterable {
    case dark, light

    var appearance: NSAppearance? { NSAppearance(named: self == .dark ? .darkAqua : .aqua) }
    var scheme: ColorScheme { self == .dark ? .dark : .light }
    var title: String { self == .dark ? "Dark" : "Light" }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }

    /// A colour that is `light` in a light window and `dark` in a dark one.
    init(light: UInt32, dark: UInt32) {
        func color(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let light = color(light), dark = color(dark)
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
}

extension Font {
    static let text = Font.system(size: 14.5)
    static let small = Font.system(size: 12.5)
    static let heading = Font.system(size: 20, weight: .semibold)
    static let label = Font.system(size: 14.5, weight: .medium)
}

/// The one filled button on a screen.
struct InkButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.label)
            .foregroundStyle(Palette.onInk)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(enabled ? Palette.ink : Palette.faint))
            .opacity(configuration.isPressed ? 0.86 : 1)
    }
}

/// Every other button: a grey wash.
struct QuietButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var tone = Palette.ink

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.text)
            .foregroundStyle(enabled ? tone : Palette.faint)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? Palette.active : Palette.tint))
    }
}

/// A row that washes grey under the pointer and sits darker when chosen.
struct RowBackground: ViewModifier {
    var selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Palette.active : hovering ? Palette.hover : Color.clear))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .onHover { hovering = $0 }
    }
}

extension View {
    func row(selected: Bool = false) -> some View { modifier(RowBackground(selected: selected)) }
}

/// A text field filled grey, with no border.
struct FilledField: ViewModifier {
    var pill = false

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.text)
            .padding(.horizontal, pill ? 14 : 10)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: pill ? 16 : 8).fill(Palette.tint))
    }
}

extension View {
    func filled(pill: Bool = false) -> some View { modifier(FilledField(pill: pill)) }

    /// Grey words in an empty field. A field's own prompt takes the page's
    /// ink colour, so it is drawn here instead.
    func placeholder(_ text: String, when empty: Bool) -> some View {
        overlay(alignment: .leading) {
            if empty { Text(text).foregroundStyle(Palette.grey).lineLimit(1).allowsHitTesting(false) }
        }
    }
}

/// A named group on a settings-like page: a quiet heading, then rows.
struct Block<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.small).foregroundStyle(Palette.grey)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A label on the left, a control on the right.
struct Setting<Control: View>: View {
    var label: String
    var problem = false
    @ViewBuilder var control: Control

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.text)
                .foregroundStyle(problem ? Palette.red : Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 12)
            control
        }
        .frame(minHeight: 32)
    }
}

/// A switch drawn in ink rather than the system's accent colour.
/// A switch drawn here rather than by AppKit, so it looks the same whether
/// or not the window is in front: blue when on.
struct InkToggle: View {
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button { isOn.toggle() } label: {
            Capsule()
                .fill(isOn ? Palette.blue : Palette.faint)
                .frame(width: 34, height: 20)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle().fill(Color.white).frame(width: 16, height: 16).padding(2)
                }
                .animation(.easeOut(duration: 0.12), value: isOn)
                .opacity(enabled ? 1 : 0.45)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }
}

enum QRCode {
    /// A QR code for some text, as crisp squares at any size.
    static func image(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

extension Date {
    /// "Today", "Yesterday", or the day in full.
    var dayHeading: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(self) { return "Today" }
        if calendar.isDateInYesterday(self) { return "Yesterday" }
        return formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    /// "20:49", the time of day as the notes and transcripts write it.
    var clock: String { Self.clockFormat.string(from: self) }
    /// "20:49:36"
    var clockSeconds: String { Self.secondsFormat.string(from: self) }

    private static let clockFormat = fixedFormat("HH:mm")
    private static let secondsFormat = fixedFormat("HH:mm:ss")

    private static func fixedFormat(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter
    }

    /// "Nov 21, 22:07"
    var stamp: String { "\(formatted(.dateTime.month(.abbreviated).day())), \(clock)" }

    /// "2 min ago", for things that just happened.
    var ago: String {
        let seconds = -timeIntervalSinceNow
        if seconds < 60 { return "just now" }
        return formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}
