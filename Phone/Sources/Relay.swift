import Foundation
import OmiImportCore
import SwiftUI
import UIKit
import UserNotifications

/// The app's state: the pendant, the mailbox, and what is passing between
/// them. Everything the screens show comes from here.
@MainActor
final class Relay: ObservableObject {
    static let shared = Relay()

    // The pendant.
    @Published private(set) var pendantName = UserDefaults.standard.string(forKey: "pendantName")
    @Published private(set) var pendantStatus = "Starting"
    @Published private(set) var connected = false
    @Published private(set) var battery: Int?
    @Published private(set) var pendant = PendantSettings()
    @Published private(set) var stats = PendantStats(autoSync: UserDefaults.standard.object(forKey: "autoSync") as? Bool ?? true,
                                                     wantMuted: UserDefaults.standard.object(forKey: "wantMuted") as? Bool)
    /// How far a copy off the pendant has got, 0 to 1; nil when none is under way.
    @Published private(set) var progress: Double?
    @Published var tapMutes = UserDefaults.standard.object(forKey: "tapMutes") as? Bool ?? true {
        didSet { link?.setTapMutes(tapMutes) }
    }

    // The mailbox.
    @Published private(set) var pairing = SavedPairing.value
    @Published private(set) var mailboxStatus = "Not paired"
    @Published private(set) var mailboxProblem = false
    /// Recordings in the mailbox the Mac hasn't collected, and their size.
    @Published private(set) var inMailbox: MailboxCounts.Count?
    /// When the Mac last looked in the mailbox.
    @Published private(set) var macSeen: Date?
    @Published private(set) var rows: [Row] = []

    /// One recording that passed through this phone lately.
    struct Row: Identifiable, Equatable {
        var id: String { file }
        var file: String
        var start: Date
        var seconds: Double
        var bytes: Int
        /// Still on the phone: the mailbox doesn't have it yet.
        var waiting: Bool
    }

    let layout = RecordingLayout(folder: Paths.recordings)
    private(set) var link: PendantLink?
    private(set) var uploader: Uploader?
    private var timer: Timer?
    private(set) var isSample = false
    private var lastVisit = Date.distantPast
    private var lastReport: PendantReport?
    private var visiting = false
    /// The notes as of the last visit, and the mailbox's clock then: each
    /// visit asks only for what changed since, a couple of minutes back.
    private var notes: [String: String] = [:]
    private var notesAsOf: String?

    var waiting: [Row] { rows.filter(\.waiting) }
    var isPaired: Bool { pairing != nil }
    /// Muted as last asked for; what the pendant says while it is connected.
    var isMuted: Bool { stats.wantMuted ?? pendant.muted ?? false }
    /// The mute lives on this phone (firmware with none of its own): it
    /// holds only while the pendant is connected.
    var muteOnPhone: Bool { connected && !pendant.muteIsOnPendant && pendant.muted != nil }
    /// Seconds of audio on the pendant not yet copied.
    var uncopied: Double? { stats.ring.map { Double($0.unread) * CopiedTally.secondsPerRecord } }

    func start() {
        guard link == nil else { return }
        Paths.protectForOvernight()
        SavedPairing.ensureReadableWhileLocked()
        reload()
        let uploader = Uploader(relay: self, layout: layout)
        self.uploader = uploader
        uploader.configure(link: pairing)
        if pairing != nil { mailboxStatus = "Paired" }
        let link = PendantLink(relay: self, layout: layout)
        self.link = link
        link.start(pendant: UserDefaults.standard.string(forKey: "pendant").flatMap(UUID.init(uuidString:)))
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        if pairing != nil { Alerts.ask() }
        FirmwareCenter.shared.start(relay: self)
        logPhoneState()
        tick()
    }

