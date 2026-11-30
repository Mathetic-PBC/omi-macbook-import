import AVFoundation
import CoreBluetooth
import OmiImportCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import VisionKit

/// Everything about the pendant and this phone that isn't needed at a glance.
struct DeviceView: View {
    @EnvironmentObject private var relay: Relay
    @ObservedObject private var firmware = FirmwareCenter.shared
    @StateObject private var permissions = Permissions()
    @Environment(\.theme) private var theme
    @AppStorage(Appearance.key) private var appearance = Appearance.dark.rawValue
    @Binding var path: [Screen]
    /// For snapshots: scroll to this section, open this question.
    var scrollTo: String?
    var showing: String?

    @State private var brightness = 50.0
    @State private var gain = 5.0
    @State private var confirmingClear = false
    @State private var clearProblem: String?
    @State private var confirmingUpdate: FirmwareCenter.Target?
    @State private var refusal: String?
    @State private var choosingFile = false
    @State private var confirmingForget = false
    @State private var confirmingUnpair = false
    @State private var scanning = false
    @State private var windows: [String] = []

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 28) {
                    pendant.id("pendant")
                    firmwareGroup.id("firmware")
                    storage.id("storage")
                    controls.id("controls")
                    mac.id("mac")
                    permissionsGroup.id("permissions")
                    diagnostics.id("diagnostics")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 40)
            }
            .onAppear {
                if let scrollTo { reader.scrollTo(scrollTo, anchor: .top) }
            }
        }
        .scrollIndicators(.hidden)
        .background(theme.bg.ignoresSafeArea())
        .navigationTitle("Device")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(theme.bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear(perform: appeared)
        .onChange(of: relay.pendant) { _, _ in adopt() }
        .confirmationDialog(clearTitle, isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                relay.clearStorage { clearProblem = $0 }
            }
        } message: {
            Text(clearMessage)
        }
        .confirmationDialog(updateTitle, isPresented: updateAsked, titleVisibility: .visible, presenting: confirmingUpdate) { target in
            if let seconds = uncopiedLoss {
                Button("Copy first") { relay.copyNow() }
                Button("Install anyway, lose \(formatLength(seconds))", role: .destructive) { firmware.install(target) }
            } else {
                Button("Install") { firmware.install(target) }
            }
        } message: { _ in
            Text(updateMessage)
        }
        .alert(refusal ?? "", isPresented: refused) { Button("OK", role: .cancel) {} }
        .confirmationDialog("Forget this pendant?", isPresented: $confirmingForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { relay.forgetPendant() }
        }
        .confirmationDialog("Unpair from the Mac?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { relay.unpair() }
        } message: {
            Text("What is waiting stays on this phone until you pair again.")
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.zip]) { result in
            if case .success(let url) = result { firmware.importFile(url) }
        }
        .sheet(isPresented: $scanning) {
            Scanner { text in if relay.pair(text) { scanning = false } }.ignoresSafeArea()
        }
    }

    // MARK: The pendant

    private var pendant: some View {
        RowGroup("Pendant") {
            if let name = relay.pendantName {
                // The model line says what it is; a name is worth a line only once it was changed.
                if name.lowercased() != "omi" { Line(label: "Name", value: name) }
            } else {
                Line(label: "Pendant", value: "None yet")
            }
            if let model = FirmwareCatalog.displayModel(relay.stats.device.model) { Line(label: "Model", value: model) }
            if let firmware = relay.pendant.firmware { Line(label: "Firmware", value: firmware) }
            if let hardware = relay.stats.device.hardware { Line(label: "Hardware", value: hardware) }
            if let maker = relay.stats.device.manufacturer { Line(label: "Maker", value: maker) }
            if let serial = relay.stats.device.serial { Line(label: "Serial", value: serial) }
            if let battery = relay.battery {
                Line(label: "Battery", value: relay.pendant.charging == true ? "\(battery)% charging" : "\(battery)%",
                     tone: battery <= 15 ? .problem : .plain)
            }
            Line(label: "Signal", value: relay.connected ? relay.stats.rssi.map { "\($0) dBm" } ?? "–" : "Out of reach")
            if relay.pendantName != nil {
                ActionRow(title: "Forget pendant", destructive: true) { confirmingForget = true }
            }
        }
    }

    // MARK: Firmware

    private var firmwareGroup: some View {
        RowGroup("Firmware") {
            if let latest = firmware.latest?.version {
                if let offered = firmware.offered {
                    Line(label: "Official", value: offered.version ?? latest, tone: .accent)
                    if !firmware.isBusy { ActionRow(title: "Update to \(offered.version ?? latest)") { ask(.official(offered)) } }
                } else {
                    Line(label: "Official", value: latest == relay.pendant.firmware ? "\(latest), installed" : latest)
                }
            } else {
                Line(label: "Official", value: firmware.checkProblem ?? "Not checked yet",
                     tone: firmware.checkProblem == nil ? .plain : .problem)
            }
            if let custom = firmware.custom {
                Line(label: custom.source == .mac ? "From the Mac" : "From Files", value: custom.version)
                if !firmware.isBusy { ActionRow(title: "Install \(shortVersion(custom.version))") { ask(.file(custom)) } }
            }
            if !firmware.isBusy { ActionRow(title: "Choose a file") { choosingFile = true } }
            if let problem = firmware.fileProblem { Line(label: "File", value: problem, tone: .problem) }
            switch firmware.phase {
            case .idle:
                if let result = firmware.result {
                    Line(label: "Last update", value: result, tone: firmware.resultIsProblem ? .problem : .plain)
                }
            case .uploading(let done):
                VStack(spacing: 0) {
                    Line(label: "Updating", value: "\(Int(done * 100))%")
                    Bar(value: done).padding(.horizontal, 16).padding(.bottom, 10)
                }
                ActionRow(title: "Stop") { firmware.cancel() }
            case .restarting:
                Line(label: "Updating", value: "Restarting")
            case .preparing, .waiting:
                Line(label: "Updating", value: "Starting")
            }
        }
    }

    private func shortVersion(_ version: String) -> String {
        version.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression).map { String(version[$0]) } ?? version
    }

    private var updateAsked: Binding<Bool> {
        Binding(get: { confirmingUpdate != nil }, set: { if !$0 { confirmingUpdate = nil } })
    }

    private var refused: Binding<Bool> {
        Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })
    }

    /// The gates first: those that can't be talked past are said and stop
    /// there; uncopied audio is asked about in the confirmation.
    private func ask(_ target: FirmwareCenter.Target) {
        switch firmware.gate(acceptLoss: true) {
        case .notConnected: refusal = "The pendant isn't connected."
        case .batteryLow(let level): refusal = "Charge the pendant to \(UpdateGate.minimumBattery)% first\(level.map { " (now \($0)%)" } ?? "")."
        case .copying: refusal = "A copy is running. Try when it's done."
        case .busy: refusal = "An update is already running."
        case .uncopied, nil: confirmingUpdate = target
        }
    }

    private var uncopiedLoss: Double? {
        if case .uncopied(let seconds) = firmware.gate(acceptLoss: false) { return seconds }
        return nil
    }

    private var updateTitle: String {
        "Install \(confirmingUpdate.map { shortVersion($0.version) } ?? "")?"
    }

    private var updateMessage: String {
        // The loss, if any, is on the button that accepts it.
        "About 3 min. Keep the pendant close.\nOne that shipped on 3.0.21 may discard it and stay on 3.0.21."
    }

    // MARK: Storage

    private var storage: some View {
        RowGroup("Storage") {
            if let ring = relay.stats.ring {
                Line(label: "Not yet copied", value: formatLength(Double(ring.unread) * CopiedTally.secondsPerRecord))
                Line(label: "Holds", value: "\(formatLength(Double(ring.capacity) * CopiedTally.secondsPerRecord)) · \(percent(ring.unread, of: UInt64(ring.capacity))) used")
                Line(label: "Dropped", value: ring.dropped == 0 ? "0" : "\(Int(ring.dropped).grouped) · \(formatLength(Double(ring.dropped) * CopiedTally.secondsPerRecord))",
                     tone: ring.dropped > 0 ? .problem : .plain)
            } else {
                Line(label: "Not yet copied", value: "–")
            }
            SwitchRow(title: "Auto sync", isOn: Binding(get: { relay.stats.autoSync }, set: { relay.setAutoSync($0) }))
            if !relay.stats.autoSync {
                ActionRow(title: relay.stats.copying ? "Copying" : "Copy now") { relay.copyNow() }
                    .disabled(relay.stats.copying || !relay.connected)
            }
            ActionRow(title: relay.stats.clearing ? "Clearing" : "Clear…", destructive: true) { confirmingClear = true }
                .disabled(!relay.connected || relay.stats.copying || relay.stats.clearing || relay.stats.holding)
            if let clearProblem { Line(label: "Not cleared", value: clearProblem, tone: .problem) }
        }
    }

    private func percent(_ part: UInt64, of whole: UInt64) -> String {
        guard whole > 0 else { return "0%" }
        let value = Double(part) / Double(whole) * 100
        return value > 0 && value < 1 ? "<1%" : "\(Int(value.rounded()))%"
    }

    private var clearTitle: String { "Clear the pendant?" }

    private var clearMessage: String {
        guard let ring = relay.stats.ring, ring.unread > 0 else { return "Nothing on it is waiting to be copied." }
        return "\(formatLength(Double(ring.unread) * CopiedTally.secondsPerRecord)) not yet copied will be lost."
    }

    // MARK: Controls and appearance

    private var controls: some View {
        RowGroup("Controls") {
            if relay.pendant.brightness != nil || relay.isSample {
                SliderRow(title: "Light", value: "\(Int(brightness))%", level: $brightness, range: 0...100, step: 5) {
                    relay.setBrightness(Int(brightness))
                }
            }
            if relay.pendant.gain != nil || relay.isSample {
                SliderRow(title: "Microphone", value: "\(Int(gain))", level: $gain, range: 0...8, step: 1) {
                    relay.setGain(Int(gain))
                }
            }
            SwitchRow(title: "Tap to mute", isOn: $relay.tapMutes)
            HStack {
                Text("Appearance").foregroundStyle(theme.ink)
                Spacer()
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
            }
            .font(Fonts.row)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
        }
    }

    // MARK: The Mac

    private var mac: some View {
        RowGroup("Mac") {
            if relay.isPaired {
                Line(label: "Paired", value: relay.macSeen.map { "looked \($0.ago)" } ?? "not seen yet",
                     tone: relay.mailboxProblem ? .problem : .plain)
                if relay.mailboxProblem { Line(label: "Mailbox", value: "code not known", tone: .problem) }
                ActionRow(title: "Unpair", destructive: true) { confirmingUnpair = true }
            } else {
                if DataScannerViewController.isSupported {
                    ActionRow(title: "Scan the Mac's code") { scanning = true }
                }
                ActionRow(title: "Paste the link") { _ = relay.pair(UIPasteboard.general.string ?? "") }
            }
        }
    }

    // MARK: Permissions

    private var permissionsGroup: some View {
        RowGroup("Permissions") {
            ForEach(Permissions.Kind.allCases, id: \.self) { kind in
                let state = permissions.state(kind)
                if state == .allowed {
                    Line(label: kind.title, value: "Allowed")
                } else {
                    ActionRow(title: kind.title, value: state == .unasked ? "Ask" : "Open Settings") {
                        permissions.act(kind)
                    }
                }
            }
        }
    }

    // MARK: Diagnostics

    private var diagnostics: some View {
        RowGroup("Diagnostics") {
            Line(label: "Connection", value: connection)
            if let ring = relay.stats.ring {
                Line(label: "Ring read", value: Int(ring.readSeq).grouped)
                Line(label: "Ring written", value: Int(ring.writeSeq).grouped)
                Line(label: "Ring holds", value: Int(ring.capacity).grouped)
                if let at = relay.stats.ringAt { Line(label: "Asked", value: at.ago) }
            }
            ForEach(Array(windows.enumerated()), id: \.offset) { index, window in
                Line(label: index == 0 ? "Copy rate" : "", value: window)
            }
            Line(label: "Live audio", value: liveAudio)
            ActionRow(title: "Log", chevron: true) { path.append(.log) }
        }
    }

    private var connection: String {
        guard relay.connected else { return relay.pendantStatus }
        var parts: [String] = []
        if let since = relay.stats.connectedAt { parts.append(formatLength(-since.timeIntervalSinceNow)) }
        if let mtu = relay.stats.mtu { parts.append("MTU \(mtu)") }
        return parts.isEmpty ? "Connected" : parts.joined(separator: " · ")
    }

    private var liveAudio: String {
        let heard = relay.stats.liveHeard, lost = relay.stats.liveLost
        guard heard + lost > 0 else { return "Off" }
        let share = Double(lost) / Double(heard + lost) * 100
        return "\(lost.grouped) of \(heard.grouped) lost · \(String(format: share < 0.1 && lost > 0 ? "%.2f%%" : "%.1f%%", share))"
    }

    // MARK: Pieces

    private func appeared() {
        adopt()
        permissions.refresh(sample: relay.isSample)
        windows = Self.recentWindows(sample: relay.isSample)
        firmware.check()
        guard let showing else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            switch showing {
            case "clear": confirmingClear = true
            case "update": if let offered = firmware.offered ?? firmware.latest { confirmingUpdate = .official(offered) }
            case "install": if let custom = firmware.custom { confirmingUpdate = .file(custom) }
            default: break
            }
        }
    }

    private func adopt() {
        brightness = Double(relay.pendant.brightness ?? 50)
        gain = Double(relay.pendant.gain ?? 5)
    }

    /// The last few copy windows, from the log's "window: 2700 records in
    /// 31.2 s, 37 KB/s" lines: "37 KB/s · 2,700 in 31 s".
    static func recentWindows(sample: Bool) -> [String] {
        let lines: [String] = sample
            ? ["window: 2700 records in 31.2 s, 37 KB/s", "window: 2700 records in 29.8 s, 39 KB/s", "window: 1210 records in 14.1 s, 37 KB/s"]
            : Array(Log.tail(3000).filter { $0.contains(" window: ") }.suffix(3).reversed())
        return lines.compactMap { line in
            guard let range = line.range(of: #"window: (\d+) records in ([\d.]+) s, (\d+) KB/s"#, options: .regularExpression) else { return nil }
            let numbers = line[range].split(whereSeparator: { !$0.isNumber && $0 != "." }).map(String.init)
            guard numbers.count >= 3, let records = Int(numbers[0]), let seconds = Double(numbers[1]) else { return nil }
            return "\(numbers[2]) KB/s · \(records.grouped) in \(Int(seconds.rounded())) s"
        }
    }
}

