import Foundation
import OmiImportCore
import SwiftUI
import UserNotifications

/// The app's state: the pendant, the mailbox, and what is passing between
/// them. Everything the screen shows comes from here.
@MainActor
final class Relay: ObservableObject {
    static let shared = Relay()

    // The pendant.
    @Published private(set) var pendantName = UserDefaults.standard.string(forKey: "pendantName")
    @Published private(set) var pendantStatus = "Starting"
    @Published private(set) var connected = false
    @Published private(set) var battery: Int?
    @Published private(set) var pendant = PendantSettings()
    /// How far a copy off the pendant has got, 0 to 1; nil when none is under way.
    @Published private(set) var progress: Double?
    @Published var tapMutes = UserDefaults.standard.object(forKey: "tapMutes") as? Bool ?? true {
        didSet { link?.setTapMutes(tapMutes) }
    }

    // The mailbox.
    @Published private(set) var pairing = SavedPairing.value
    @Published private(set) var mailboxStatus = "Not paired with a Mac yet"
    @Published private(set) var mailboxProblem = false
    /// Recordings in the mailbox the Mac hasn't collected.
    @Published private(set) var inMailbox: Int?
    /// When the Mac last looked in the mailbox.
    @Published private(set) var macSeen: Date?
    @Published private(set) var rows: [Row] = []
    @Published var useCellular = UserDefaults.standard.object(forKey: "useCellular") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useCellular, forKey: "useCellular") }
    }
    @Published var alerts = UserDefaults.standard.object(forKey: "alerts") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(alerts, forKey: "alerts")
            if alerts { Alerts.ask() } else { Alerts.cancelAll() }
        }
    }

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
    private var link: PendantLink?
    private(set) var uploader: Uploader?
    private var timer: Timer?
    private var isSample = false
    private var lastVisit = Date.distantPast
    private var lastReport: PendantReport?
    private var visiting = false

    var waiting: [Row] { rows.filter(\.waiting) }
    var isPaired: Bool { pairing != nil }

    func start() {
        guard link == nil else { return }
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
        if alerts, pairing != nil { Alerts.ask() }
        tick()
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
        if alerts { Alerts.ask() }
        lastVisit = .distantPast
        tick()
        return true
    }

    func unpair() {
        SavedPairing.remove()
        pairing = nil
        inMailbox = nil
        macSeen = nil
        setMailboxStatus("Not paired with a Mac yet")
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

    /// Ask the pendant what it has, send what is waiting, and look in the mailbox, now.
    func syncNow() {
        link?.copyNow()
        uploader?.kick()
        lastVisit = .distantPast
        tick()
    }

    func setMuted(_ muted: Bool) {
        pendant.muted = muted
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

    func buzz() {
        link?.buzz()
    }

    // MARK: From the pendant

    func setPendantStatus(_ text: String) { pendantStatus = text }
    func setProgress(_ value: Double?) { progress = value }

    func setBattery(_ level: Int) {
        battery = level
        if alerts { Alerts.battery(level, name: pendantName ?? "Omi") }
    }

    func setPendant(_ settings: PendantSettings, connected: Bool) {
        let was = self.connected
        pendant = settings
        self.connected = connected
        if was != connected {
            if alerts { connected ? Alerts.cameBack() : Alerts.wentAway(name: pendantName ?? "Omi") }
            lastVisit = .distantPast
        }
        tick()
    }

    func remember(pendant identifier: UUID, name: String) {
        UserDefaults.standard.set(identifier.uuidString, forKey: "pendant")
        UserDefaults.standard.set(name, forKey: "pendantName")
        pendantName = name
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
        inMailbox = (inMailbox ?? 0) + 1
    }

    /// Every half minute the app is awake, and whenever something changed:
    /// send what is waiting, and at most once a minute look in the mailbox
    /// for what the Mac wants and say how the pendant is.
    func tick() {
        guard !isSample, let client = uploader?.client else { return }
        if !waiting.isEmpty { uploader?.kick() }
        guard !visiting, Date().timeIntervalSince(lastVisit) >= 55 else { return }
        visiting = true
        lastVisit = Date()
        Task {
            defer { visiting = false }
            do {
                let visit = try await client.sync()
                inMailbox = visit.count.waiting.items
                macSeen = visit.note(MailboxNote.mac, as: MacReport.self, keys: client.keys)?.at
                if let wishes = visit.note(MailboxNote.wishes, as: PendantWishes.self, keys: client.keys) { carryOut(wishes) }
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

    /// Settings the Mac asked for. Done once, and only with the pendant there.
    private func carryOut(_ wishes: PendantWishes) {
        let done = UserDefaults.standard.double(forKey: "wishesDone")
        guard wishes.at.timeIntervalSince1970 > done + 0.001, connected else { return }
        if let muted = wishes.muted, pendant.muted != nil { setMuted(muted) }
        if let brightness = wishes.brightness, pendant.brightness != nil { setBrightness(brightness) }
        if let gain = wishes.gain, pendant.gain != nil { setGain(gain) }
        if let tap = wishes.tapMutes { tapMutes = tap }
        UserDefaults.standard.set(wishes.at.timeIntervalSince1970, forKey: "wishesDone")
        Log.write("did what the Mac asked for the pendant")
    }

    private func report() -> PendantReport {
        let done = UserDefaults.standard.double(forKey: "wishesDone")
        return PendantReport(at: Date(), connected: connected, name: pendantName, firmware: pendant.firmware, battery: battery,
                             charging: pendant.charging, muted: pendant.muted, brightness: pendant.brightness, gain: pendant.gain,
                             tapMutes: tapMutes, lastAudio: pendant.lastAudio, onPhone: waiting.count,
                             oldestOnPhone: waiting.map(\.start).min(),
                             appliedWishes: done > 0 ? Date(timeIntervalSince1970: done) : nil)
    }

    #if DEBUG
    /// A filled-in screen for looking at, with no pendant and no mailbox.
    func loadSample(paired: Bool = true) {
        let now = Date()
        isSample = true
        guard paired else {
            pendantStatus = "Looking for your pendant"
            pairing = nil
            return
        }
        pendantName = "Omi"
        pendantStatus = "Listening"
        connected = true
        battery = 82
        pendant = PendantSettings(firmware: "3.0.24", charging: false, muted: false, muteIsOnPendant: true, brightness: 40, gain: 6,
                                  lastAudio: now.addingTimeInterval(-70))
        pairing = PairingLink(mailbox: URL(string: "https://example.supabase.co/functions/v1/mailbox")!, code: "0123456789ABCDEFGHJK")
        mailboxStatus = "Paired"
        inMailbox = 2
        macSeen = now.addingTimeInterval(-3 * 3600)
        rows = [(4, 754.0, true), (58, 2710.0, false), (190, 18.0, false), (260, 1320.0, false), (1500, 640.0, false)].map {
            Row(file: "\($0.0)", start: now.addingTimeInterval(-Double($0.0) * 60), seconds: $0.1, bytes: Int($0.1 * 4000), waiting: $0.2)
        }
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
        // Audio arriving all the time is one fact, not a change a second.
        if let a = lastAudio, let b = last.lastAudio, abs(a.timeIntervalSince(b)) < 120 { last.lastAudio = lastAudio }
        return last != self
    }
}

/// What the phone says when nobody is looking at it: the pendant has been
/// out of reach for a while, or its battery is nearly out.
enum Alerts {
    private static let away = "pendant-away"
    private static let low = "pendant-low"
    private static var warnedLow = false

    static func ask() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func cancelAll() {
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    /// Asked for now, shown in half an hour unless the pendant is back by then.
    static func wentAway(name: String) {
        let content = UNMutableNotificationContent()
        content.title = "\(name) isn't connected"
        content.body = "Nothing has come off it for half an hour. It keeps recording by itself for about a day and a half."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 30 * 60, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: away, content: content, trigger: trigger))
    }

    static func cameBack() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [away])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [away])
    }

    static func battery(_ level: Int, name: String) {
        if level > 25 { warnedLow = false }
        guard level <= 15, !warnedLow else { return }
        warnedLow = true
        let content = UNMutableNotificationContent()
        content.title = "\(name) is at \(level)%"
        content.body = "Charge it soon or it stops recording."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: low, content: content, trigger: nil))
    }
}