    /// Lock and foreground changes in the log, so a copy's speed can be read
    /// against them: the same signal has copied at 7 and at 20 KB/s.
    private func logPhoneState() {
        let center = NotificationCenter.default
        let lines: [(Notification.Name, String)] = [
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "phone locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "phone unlocked"),
            (UIApplication.didEnterBackgroundNotification, "app in the background"),
            (UIApplication.willEnterForegroundNotification, "app in front"),
        ]
        for (name, line) in lines {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in Log.write(line) }
        }
        let app = UIApplication.shared
        let state = switch app.applicationState {
        case .active: "in front"
        case .background: "in the background"
        default: "starting"
        }
        Log.write("app \(state), phone \(app.isProtectedDataAvailable ? "unlocked" : "locked")")
    }

    func reload() {
        guard !isSample else { return }
        let folder = layout.folder
        rows = Ledger.load(from: layout.ledgerURL).recordings.map {
            Row(file: $0.file, start: $0.start, seconds: $0.seconds, bytes: $0.bytes,
                waiting: FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.file).path))
        }.sorted { $0.start > $1.start }
    }

    // MARK: From the screen

    /// Takes what the Mac's QR code says. False when it isn't a pairing link.
    func pair(_ text: String) -> Bool {
        guard let link = PairingLink(text), SavedPairing.save(link) else { return false }
        pairing = link
        setMailboxStatus("Paired")
        uploader?.configure(link: link)
        Alerts.ask()
        notes = [:]
        notesAsOf = nil
        lastVisit = .distantPast
        tick()
        return true
    }

    func unpair() {
        SavedPairing.remove()
        pairing = nil
        inMailbox = nil
        macSeen = nil
        notes = [:]
        notesAsOf = nil
        setMailboxStatus("Not paired")
        uploader?.configure(link: nil)
    }

    func forgetPendant() {
        link?.forget()
        UserDefaults.standard.removeObject(forKey: "pendant")
        UserDefaults.standard.removeObject(forKey: "pendantName")
        pendantName = nil
        battery = nil
        pendant = PendantSettings()
        connected = false
    }

    /// The app came to the front: send what is waiting and look in the
    /// mailbox now; ask the pendant too, unless auto sync is off.
    func refresh() {
        if stats.autoSync { link?.copyNow() }
        uploader?.kick()
        lastVisit = .distantPast
        tick()
    }

    /// "Copy now": one copy, whether auto sync is on or not.
    func copyNow() {
        link?.copyNow()
        uploader?.kick()
    }

    func setMuted(_ muted: Bool) {
        stats.wantMuted = muted
        if connected, pendant.muted != nil { pendant.muted = muted }
        link?.setMuted(muted)
    }

    func setBrightness(_ value: Int) {
        pendant.brightness = value
        link?.setBrightness(value)
    }

    func setGain(_ value: Int) {
        pendant.gain = value
        link?.setGain(value)
    }

    func setAutoSync(_ on: Bool) {
        stats.autoSync = on
        link?.setAutoSync(on)
    }

    func clearStorage(done: @escaping (String?) -> Void) {
        guard let link else { return done("The pendant isn't connected.") }
        link.clearStorage { problem in
            done(problem)
            if problem == nil { self.lastVisit = .distantPast }
        }
    }

    // MARK: From the pendant

    func setPendantStatus(_ text: String) { pendantStatus = text }
    func setProgress(_ value: Double?) { progress = value }

    func setBattery(_ level: Int) {
        battery = level
        Alerts.battery(level)
    }

    func setStats(_ stats: PendantStats) {
        self.stats = stats
    }

    func setPendant(_ settings: PendantSettings, connected: Bool) {
        let was = self.connected
        let firmwareWas = pendant.firmware
        pendant = settings
        self.connected = connected
        if was != connected {
            connected ? Alerts.cameBack() : Alerts.wentAway()
            if !connected { FirmwareCenter.shared.pendantLeft() }
            lastVisit = .distantPast
        }
        if settings.firmware != firmwareWas { FirmwareCenter.shared.check() }
        tick()
    }

    /// The pendant said its firmware, as on every connection.
    func firmwareRead(_ firmware: String) {
        FirmwareCenter.shared.pendantRuns(firmware)
    }

    func remember(pendant identifier: UUID, name: String) {
        UserDefaults.standard.set(identifier.uuidString, forKey: "pendant")
        UserDefaults.standard.set(name, forKey: "pendantName")
        pendantName = name
    }

    var pendantIdentifier: UUID? {
        UserDefaults.standard.string(forKey: "pendant").flatMap(UUID.init(uuidString:))
    }

    /// A recording was finished: show it, and send it.
    func didWrite() {
        reload()
        uploader?.kick()
    }

    // MARK: From the mailbox

    func setMailboxStatus(_ text: String, problem: Bool = false) {
        mailboxStatus = text
        mailboxProblem = problem
    }

    /// A recording reached the mailbox.
    func didSend() {
        reload()
        var count = inMailbox ?? MailboxCounts.Count(items: 0, bytes: 0)
        count.items += 1
        inMailbox = count
    }

    /// Every half minute the app is awake, and whenever something changed:
    /// send what is waiting, and at most once a minute look in the mailbox
    /// for what the Mac wants and say how the pendant is.
    func tick() {
        guard !isSample else { return }
        // Started by iOS before the phone was first unlocked (after a
        // restart), the keychain said nothing: ask again until it does.
        if pairing == nil, let saved = SavedPairing.value {
            pairing = saved
            setMailboxStatus("Paired")
            uploader?.configure(link: saved)
        }
        guard let client = uploader?.client else { return }
        if !waiting.isEmpty { uploader?.kick() }
        guard !visiting, Date().timeIntervalSince(lastVisit) >= 55 else { return }
        visiting = true
        lastVisit = Date()
        // A visit is a few seconds of network; asked for, iOS lets it finish
        // when the phone locks or the app goes to the background mid-way.
        let background = UIApplication.shared.beginBackgroundTask(withName: "mailbox") {}
        Task {
            defer {
                visiting = false
                UIApplication.shared.endBackgroundTask(background)
            }
            do {
                let visit = try await client.sync(after: notesAsOf)
                notes.merge(visit.notes) { _, new in new }
                notesAsOf = Self.overlap(visit.now)
                inMailbox = visit.count.waiting
                macSeen = note(MailboxNote.mac, as: MacReport.self, keys: client.keys)?.at
                FirmwareCenter.shared.mailboxNotes(notes, keys: client.keys)
                if let wishes = note(MailboxNote.wishes, as: PendantWishes.self, keys: client.keys) { carryOut(wishes) }
                let report = report()
                if report.changed(from: lastReport) {
                    try await client.leave(report, as: MailboxNote.pendant)
                    lastReport = report
                }
                if mailboxProblem { setMailboxStatus("Paired") }
            } catch let error as MailboxError {
                if case .wrongCode = error {
                    setMailboxStatus("The mailbox doesn't know this code. Scan the Mac's code again.", problem: true)
                }
                // No connection: nothing to say; the next look will do.
            } catch {}
        }
    }

    private func note<Value: Decodable>(_ name: String, as type: Value.Type, keys: MailboxKeys) -> Value? {
        notes[name].flatMap { try? Sealed.read(type, note: $0, keys: keys) }
    }

    /// The mailbox's clock less two minutes: a note saved while the last
    /// visit was being answered is asked for again rather than missed.
    static func overlap(_ now: String) -> String? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: now) else { return nil }
        return formatter.string(from: date.addingTimeInterval(-120))
    }

    /// What the Mac asked for. Each part once: the mute, tap and auto sync
    /// at once (kept for the pendant if it is away); the light, microphone,
    /// a clear and a firmware update only with the pendant there.
    private func carryOut(_ wishes: PendantWishes) {
        let defaults = UserDefaults.standard
        let at = wishes.at.timeIntervalSince1970
        if at > defaults.double(forKey: "wishesKept") + 0.001 {
            if let muted = wishes.muted { setMuted(muted) }
            if let tap = wishes.tapMutes { tapMutes = tap }
            if let auto = wishes.autoSync { setAutoSync(auto) }
            defaults.set(at, forKey: "wishesKept")
            Log.write("took the Mac's settings for the pendant")
        }
        guard at > defaults.double(forKey: "wishesDone") + 0.001, connected else { return }
        if let brightness = wishes.brightness, pendant.brightness != nil { setBrightness(brightness) }
        if let gain = wishes.gain, pendant.gain != nil { setGain(gain) }
        if let asked = wishes.clearStorage, asked.timeIntervalSince1970 > defaults.double(forKey: "clearDone") + 0.001 {
            // Not while a copy runs: asked again on the next visit.
            guard !stats.copying else { return }
            defaults.set(asked.timeIntervalSince1970, forKey: "clearDone")
            clearStorage { problem in Log.write("the Mac asked to clear the pendant: \(problem ?? "cleared")") }
        }
        if let version = wishes.firmwareUpdate {
            // False: not yet (a copy first); asked again on the next visit.
            guard FirmwareCenter.shared.macAsks(version) else { return }
        }
        defaults.set(at, forKey: "wishesDone")
        Log.write("did what the Mac asked for the pendant")
    }

    private func report() -> PendantReport {
        let done = UserDefaults.standard.double(forKey: "wishesDone")
        let ring = stats.ring
        let firmware = FirmwareCenter.shared
        return PendantReport(at: Date(), connected: connected, name: pendantName, firmware: pendant.firmware, battery: battery,
                             charging: pendant.charging, muted: connected ? pendant.muted : stats.wantMuted,
                             brightness: pendant.brightness, gain: pendant.gain,
                             tapMutes: tapMutes, lastAudio: pendant.lastAudio, onPhone: waiting.count,
                             oldestOnPhone: waiting.map(\.start).min(),
                             appliedWishes: done > 0 ? Date(timeIntervalSince1970: done) : nil,
                             ringUnread: ring.map { Int($0.unread) }, ringCapacity: ring.map { Int($0.capacity) },
                             ringWritten: ring.map { Int($0.writeSeq) }, ringDropped: ring.map { Int($0.dropped) },
                             model: FirmwareCatalog.displayModel(stats.device.model), hardwareRevision: stats.device.hardware,
                             serial: stats.device.serial,
                             copiedToday: stats.copiedToday.day.isEmpty ? nil : stats.copiedToday,
                             latestFirmware: firmware.latest?.version, customFirmware: firmware.custom?.version,
                             firmwareStatus: firmware.reportStatus, autoSync: stats.autoSync,
                             muteOnPhone: pendant.muted != nil && !pendant.muteIsOnPendant)
    }

    #if DEBUG
    enum Sample: String {
        case recording, muted, copying, backlog, away, unpaired, updating, nopendant
    }

    /// A filled-in screen for looking at, with no pendant and no mailbox.
    func loadSample(_ sample: Sample) {
        let now = Date()
        isSample = true
        pendantName = "Omi"
        pendantStatus = "Listening"
        connected = true
        battery = 82
        pendant = PendantSettings(firmware: "3.0.21", charging: false, muted: false, muteIsOnPendant: false, brightness: 40, gain: 6,
                                  lastAudio: now.addingTimeInterval(-4))
        pairing = PairingLink(mailbox: URL(string: "https://example.invalid/functions/v1/mailbox")!, code: "0123456789ABCDEFGHJK")
        mailboxStatus = "Paired"
        inMailbox = MailboxCounts.Count(items: 2, bytes: 9_400_000)
        macSeen = now.addingTimeInterval(-3 * 3600)
        rows = [(4, 754.0, true), (58, 2710.0, false)].map {
            Row(file: "\($0.0)", start: now.addingTimeInterval(-Double($0.0) * 60), seconds: $0.1, bytes: Int($0.1 * 4000), waiting: $0.2)
        }
        // The pendant measured on 2026-11-29: a ring of 1.5 M records.
        let ring = Self.sampleRing(read: 4_212_340, write: 4_212_340 + 1_200, capacity: 1_500_000)
        stats = PendantStats(ring: ring, ringAt: now.addingTimeInterval(-12), copying: false, clearing: false, holding: false,
                             autoSync: true, wantMuted: false,
                             device: DeviceInfo(model: "Omi CV 1", serial: nil, hardware: "5.0", manufacturer: "Based Hardware"),
                             rssi: -61, mtu: 498, connectedAt: now.addingTimeInterval(-8_040), liveHeard: 41_210, liveLost: 6,
                             copiedToday: CopiedToday(day: "today", bytes: 84_200_000, seconds: 3_900))
        switch sample {
        case .recording:
            break
        case .muted:
            pendant.muted = true
            stats.wantMuted = true
        case .copying:
            stats.ring?.writeSeq = ring.readSeq + 85_600
            stats.copying = true
            progress = 0.42
            pendantStatus = "Copying"
        case .backlog:
            stats.ring?.writeSeq = ring.readSeq + 21_600
        case .away:
            connected = false
            pendantStatus = "Out of reach"
            stats.rssi = nil
            stats.connectedAt = nil
            stats.ring?.writeSeq = ring.readSeq + 21_600
            stats.ringAt = now.addingTimeInterval(-41 * 60)
        case .unpaired:
            pairing = nil
            mailboxStatus = "Not paired"
            inMailbox = nil
            macSeen = nil
        case .updating:
            stats.holding = true
        case .nopendant:
            pendantName = nil
            connected = false
            battery = nil
            pendant = PendantSettings()
            pendantStatus = "Looking for the pendant"
            stats = PendantStats(autoSync: true)
        }
    }

    /// A ring as the pendant reports it (RingInfo has no public initialiser).
    static func sampleRing(read: UInt64, write: UInt64, capacity: UInt32) -> RingInfo {
        var bytes = Data([0x02])
        for value in [read, write] { withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) } }
        withUnsafeBytes(of: capacity.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(0).bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(444).bigEndian) { bytes.append(contentsOf: $0) }
        guard case .info(let info) = StorageReply.parse(bytes) else { fatalError("sample ring") }
        return info
    }

    /// Puts a recording on the phone as if the pendant had just given it, to
    /// watch it go to the mailbox with no pendant in reach.
    func plantFixture() {
        let folder = layout.folder.appendingPathComponent("fixture", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "fixture/\(Int(Date().timeIntervalSince1970)).opus"
        var bytes = Data("OggS".utf8)
        bytes.append(Data((0..<40_000).map { _ in UInt8.random(in: 0...255) }))
        try? bytes.write(to: layout.folder.appendingPathComponent(name))
        var ledger = Ledger.load(from: layout.ledgerURL)
        ledger.recordings.append(Recording(file: name, start: Date().addingTimeInterval(-120), seconds: 10, bytes: bytes.count,
                                           device: "Simulated pendant", firmware: "none"))
        try? ledger.save(to: layout.ledgerURL)
        Log.write("planted \(name)")
        didWrite()
    }
    #endif
}

