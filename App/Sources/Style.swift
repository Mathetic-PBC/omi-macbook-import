import AppKit
import SwiftUI

/// Engelbart's look: one ink, a few greys, one blue, no shadows, light only.
enum Palette {
    static let page = Color.white
    static let rail = Color(hex: 0xFAFAFA)
    static let tint = Color(hex: 0xF5F5F5)
    static let hover = Color(hex: 0xF2F2F2)
    static let active = Color(hex: 0xEAEAEA)
    static let edge = Color(hex: 0xE2E2E2)
    static let faint = Color(hex: 0xC9C9C9)
    static let grey = Color(hex: 0x8F8F8F)
    static let dim = Color(hex: 0x4D4D4D)
    static let ink = Color(hex: 0x171717)
    static let red = Color(hex: 0xE70022)
    static let blue = Color(hex: 0x0070F3)
    static let blueWash = Color(hex: 0xE6F0FD)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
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
            .foregroundStyle(Color.white)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(enabled ? Palette.ink : Palette.faint))
            .opacity(configuration.isPressed ? 0.8 : 1)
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
struct InkToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch).tint(Palette.ink).controlSize(.small)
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

    /// "2 min ago", for things that just happened.
    var ago: String {
        let seconds = -timeIntervalSinceNow
        if seconds < 60 { return "just now" }
        return formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}
