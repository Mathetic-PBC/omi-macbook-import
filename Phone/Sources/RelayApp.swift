import OmiImportCore
import SwiftUI
import UIKit
import VisionKit

@main
struct OmiRelayApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var relay = Relay.shared

    init() {
        // Bluetooth is set up as the app starts, not when the screen
        // appears: iOS starts the app in the background for the pendant, and
        // then no screen ever does.
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let sample = environment["OMI_RELAY_SAMPLE"] {
            Relay.shared.loadSample(paired: sample != "unpaired")
            return
        }
        #endif
        Relay.shared.start()
        #if DEBUG
        if environment["OMI_RELAY_FIXTURE"] == "1" { Relay.shared.plantFixture() }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RelayView().environmentObject(relay).preferredColorScheme(.light)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// iOS started the app to say uploads finished while it wasn't running.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            Relay.shared.start()
            Relay.shared.uploader?.whenEventsDelivered = completionHandler
        }
    }
}

/// Engelbart's look, on a phone: one ink, a few greys, no shadows, light only.
enum Palette {
    static let tint = Color(red: 0.96, green: 0.96, blue: 0.96)
    static let active = Color(red: 0.918, green: 0.918, blue: 0.918)
    static let grey = Color(red: 0.56, green: 0.56, blue: 0.56)
    static let ink = Color(red: 0.09, green: 0.09, blue: 0.09)
    static let red = Color(red: 0.906, green: 0, blue: 0.133)
    static let blue = Color(red: 0, green: 0.44, blue: 0.953)
}