/// The log, newest at the bottom, to read or share.
struct LogView: View {
    @EnvironmentObject private var relay: Relay
    @Environment(\.theme) private var theme
    @State private var lines: [String] = []

    private static let sample = [
        "09:02:11 connected: MTU 498",
        "09:02:11 firmware 3.0.21",
        "09:02:12 ring 2: read 4,183,200, written 4,213,540, holds 1,500,000",
        "09:02:43 window: 2700 records in 31.2 s, 37 KB/s",
        "09:03:13 window: 2700 records in 29.8 s, 39 KB/s",
        "09:03:27 window: 1210 records in 14.1 s, 37 KB/s",
        "09:03:27 caught up: 30,340 records",
        "09:03:28 recording 2026-11-30 08-14-55: 48 min, 9.6 MB, sealed",
        "09:03:31 mailbox: sent 2026-11-30 08-14-55",
        "09:31:40 live: 41,210 heard, 6 lost",
        "09:40:58 mailbox: the Mac has 3",
    ]

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line).font(Fonts.mono).foregroundStyle(theme.mut).textSelection(.enabled).id(index)
                    }
                }
                .padding(16)
            }
            .onAppear {
                lines = relay.isSample ? Self.sample : Log.tail(400).map(Self.short)
                if lines.isEmpty { lines = ["Nothing logged yet."] }
                DispatchQueue.main.async { reader.scrollTo(lines.count - 1, anchor: .bottom) }
            }
        }
        .background(theme.bg.ignoresSafeArea())
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(theme.bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ShareLink(item: Paths.log) { Text("Share").foregroundStyle(theme.acc) }
        }
    }

    /// "2026-11-30T00:12:03.120Z firmware 3.0.21" → "00:12:03 firmware 3.0.21", in local time.
    static func short(_ line: String) -> String {
        guard let space = line.firstIndex(of: " ") else { return line }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: String(line[..<space])) else { return line }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)) + String(line[space...])
    }
}

