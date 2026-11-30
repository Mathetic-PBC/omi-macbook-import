import AppKit
import OmiImportCore
import SwiftUI
import UniformTypeIdentifiers

/// The pendant as the phone last described it, and its settings: the
/// phone's device page, from here. This Mac never talks to the pendant: a
/// change is left in the mailbox and the phone carries it out the next time
/// it looks, within about a minute.
struct PendantPane: View {
    @EnvironmentObject private var controller: ImportController
    @State private var brightness = 50.0
    @State private var gain = 5.0
    @State private var confirmingClear = false

    /// Records the pendant writes a second: 50 Opus frames of 32 kbit/s,
    /// each with its length byte, in 440-byte payloads.
    static let recordsPerSecond = (32_000.0 / 8 + 50) / Double(PendantRecord.payloadSize)

    var body: some View {
        Page(title: controller.pendant?.model ?? "Pendant") {
            if let pendant = controller.pendant {
                Block(title: "Now") {
                    Setting(label: state(pendant), problem: !pendant.connected) {
                        if let muted = pendant.muted, pendant.connected {
                            Button(showsMuted(muted) ? "Unmute" : "Mute") { controller.wish { $0.muted = !showsMuted(muted) } }
                                .buttonStyle(InkButton())
                        }
                    }
                    if let battery = pendant.battery {
                        Setting(label: "Battery") { value("\(battery)%\(pendant.charging == true ? ", charging" : "")") }
                    }
                    if let storage = storage(pendant) {
                        Setting(label: "On the pendant") { value(storage) }
                    }
                    if let copied = pendant.copiedToday, copied.day == CopiedToday.key(for: Date()) {
                        Setting(label: "Copied today") {
                            value("\(formatBytes(copied.bytes)) · \(RecordingLayout.length(copied.seconds))")
                        }
                    }
                    if pendant.onPhone > 0 {
                        Setting(label: "On your phone") { value("\(pendant.onPhone)") }
                    }
                    if let waiting = controller.mailboxCounts?.waiting, waiting.items > 0 {
                        Setting(label: "In the mailbox") { value("\(waiting.items) · \(formatBytes(waiting.bytes))") }
                    }
                }

                Block(title: "Settings") {
                    if pendant.muted != nil {
                        Setting(label: "Tap to mute") {
                            InkToggle(isOn: Binding(
                                get: { controller.wishes?.tapMutes ?? pendant.tapMutes },
                                set: { on in controller.wish { $0.tapMutes = on } }))
                        }
                    }
                    if pendant.brightness != nil {
                        Setting(label: "Light") {
                            Slider(value: $brightness, in: 0...100, step: 5) { editing in
                                if !editing { controller.wish { $0.brightness = Int(brightness) } }
                            }
                            .tint(Palette.blue)
                            .frame(width: 200)
                            value("\(Int(brightness))%").frame(width: 40, alignment: .trailing)
                        }
                    }
                    if pendant.gain != nil {
                        Setting(label: "Microphone") {
                            Slider(value: $gain, in: 0...8, step: 1) { editing in
                                if !editing { controller.wish { $0.gain = Int(gain) } }
                            }
                            .tint(Palette.blue)
                            .frame(width: 200)
                            value("\(Int(gain))").frame(width: 40, alignment: .trailing)
                        }
                    }
                    Setting(label: "Copy automatically") {
                        InkToggle(isOn: Binding(
                            get: { controller.wishes?.autoSync ?? true },
                            set: { on in controller.wish { $0.autoSync = on } }))
                    }
                    if controller.wishes != nil {
                        value("Sent to your phone").font(.small)
                    }
                }

                Block(title: "Firmware") {
                    Setting(label: firmwareLine(pendant)) {
                        if let latest = pendant.latestFirmware, let current = pendant.firmware, latest != current {
                            Button(controller.wishes?.firmwareUpdate == latest ? "Asked" : "Update") {
                                controller.wish { $0.firmwareUpdate = latest }
                            }
                            .buttonStyle(InkButton())
                            .disabled(controller.wishes?.firmwareUpdate == latest || !pendant.connected)
                        }
                        Button("Custom…", action: chooseFirmware).buttonStyle(QuietButton())
                    }
                    if let status = controller.firmwareStatus {
                        value(status).font(.small)
                    }
                }

                Block(title: "Device") {
                    if let model = pendant.model { Setting(label: "Model") { value(model) } }
                    if let revision = pendant.hardwareRevision { Setting(label: "Hardware") { value(revision) } }
                    if let serial = pendant.serial { Setting(label: "Serial") { value(serial) } }
                    Setting(label: "Last report") { value(pendant.at.ago) }
                    Setting(label: "Storage") {
                        Button("Clear…") { confirmingClear = true }
                            .buttonStyle(QuietButton(tone: Palette.red))
                            .disabled(!pendant.connected)
                    }
                }
            } else {
                Text(controller.settings.mailbox == nil ? "Pair your phone in Setup" : "Nothing from your phone yet")
                    .foregroundStyle(Palette.grey)
            }
        }
        .onAppear(perform: adopt)
        .onChange(of: controller.pendant) { _, _ in if controller.wishes == nil { adopt() } }
        .confirmationDialog("Clear the pendant's storage?", isPresented: $confirmingClear) {
            Button("Clear", role: .destructive) { controller.wish { $0.clearStorage = Date() } }
        } message: {
            Text(clearMessage)
        }
    }

    private func value(_ text: String) -> some View {
        Text(text).foregroundStyle(Palette.grey).monospacedDigit()
    }

    private var clearMessage: String {
        guard let unread = controller.pendant?.ringUnread, unread > 0 else { return "Everything on it is deleted." }
        return "\(RecordingLayout.length(Double(unread) / Self.recordsPerSecond)) not yet copied is lost."
    }

    /// Mute as asked for, until the phone says what it is.
    private func showsMuted(_ reported: Bool) -> Bool { controller.wishes?.muted ?? reported }

    private func state(_ pendant: PendantReport) -> String {
        guard pendant.connected else { return "Away since \(pendant.at.formatted(date: .omitted, time: .shortened))" }
        return showsMuted(pendant.muted ?? false) ? "Muted" : "Recording"
    }

    /// "≈ 2 h 10 min to copy · 25% full"
    private func storage(_ pendant: PendantReport) -> String? {
        guard let unread = pendant.ringUnread else { return nil }
        var parts = [unread == 0 ? "All copied" : "≈ \(RecordingLayout.length(Double(unread) / Self.recordsPerSecond)) to copy"]
        if let capacity = pendant.ringCapacity, capacity > 0 {
            parts.append("\(Int((Double(unread) / Double(capacity) * 100).rounded()))% full")
        }
        return parts.joined(separator: " · ")
    }

    private func firmwareLine(_ pendant: PendantReport) -> String {
        let current = pendant.firmware ?? "Unknown"
        guard let latest = pendant.latestFirmware, latest != current else { return current }
        return "\(current), \(latest) out"
    }

    private func chooseFirmware() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        panel.prompt = "Send to Phone"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        controller.sendFirmware(url)
    }

    private func adopt() {
        brightness = Double(controller.pendant?.brightness ?? 50)
        gain = Double(controller.pendant?.gain ?? 5)
    }
}