private extension PendantReport {
    /// Worth telling the Mac again: something other than the clock moved, or
    /// it has been five minutes.
    func changed(from last: PendantReport?) -> Bool {
        guard var last else { return true }
        if at.timeIntervalSince(last.at) > 300 { return true }
        last.at = at
        // Audio arriving all the time is one fact, not a change a second;
        // the same for what was copied today and what the pendant holds.
        if let a = lastAudio, let b = last.lastAudio, abs(a.timeIntervalSince(b)) < 120 { last.lastAudio = lastAudio }
        last.copiedToday = copiedToday
        if let a = ringUnread, let b = last.ringUnread, abs(a - b) < 6_600 { last.ringUnread = ringUnread }
        last.ringWritten = ringWritten
        return last != self
    }
}

/// What the phone says when nobody is looking at it: the pendant has been
/// out of reach for a while, or its battery is nearly out. Shown when
/// notifications are allowed; asked for on pairing.
enum Alerts {
    private static let away = "pendant-away"
    private static let low = "pendant-low"
    private static var warnedLow = false

    static func ask() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Asked for now, shown in half an hour unless the pendant is back by then.
    static func wentAway() {
        let content = UNMutableNotificationContent()
        content.title = "Pendant out of reach for 30 min"
        content.body = "It keeps recording on its own."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 30 * 60, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: away, content: content, trigger: trigger))
    }

    static func cameBack() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [away])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [away])
    }

    static func battery(_ level: Int) {
        if level > 25 { warnedLow = false }
        guard level <= 15, !warnedLow else { return }
        warnedLow = true
        let content = UNMutableNotificationContent()
        content.title = "Pendant at \(level)%"
        content.body = "Charge it soon."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: low, content: content, trigger: nil))
    }
}