/// Bluetooth, notifications and the camera: what was allowed, and a button
/// that asks or opens Settings.
@MainActor
final class Permissions: ObservableObject {
    enum Kind: CaseIterable {
        case bluetooth, notifications, camera

        var title: String {
            switch self {
            case .bluetooth: return "Bluetooth"
            case .notifications: return "Notifications"
            case .camera: return "Camera"
            }
        }
    }

    enum Status { case allowed, refused, unasked }

    @Published private var states: [Kind: Status] = [:]

    func state(_ kind: Kind) -> Status { states[kind] ?? .unasked }

    func refresh(sample: Bool = false) {
        if sample {
            states = [.bluetooth: .allowed, .notifications: .allowed, .camera: .unasked]
            return
        }
        switch CBManager.authorization {
        case .allowedAlways: states[.bluetooth] = .allowed
        case .notDetermined: states[.bluetooth] = .unasked
        default: states[.bluetooth] = .refused
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: states[.camera] = .allowed
        case .notDetermined: states[.camera] = .unasked
        default: states[.camera] = .refused
        }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: states[.notifications] = .allowed
            case .notDetermined: states[.notifications] = .unasked
            default: states[.notifications] = .refused
            }
        }
    }

    func act(_ kind: Kind) {
        guard state(kind) == .unasked else {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            return
        }
        switch kind {
        case .bluetooth:
            // Bluetooth is asked for when the app first starts its link; once
            // asked, only Settings can change it.
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        case .notifications:
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
                Task { @MainActor in self.refresh() }
            }
        case .camera:
            AVCaptureDevice.requestAccess(for: .video) { _ in Task { @MainActor in self.refresh() } }
        }
    }
}
