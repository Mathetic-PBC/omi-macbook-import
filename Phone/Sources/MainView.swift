import OmiImportCore
import SwiftUI
import UIKit
import VisionKit

enum Screen: Hashable {
    case device, log
}

/// The pendant at a glance: recording or muted, and where its audio is.
struct MainView: View {
    @EnvironmentObject private var relay: Relay
    @ObservedObject private var firmware = FirmwareCenter.shared
    @Environment(\.theme) private var theme
    @Binding var path: [Screen]
    var frozenMute: Double?
    @State private var scanning = false
    @State private var pasteRefused = false

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                header
                VStack(spacing: 12) {
                    MuteControl(muted: relay.isMuted, present: relay.connected, frozenAt: frozenMute) {
                        relay.setMuted(!relay.isMuted)
                    }
                    Text(caption)
                        .font(Fonts.small)
                        .foregroundStyle(theme.mut)
                        .monospacedDigit()
                        .frame(height: 18)
                }
                .padding(.top, 36)
                .padding(.bottom, 40)
                VStack(spacing: 20) {
                    where_
                    if !relay.stats.autoSync {
                        Pill(title: relay.stats.copying ? "Copying" : "Copy now", filled: true) { relay.copyNow() }
                            .disabled(relay.stats.copying || !relay.connected)
                            .opacity(relay.stats.copying || !relay.connected ? 0.4 : 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if firmware.isBusy || relay.stats.holding { updating }
                    if !relay.isPaired { pairing }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .background(theme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .refreshable { relay.refresh() }
        .sheet(isPresented: $scanning) {
            Scanner { text in if relay.pair(text) { scanning = false } }.ignoresSafeArea()
        }
    }

    private var header: some View {
        HStack {
            Text("Engelbart").font(Fonts.brand).foregroundStyle(theme.ink)
            Spacer()
            Button { path.append(.device) } label: {
                Text("Device").font(Fonts.button).foregroundStyle(theme.acc)
                    .padding(.vertical, 8)
                    .padding(.leading, 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
    }

    /// One line under the control: the battery and the link.
    private var caption: String {
        guard relay.pendantName != nil else { return "Looking for the pendant" }
        var parts: [String] = []
        if let battery = relay.battery { parts.append(relay.pendant.charging == true ? "\(battery)% charging" : "\(battery)%") }
        if relay.connected {
            parts.append(relay.isMuted && relay.muteOnPhone ? "Muted on this phone only" : "Connected")
        } else {
            parts.append("Out of reach")
            // Firmware with no mute of its own records while away, whatever was asked.
            if relay.isMuted, relay.pendant.firmware != nil, !relay.pendant.muteIsOnPendant { parts.append("records while away") }
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Where the audio is

    private var where_: some View {
        RowGroup {
            VStack(spacing: 0) {
                Line(label: "On the pendant", value: onPendant)
                if let progress = relay.progress, relay.stats.copying {
                    Bar(value: progress).padding(.horizontal, 16).padding(.bottom, 10)
                }
            }
            Line(label: "Waiting for the Mac", value: waitingForMac, tone: relay.isPaired ? .plain : .problem)
            Line(label: "Copied today", value: copiedToday)
        }
    }

    private var onPendant: String {
        guard let ring = relay.stats.ring, let at = relay.stats.ringAt else { return "–" }
        var seconds = Double(ring.unread) * CopiedTally.secondsPerRecord
        if !relay.connected {
            // It has kept recording since it was last asked, unless muted on the pendant.
            let mutedThere = relay.pendant.muteIsOnPendant && relay.isMuted
            if !mutedThere { seconds += Date().timeIntervalSince(at) }
            return "≈ \(formatLength(seconds))"
        }
        if seconds < 1 { return "Nothing" }
        if relay.stats.copying, let progress = relay.progress { return "\(Int(progress * 100))% · \(formatLength(seconds))" }
        return formatLength(seconds)
    }

    private var waitingForMac: String {
        let onPhone = relay.waiting
        let count = onPhone.count + (relay.isPaired ? relay.inMailbox?.items ?? 0 : 0)
        let bytes = onPhone.reduce(0) { $0 + $1.bytes } + (relay.isPaired ? relay.inMailbox?.bytes ?? 0 : 0)
        guard relay.isPaired else { return count == 0 ? "Not paired" : "\(count) · \(formatMB(bytes)) · not paired" }
        return count == 0 ? "Nothing" : "\(count) · \(formatMB(bytes))"
    }

    private var copiedToday: String {
        let today = relay.stats.copiedToday
        guard today.bytes > 0 else { return "Nothing yet" }
        return "\(formatMB(today.bytes)) · \(formatLength(today.seconds))"
    }

    // MARK: Now and then

    private var updating: some View {
        RowGroup {
            VStack(spacing: 0) {
                Line(label: "Updating firmware", value: firmwareProgress)
                if case .uploading(let done) = firmware.phase {
                    Bar(value: done).padding(.horizontal, 16).padding(.bottom, 10)
                }
            }
        }
    }

    private var firmwareProgress: String {
        switch firmware.phase {
        case .uploading(let done): return "\(Int(done * 100))%"
        case .restarting: return "Restarting"
        default: return "Starting"
        }
    }

    private var pairing: some View {
        RowGroup("Mac") {
            if DataScannerViewController.isSupported {
                ActionRow(title: "Scan the Mac's code") { scanning = true }
            }
            ActionRow(title: "Paste the link") { pasteRefused = !relay.pair(UIPasteboard.general.string ?? "") }
            if pasteRefused { Line(label: "Pasted", value: "not a pairing link", tone: .problem) }
        }
    }
}

/// Megabytes, as the screens count them: "84 MB", "0.4 MB", "1.2 GB".
func formatMB(_ bytes: Int) -> String {
    let megabytes = Double(bytes) / 1_000_000
    if megabytes >= 1000 { return String(format: "%.1f GB", megabytes / 1000) }
    if megabytes >= 10 { return "\(Int(megabytes.rounded())) MB" }
    return String(format: "%.1f MB", megabytes)
}