struct RelayView: View {
    @EnvironmentObject private var relay: Relay
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanning = false
    @State private var pasteRefused = false
    @State private var confirmingUnpair = false
    @State private var brightness = 50.0
    @State private var gain = 5.0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                pendant
                if relay.isPaired { mailbox } else { pair }
                if relay.connected, relay.pendant.muted != nil || relay.pendant.brightness != nil || relay.pendant.gain != nil { settings }
                options
                if !relay.rows.isEmpty { recent }
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 40)
        }
        .font(.system(size: 16))
        .foregroundStyle(Palette.ink)
        .background(Color.white)
        .refreshable { relay.syncNow() }
        .onAppear(perform: adopt)
        .onChange(of: relay.pendant) { _, _ in adopt() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                relay.reload()
                relay.syncNow()
            }
        }
        .sheet(isPresented: $scanning) {
            Scanner { text in
                if relay.pair(text) { scanning = false }
            }
            .ignoresSafeArea()
        }
        .confirmationDialog("Unpair from your Mac?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { relay.unpair() }
        } message: {
            Text("Recordings stay on this phone until you pair again.")
        }
    }

    // MARK: The pendant

    private var pendant: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(relay.pendantName ?? "Omi Relay").font(.system(size: 17, weight: .semibold))
                Spacer()
                if let battery = relay.battery {
                    Label("\(battery)%", systemImage: relay.pendant.charging == true ? "battery.100percent.bolt" : batterySymbol(battery))
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 14))
                        .foregroundStyle(battery <= 15 ? Palette.red : Palette.grey)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(headline)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(relay.connected && relay.pendant.muted == true ? Palette.red : Palette.ink)
                Text(detail).foregroundStyle(Palette.grey).fixedSize(horizontal: false, vertical: true)
                if let progress = relay.progress { ProgressView(value: progress).tint(Palette.ink).padding(.top, 4) }
            }
            if relay.connected, let muted = relay.pendant.muted {
                Button { relay.setMuted(!muted) } label: {
                    Text(muted ? "Unmute" : "Mute")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.ink))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var headline: String {
        guard relay.pendantName != nil else { return "No pendant yet" }
        guard relay.connected else { return "Out of reach" }
        return relay.pendant.muted == true ? "Muted" : "Recording"
    }

    private var detail: String {
        guard relay.pendantName != nil else {
            return "Have the pendant on and nearby. Remove the Omi app from this phone first: the pendant gives each recording to one app only."
        }
        guard relay.connected else { return "\(relay.pendantStatus). It keeps recording by itself until it is back." }
        var parts = [relay.pendantStatus]
        if let last = relay.pendant.lastAudio { parts.append("last audio \(ago(last))") }
        if relay.pendant.muted == true, !relay.pendant.muteIsOnPendant { parts.append("muted only while this phone is connected") }
        return parts.joined(separator: " · ")
    }

    // MARK: The mailbox

    private var mailbox: some View {
        section("Where recordings are") {
            line("On this phone", waitingText, problem: false)
            line("In the mailbox", relay.inMailbox.map { $0 == 0 ? "Nothing" : "\($0)" } ?? "…", problem: false)
            line("Your Mac last looked", relay.macSeen.map(ago) ?? "Not yet", problem: false)
            if relay.mailboxProblem || (!relay.waiting.isEmpty && relay.mailboxStatus != "Paired") {
                Text(relay.mailboxStatus)
                    .font(.system(size: 14))
                    .foregroundStyle(relay.mailboxProblem ? Palette.red : Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var waitingText: String {
        let waiting = relay.waiting
        guard let oldest = waiting.map(\.start).min() else { return "Nothing" }
        return "\(waiting.count), oldest \(ago(oldest))"
    }

    private var pair: some View {
        section("Pair with your Mac") {
            Text("Omi Import on your Mac shows a code in Setup, under Phone.")
                .foregroundStyle(Palette.grey)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if DataScannerViewController.isSupported {
                    Button { scanning = true } label: { pill("Scan the Code", filled: true) }.buttonStyle(.plain)
                }
                Button {
                    pasteRefused = !relay.pair(UIPasteboard.general.string ?? "")
                } label: {
                    pill("Paste the Link", filled: !DataScannerViewController.isSupported)
                }
                .buttonStyle(.plain)
            }
            if pasteRefused {
                Text("That isn't a pairing link. Use Copy Link on the Mac.").font(.system(size: 14)).foregroundStyle(Palette.red)
            }
        }
    }

    // MARK: Settings

    private var settings: some View {
        section("Pendant") {
            if relay.pendant.muted != nil {
                Toggle("One tap mutes, one more unmutes", isOn: $relay.tapMutes).tint(Palette.ink)
            }
            if relay.pendant.brightness != nil {
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text("Light"); Spacer(); Text("\(Int(brightness))%").foregroundStyle(Palette.grey) }
                    Slider(value: $brightness, in: 0...100, step: 5) { editing in
                        if !editing { relay.setBrightness(Int(brightness)) }
                    }
                    .tint(Palette.ink)
                }
            }
            if relay.pendant.gain != nil {
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text("Microphone"); Spacer(); Text("\(Int(gain))").foregroundStyle(Palette.grey) }
                    Slider(value: $gain, in: 0...8, step: 1) { editing in
                        if !editing { relay.setGain(Int(gain)) }
                    }
                    .tint(Palette.ink)
                }
            }
            HStack(spacing: 10) {
                Button { relay.buzz() } label: { pill("Buzz It", filled: false) }.buttonStyle(.plain)
                if let firmware = relay.pendant.firmware {
                    Spacer()
                    Text("Firmware \(firmware)").font(.system(size: 14)).foregroundStyle(Palette.grey)
                }
            }
        }
    }

    private var options: some View {
        section("This phone") {
            Toggle("Send over cellular", isOn: $relay.useCellular).tint(Palette.ink)
            Toggle("Tell me when the pendant is out of reach or low", isOn: $relay.alerts).tint(Palette.ink)
            HStack(spacing: 10) {
                ShareLink(item: Paths.log) { pill("Share the Log", filled: false) }.buttonStyle(.plain)
                if relay.pendantName != nil {
                    Button { relay.forgetPendant() } label: { pill("Forget Pendant", filled: false) }.buttonStyle(.plain)
                }
                if relay.isPaired {
                    Button { confirmingUnpair = true } label: { pill("Unpair", filled: false) }.buttonStyle(.plain)
                }
            }
        }
    }

    private var recent: some View {
        section("Lately") {
            ForEach(relay.rows.prefix(12)) { row in
                HStack {
                    Text(row.start.formatted(date: .abbreviated, time: .shortened))
                    Text(RecordingLayout.length(row.seconds)).foregroundStyle(Palette.grey)
                    Spacer()
                    Text(row.waiting ? "on this phone" : "sent").font(.system(size: 14)).foregroundStyle(Palette.grey)
                }
            }
        }
    }

    // MARK: Pieces

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 14)).foregroundStyle(Palette.grey)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ label: String, _ value: String, problem: Bool) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundStyle(problem ? Palette.red : Palette.grey)
        }
    }

    private func pill(_ title: String, filled: Bool) -> some View {
        Text(title)
            .font(.system(size: 15, weight: filled ? .medium : .regular))
            .foregroundStyle(filled ? Color.white : Palette.ink)
            .padding(.horizontal, 14)
            .frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 10).fill(filled ? Palette.ink : Palette.tint))
    }

    private func ago(_ date: Date) -> String {
        let seconds = -date.timeIntervalSinceNow
        if seconds < 60 { return "just now" }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }

    private func adopt() {
        brightness = Double(relay.pendant.brightness ?? 50)
        gain = Double(relay.pendant.gain ?? 5)
    }

    private func batterySymbol(_ level: Int) -> String {
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

/// The camera, looking for the Mac's QR code.
struct Scanner: UIViewControllerRepresentable {
    var found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void

        init(found: @escaping (String) -> Void) {
            self.found = found
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                if let text = code.payloadStringValue { found(text) }
            }
        }
    }
}
