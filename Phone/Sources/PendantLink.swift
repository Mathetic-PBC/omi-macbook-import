import CoreBluetooth
import Foundation
import OmiImportCore

/// The pendant's Bluetooth services (firmware `transport.c`, `storage.c`).
enum OmiGATT {
    private static func omi(_ short: String) -> CBUUID { CBUUID(string: "\(short)-E8F2-537E-4F6C-D104768A1214") }

    static let audioService = omi("19B10000")
    /// Live audio: `[index u16 LE][fragment u8][Opus bytes]`.
    static let audioData = omi("19B10001")
    static let storageService = CBUUID(string: "30295780-4301-EABD-2904-2849ADFEAE43")
    /// Commands in (write with response), every reply out (notify).
    static let storageData = CBUUID(string: "30295781-4301-EABD-2904-2849ADFEAE43")
    static let timeService = omi("19B10030")
    /// Write: u32 little-endian seconds since 1970.
    static let timeWrite = omi("19B10031")
    /// Read: the same; 0 when the clock was never set.
    static let timeRead = omi("19B10032")
    static let deviceInformation = CBUUID(string: "180A")
    static let firmwareRevision = CBUUID(string: "2A26")
    /// Device information, when the firmware gives it: "Omi CV 1", a serial
    /// (newer firmware only), "5.0", "Based Hardware".
    static let modelNumber = CBUUID(string: "2A24")
    static let serialNumber = CBUUID(string: "2A25")
    static let hardwareRevision = CBUUID(string: "2A27")
    static let manufacturer = CBUUID(string: "2A29")
    static let batteryService = CBUUID(string: "180F")
    /// One byte, a percentage. The pendant sends it every five seconds while
    /// connected, which is also what keeps this app awake in the background.
    static let batteryLevel = CBUUID(string: "2A19")

    static let settingsService = omi("19B10010")
    /// The light, 0 to 100. One byte, read and write.
    static let brightness = omi("19B10011")
    /// The microphone's gain, 0 to 8. One byte, read and write.
    static let gain = omi("19B10012")
    /// One byte, 1 while charging. Read and notify.
    static let charging = omi("19B10013")
    /// One byte, 1 while muted: nothing is stored or sent. Read and write.
    /// The pendant keeps it across restarts. Newer firmware only.
    static let mute = omi("19B10015")
    static let buttonService = CBUUID(string: "23BA7924-0000-1000-7450-346EAC492E92")
    /// Notifies two 32-bit numbers; the first is 1 for a tap, 2 for a double
    /// tap, 3 for a long press, 4 pressed, 5 released.
    static let button = CBUUID(string: "23BA7925-0000-1000-7450-346EAC492E92")
    static let hapticService = CBUUID(string: "CAB1AB95-2EA5-4F4D-BB56-874B72CFC984")
    /// Write 1, 2 or 3 for a buzz of 100, 300 or 500 ms.
    static let haptic = CBUUID(string: "CAB1AB96-2EA5-4F4D-BB56-874B72CFC984")

    static let services = [audioService, storageService, timeService, deviceInformation, batteryService,
                           settingsService, buttonService, hapticService]
}

/// The pendant's settings as last read from it.
struct PendantSettings: Equatable {
    var firmware: String?
    var charging: Bool?
    /// Nil when this pendant can't be muted at all.
    var muted: Bool?
    /// True when the mute is the pendant's own. False when the firmware has
    /// none and the phone is discarding what it hears instead, which only
    /// holds while the phone is connected.
    var muteIsOnPendant = false
    var brightness: Int?
    var gain: Int?
    /// When audio last came off the pendant.
    var lastAudio: Date?
}

/// What the pendant says it is (Device Information service).
struct DeviceInfo: Equatable {
    var model: String?
    var serial: String?
    var hardware: String?
    var manufacturer: String?
}

/// Everything else the screens show about the link, sent about once a
/// second while the app is awake and something changed.
struct PendantStats: Equatable {
    /// The pendant's storage when last asked, and when that was.
    var ring: RingInfo?
    var ringAt: Date?
    var copying = false
    var clearing = false
    /// Paused for a firmware update.
    var holding = false
    var autoSync = true
    /// Muted or not as last asked for, here or on the pendant. Kept across
    /// connections and launches, and applied on each connection.
    var wantMuted: Bool?
    var device = DeviceInfo()
    var rssi: Int?
    var mtu: Int?
    var connectedAt: Date?
    var liveHeard = 0
    var liveLost = 0
    var copiedToday = CopiedToday(day: "")
}

/// The Bluetooth side: finding the pendant, staying connected to it, and
/// taking its audio.
///
/// A phone is carried with the pendant, so unlike a Mac it stays connected.
/// What the pendant stored while the phone was away is copied when it
/// connects, and asked for again every few minutes. In between:
///
/// - Firmware before 3.0.24 stores nothing while something is connected, so
///   it is listened to live and what is heard is kept.
/// - Firmware from 3.0.24 stores while connected, so it is not listened to:
///   everything comes from its storage, which it frees only when told.
///
/// iOS suspends an app in the background until Bluetooth has something for
/// it. The pendant reports its battery every five seconds, so while it is
/// connected the app runs often enough to finish recordings and send them.
/// iOS keeps a connection request open until the pendant is in range and
/// starts the app again for it, so nothing here scans once a pendant is known.
///
/// Everything here runs on `queue`; the app is told on the main queue.
final class PendantLink: NSObject {
    /// How often what the pendant has stored is asked for while connected.
    static let interval: TimeInterval = 5 * 60
    private static let retry: TimeInterval = 10
    private static let restoreKey = "com.mathetic.OmiRelay.pendant"

    private let queue = DispatchQueue(label: "com.mathetic.OmiRelay.pendant")
    private weak var relay: Relay?
    private let layout: RecordingLayout
    private var central: CBCentralManager!
    private var timer: DispatchSourceTimer?
    private var savedPendant: UUID?

    // The connection.
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var firmware: String?
    private var connecting = false
    private var nextCheck: Date?
    private var connectedAt: Date?
    private var battery: Int?
    /// Signal strength goes in the log every two minutes: a weak link and a
    /// flat battery look alike from here otherwise.
    private var lastSignalLog = Date.distantPast

    // One copy.
    private var session: DrainSession?
    /// The pendant held uncopied records when last asked.
    private var behind = false
    private var storageNotifying = false
    private var clockRead = false
    private var preflightDeadline: Date?
    /// The pendant's clock, and how far it was from this phone's, read on connecting.
    private var pendantEpoch: UInt32 = 0
    private var drift: TimeInterval = 0
    private var ringKey: String?
    /// The copy is over; the next one starts at `nextCheck`.
    private var copyDone = false

    // Live audio.
    private var packer = LivePacker()
    private var liveBuffer: [Data] = []
    private var liveOn = false
    private var lastLiveIndex: UInt16?
    private var liveLost = 0
    private var liveHeard = 0
    private var lastLiveFlush = Date()
    private var lastAssemble = Date()

    // Settings.
    private var settings = PendantSettings()
    private var told = PendantSettings()
    /// One tap on the pendant mutes and unmutes.
    private var tapMutes = UserDefaults.standard.object(forKey: "tapMutes") as? Bool ?? true
    /// Muted here, on the phone, for firmware that can't mute itself.
    private var phoneMuted = false
    /// The mute was asked for on the phone or the Mac, not by a tap: only
    /// they unmute it. A mute made by a tap, the next tap undoes. Unknown
    /// counts as theirs, so a doubt leaves the pendant muted.
    private var mutedHere = UserDefaults.standard.object(forKey: "mutedHere") as? Bool ?? true {
        didSet { UserDefaults.standard.set(mutedHere, forKey: "mutedHere") }
    }
    private var lastSettingsRead = Date.distantPast
    /// A tap came in and the mute is being read to see who should act on it;
    /// `tapWaiting` is what the mute was before.
    private var awaitingTap = false
    private var tapWaiting: Bool?

    // The companion screens: what the pendant is and holds, and the controls
    // that pause the copy (auto sync, clearing, a firmware update). Driven by
    // `watch()`, its own timer beside `tick()`.
    private var watchTimer: DispatchSourceTimer?
    private var stats = PendantStats()
    private var toldStats: PendantStats?
    private let tally = CopiedTally(url: Paths.copiedToday)
    /// Services whose characteristics haven't come yet; `begin` runs once they all have.
    private var awaitingServices: Set<CBUUID> = []
    /// When this connection's link came up, and when the phone first
    /// listened on it: 3.0.21 throws away what it records in between.
    private var linkUpAt: Date?
    private var listenLogged = false
    /// Connects that failed since the last that worked, and when the
    /// newest was asked for.
    private var failedConnects = 0
    private var connectAskedAt: Date?
    private var begun = false
    private var autoSync = UserDefaults.standard.object(forKey: "autoSync") as? Bool ?? true
    /// "Copy now" with auto sync off: one copy, then none until asked again.
    private var manualCopy = false
    private var manualCopyRan = false
    private var holding = false
    private var holdReady: (() -> Void)?
    private var clearJob: ClearJob?
    private var ownInfoAt = Date.distantPast
    private var lastRSSIRead = Date.distantPast
    /// The mute as last asked for, and as the pendant last said it was.
    private var wantMuted = UserDefaults.standard.object(forKey: "wantMuted") as? Bool {
        didSet { UserDefaults.standard.set(wantMuted, forKey: "wantMuted") }
    }
    private var pendantMutedSeen = UserDefaults.standard.object(forKey: "pendantMutedSeen") as? Bool {
        didSet { UserDefaults.standard.set(pendantMutedSeen, forKey: "pendantMutedSeen") }
    }
    private var muteWrittenAt: Date?
    /// The first mute read on a connection is compared with what was asked for.
    private var muteChecked = false

    init(relay: Relay, layout: RecordingLayout) {
        self.relay = relay
        self.layout = layout
        super.init()
    }

    // MARK: From the app (any queue)

    func start(pendant: UUID?) {
        queue.async {
            self.savedPendant = pendant
            self.central = CBCentralManager(delegate: self, queue: self.queue, options: [
                CBCentralManagerOptionShowPowerAlertKey: true,
                // Lets iOS start the app again for the pendant after closing it.
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreKey,
            ])
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
            let watch = DispatchSource.makeTimerSource(queue: self.queue)
            watch.schedule(deadline: .now() + 1, repeating: 1)
            watch.setEventHandler { [weak self] in self?.watch() }
            watch.resume()
            self.watchTimer = watch
            self.stats.autoSync = self.autoSync
            self.stats.wantMuted = self.wantMuted
        }
    }

    /// Ask the pendant what it has now.
    func copyNow() {
        queue.async {
            if !self.autoSync {
                self.manualCopy = true
                self.manualCopyRan = false
            }
            self.nextCheck = Date()
            if self.peripheral == nil { self.connectOrScan() } else { self.connectNow() }
        }
    }

    func forget() {
        queue.async {
            if let peripheral = self.peripheral { self.central.cancelPeripheralConnection(peripheral) }
            self.endConnection()
            self.peripheral = nil
            self.savedPendant = nil
            self.connecting = false
            self.characteristics = [:]
            self.queue.asyncAfter(deadline: .now() + 1) { self.connectOrScan() }
        }
    }

    // MARK: Settings, from the app (any queue)

    /// Kept, and applied now if the pendant is here, else when it connects.
    func setMuted(_ muted: Bool) {
        queue.async {
            self.wantMuted = muted
            self.mutedHere = muted
            self.mute(muted, buzz: false)
        }
    }

    func setBrightness(_ value: Int) {
        queue.async { self.write(UInt8(max(0, min(100, value))), to: OmiGATT.brightness) { self.settings.brightness = Int($0) } }
    }

    func setGain(_ value: Int) {
        queue.async { self.write(UInt8(max(0, min(8, value))), to: OmiGATT.gain) { self.settings.gain = Int($0) } }
    }

    func setTapMutes(_ on: Bool) {
        queue.async {
            self.tapMutes = on
            UserDefaults.standard.set(on, forKey: "tapMutes")
        }
    }

    /// A short buzz, to find the pendant or check it is listening.
    func buzz() {
        queue.async { self.write(1, to: OmiGATT.haptic) { _ in } }
    }

    private func write(_ byte: UInt8, to uuid: CBUUID, then: (UInt8) -> Void) {
        guard let peripheral, peripheral.state == .connected, let characteristic = characteristics[uuid] else { return }
        peripheral.writeValue(Data([byte]), for: characteristic, type: .withResponse)
        then(byte)
        tellSettings()
    }

    /// Mutes or unmutes. On the pendant when its firmware can; otherwise by
    /// dropping what it sends, which works only on firmware that sends
    /// everything live while connected.
    private func mute(_ muted: Bool, buzz: Bool) {
        guard peripheral?.state == .connected else { return }
        if characteristics[OmiGATT.mute] != nil {
            muteWrittenAt = Date()
            write(muted ? 1 : 0, to: OmiGATT.mute) { self.settings.muted = $0 != 0 }
            pendantMutedSeen = muted
        } else if liveOn {
            if muted, !phoneMuted { flushLive(all: true) }
            phoneMuted = muted
            settings.muted = muted
            tellSettings()
        } else {
            return
        }
        wantMuted = muted
        Log.write(muted ? "muted" : "unmuted")
        // A long buzz for muted, a short one for recording again.
        if buzz { write(muted ? 2 : 1, to: OmiGATT.haptic) { _ in } }
    }

    /// The pendant's button. A tap toggles mute when that is switched on.
    private func pressed(_ value: Data) {
        let bytes = [UInt8](value.prefix(4))
        guard bytes.count == 4 else { return }
        let kind = bytes.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
        guard kind == 1 else { return }
        if let characteristic = characteristics[OmiGATT.mute], let peripheral {
            // Firmware that mutes on a tap by itself (this repo's
            // `firmware/`) has done so before it says "tap". So ask what the
            // mute is now: changed means the pendant did it, the same means
            // it is the phone's to do. One tap at a time: a second before
            // the first is settled would be judged against a stale value.
            guard !awaitingTap else { return }
            tapWaiting = settings.muted
            awaitingTap = true
            peripheral.readValue(for: characteristic)
        } else if tapMutes, let muted = settings.muted {
            tapped(muted, buzzIfHeld: true)
        }
    }

    /// The mute as read just after a tap.
    private func afterTap(_ muted: Bool) {
        awaitingTap = false
        if let before = tapWaiting, before != muted {
            if muted { mutedHere = false }
            Log.write(muted ? "muted on the pendant" : "unmuted on the pendant")
        } else if tapMutes {
            // This repo's firmware refuses (and buzzes) a tap on a mute made
            // here, so it arrives unchanged; stock firmware leaves every tap
            // to the phone.
            tapped(muted, buzzIfHeld: false)
        }
    }

    /// A tap the phone acts on: mutes, or undoes a tap's own mute. A mute
    /// asked for on the phone or the Mac stays until it is undone there.
    private func tapped(_ muted: Bool, buzzIfHeld: Bool) {
        if muted, mutedHere {
            Log.write("tap: muted from the phone, which alone unmutes")
            // A long buzz, as for muted.
            if buzzIfHeld { write(2, to: OmiGATT.haptic) { _ in } }
            return
        }
        mutedHere = false
        mute(!muted, buzz: true)
    }

    private func readSettings() {
        guard let peripheral, peripheral.state == .connected else { return }
        lastSettingsRead = Date()
        for uuid in [OmiGATT.mute, OmiGATT.brightness, OmiGATT.gain, OmiGATT.charging] {
            if let characteristic = characteristics[uuid] { peripheral.readValue(for: characteristic) }
        }
    }

    /// Passes the settings on when they changed.
    private func tellSettings() {
        guard settings != told else { return }
        told = settings
        let settings = settings, connected = peripheral?.state == .connected
        DispatchQueue.main.async { self.relay?.setPendant(settings, connected: connected) }
    }

    private func heardAudio() {
        // Often enough to show it is alive, not on every packet.
        if settings.lastAudio.map({ Date().timeIntervalSince($0) > 10 }) ?? true {
            settings.lastAudio = Date()
            tellSettings()
        }
    }

    // MARK: Telling the app

    private func status(_ text: String) {
        DispatchQueue.main.async { self.relay?.setPendantStatus(text) }
    }

    private func progress(_ value: Double?) {
        DispatchQueue.main.async { self.relay?.setProgress(value) }
    }

    private var name: String { peripheral?.name ?? "your pendant" }

    /// A name for this pendant in file names: the start of the identifier
    /// iOS gives it, which is the same every time on this phone.
    private var tag: String {
        String((peripheral?.identifier.uuidString ?? "pendant").prefix(8)).lowercased()
    }

    // MARK: Connecting

    private func connectOrScan() {
        guard central?.state == .poweredOn else { return }
        if let peripheral {
            attach(peripheral)
            return
        }
        if let saved = savedPendant, let known = central.retrievePeripherals(withIdentifiers: [saved]).first {
            attach(known)
            return
        }
        // Not met before. A pendant another app on this phone is connected
        // to doesn't advertise, but iOS can hand it over.
        if let connected = central.retrieveConnectedPeripherals(withServices: [OmiGATT.audioService]).first {
            remember(connected)
            attach(connected)
            return
        }
        status("Looking for the pendant")
        central.scanForPeripherals(withServices: [OmiGATT.audioService], options: nil)
    }

    private func remember(_ found: CBPeripheral) {
        savedPendant = found.identifier
        let identifier = found.identifier, name = found.name ?? "Omi"
        DispatchQueue.main.async { self.relay?.remember(pendant: identifier, name: name) }
    }

    private func attach(_ found: CBPeripheral) {
        peripheral = found
        found.delegate = self
        if found.state == .connected {
            // Already connected: iOS kept the connection while the app was closed.
            connected(found)
        } else {
            connectNow()
        }
    }

    private func connectNow() {
        guard let peripheral, central.state == .poweredOn else { return }
        guard peripheral.state == .disconnected, !connecting else { return }
        connecting = true
        connectAskedAt = Date()
        status("Out of reach")
        central.connect(peripheral, options: nil)
    }

    private func connected(_ peripheral: CBPeripheral) {
        connecting = false
        failedConnects = 0
        copyDone = false
        storageNotifying = false
        characteristics = [:]
        awaitingServices = []
        begun = false
        linkUpAt = Date()
        listenLogged = false
        liveLost = 0
        liveHeard = 0
        // Until begin() knows whether the pendant mutes itself, a mute asked
        // for on this phone holds for anything heard early.
        phoneMuted = wantMuted ?? false
        status("Connected")
        peripheral.discoverServices(OmiGATT.services)
    }

    /// Firmware before 3.0.24 sends everything live while connected, and
    /// throws away what it records while connected to something that isn't
    /// listening. So listening comes first on every connection: as soon as
    /// the audio service is known, before the rest is discovered.
    private func listen(on peripheral: CBPeripheral) {
        guard !liveOn, !holding, let audio = characteristics[OmiGATT.audioData] else { return }
        packer = LivePacker()
        lastLiveIndex = nil
        liveOn = true
        peripheral.setNotifyValue(true, for: audio)
    }

    private func sinceLinkUp() -> String {
        linkUpAt.map { "\(Int(Date().timeIntervalSince($0) * 1000)) ms" } ?? "?"
    }

    // MARK: One copy

    /// Services are known. Listen first, then ask.
    private func begin(on peripheral: CBPeripheral) {
        connectedAt = Date()
        copyDone = false
        ringKey = nil
        storageNotifying = false
        clockRead = false
        nextCheck = nil
        stats.mtu = peripheral.maximumWriteValueLength(for: .withoutResponse) + 3
        stats.connectedAt = connectedAt
        Log.write("connected: MTU \(stats.mtu ?? 0), every service known \(sinceLinkUp()) after the link came up")

        // Before anything else: older firmware throws audio away while it is
        // connected to something that isn't listening. Not during a firmware
        // update, which needs the link to itself.
        listen(on: peripheral)
        if let level = characteristics[OmiGATT.batteryLevel] {
            peripheral.setNotifyValue(true, for: level)
            peripheral.readValue(for: level)
        }
        if let button = characteristics[OmiGATT.button] { peripheral.setNotifyValue(true, for: button) }
        if let charging = characteristics[OmiGATT.charging] { peripheral.setNotifyValue(true, for: charging) }
        awaitingTap = false
        muteChecked = false
        settings.muteIsOnPendant = characteristics[OmiGATT.mute] != nil
        if settings.muteIsOnPendant {
            // Read below, and set to what was asked for if it differs.
            phoneMuted = false
            settings.muted = nil
        } else if liveOn {
            // Firmware with no mute of its own is muted from here, by not
            // keeping what it sends live; as it was last asked for.
            phoneMuted = wantMuted ?? false
            settings.muted = phoneMuted
            if phoneMuted { Log.write("muted on this phone, as before") }
        } else {
            phoneMuted = false
            settings.muted = nil
        }
        readSettings()
        tellSettings()
        guard let storage = characteristics[OmiGATT.storageData] else {
            // Firmware before 3.0.20 keeps nothing to copy. What it sends
            // live is all there is.
            Log.write("no storage service: firmware \(firmware ?? "?")")
            copyDone = true
            status(liveOn ? "Live only: firmware before 3.0.20 keeps nothing while away" : "Firmware before 3.0.20 can't be copied from")
            return
        }
        peripheral.setNotifyValue(true, for: storage)
        if let time = characteristics[OmiGATT.timeRead] {
            peripheral.readValue(for: time)
        } else {
            clockRead = true
        }
        preflightDeadline = Date().addingTimeInterval(5)
        if holding || clearJob != nil || (!autoSync && !manualCopy) {
            // Not now: auto sync is off, or an update or a clear has the pendant.
            copyDone = true
            nextCheck = nil
            return
        }
        startCopyIfReady()
    }

    private func startCopyIfReady() {
        guard session == nil, !copyDone, storageNotifying, let peripheral, peripheral.state == .connected,
              let storage = characteristics[OmiGATT.storageData] else { return }
        // The clock is worth a few seconds' wait, not more.
        guard clockRead || (preflightDeadline.map { Date() > $0 } ?? true) else { return }
        preflightDeadline = nil
        let layout = layout
        let drain = DrainSession(
            send: { [weak peripheral] bytes in peripheral?.writeValue(bytes, for: storage, type: .withResponse) },
            journalFor: { [weak self] info in
                let key = self?.key(for: info) ?? "ring-pendant"
                self?.ringKey = key
                return RecordJournal(folder: layout.stateFolder, key: key)
            },
            orphanJournal: { [tag] in RecordJournal(folder: layout.stateFolder, key: "orphan-\(tag)") },
            events: { [weak self] event in self?.handle(event) })
        session = drain
        drain.start()
    }

    /// The journal a ring's records go in. Firmware from 3.0.24 names its
    /// rings. Before that a ring has no name, and one that was wiped starts
    /// counting from zero again, which shows as the pendant having written
    /// fewer records than were already copied: that is a new ring.
    private func key(for info: RingInfo) -> String {
        if let ring = info.ringID { return "ring-" + String(ring, radix: 16) }
        let base = "ring-\(tag)-g"
        let generations = RecordJournal.all(in: layout.stateFolder).compactMap { journal -> Int? in
            journal.key.hasPrefix(base) ? Int(journal.key.dropFirst(base.count)) : nil
        }
        let nextFiles = ((try? FileManager.default.contentsOfDirectory(atPath: layout.stateFolder.path)) ?? [])
            .compactMap { name -> Int? in
                name.hasPrefix(base) && name.hasSuffix(".next") ? Int(name.dropFirst(base.count).dropLast(".next".count)) : nil
            }
        var generation = (generations + nextFiles).max() ?? 1
        let current = RecordJournal(folder: layout.stateFolder, key: "\(base)\(generation)")
        if let saved = current.nextSeq, info.writeSeq < saved {
            generation += 1
            Log.write("the ring was wiped (it has written \(info.writeSeq), \(saved) were copied): starting \(base)\(generation)")
        }
        return "\(base)\(generation)"
    }

    private func handle(_ event: DrainSession.Event) {
        switch event {
        case .info(let info):
            behind = info.unread > 0
            Log.write("ring: read \(info.readSeq) write \(info.writeSeq) holds \(info.capacity) records, dropped \(info.dropped), caps \(info.capabilities), ring \(info.ringID.map { String($0, radix: 16) } ?? "none")")
            if info.dropped > 0 { Log.write("the pendant overwrote \(info.dropped) records before they were copied") }
            // Firmware from 3.0.24 stores while connected, so nothing needs
            // hearing live; what was heard in the meantime is kept.
            if info.capabilities != 0, liveOn, let audio = characteristics[OmiGATT.audioData] {
                peripheral?.setNotifyValue(false, for: audio)
                flushLive(all: true)
                liveOn = false
                if !settings.muteIsOnPendant {
                    phoneMuted = false
                    settings.muted = nil
                    tellSettings()
                }
            }
            if let ringKey {
                setClock(boundary: info.writeSeq, journal: RecordJournal(folder: layout.stateFolder, key: ringKey))
            }
        case .progress(let done, let total):
            heardAudio()
            progress(total > 0 ? min(1, Double(done) / Double(total)) : nil)
            status("Copying \(formatBytes(done * PendantRecord.size)) of \(formatBytes(total * PendantRecord.size))")
        case .saved(let records, let seconds, let rejected):
            let rate = Double(records * PendantRecord.size) / max(0.1, seconds) / 1024
            Log.write("window: \(records) records in \(String(format: "%.1f", seconds)) s, \(Int(rate)) KB/s\(rejected > 0 ? ", \(rejected) damaged set aside" : "")\(signalNote)")
            // A long backlog: send on what is finished as it goes, not hours
            // later when the copy is done.
            if Date().timeIntervalSince(lastAssemble) >= 60 { assemble() }
        case .caughtUp(let copied):
            if let connectedAt, copied > 0 {
                let seconds = max(0.1, Date().timeIntervalSince(connectedAt))
                Log.write("copied \(copied) records, \(Int(seconds)) s after connecting")
            }
            behind = false
            finishCopy(nextIn: Self.interval)
        case .note(let text):
            Log.write("copy: \(text)")
        case .failed(let message):
            Log.write("copy failed: \(message)")
            finishCopy(nextIn: Self.retry, problem: message)
        }
    }

    /// Sets the pendant's clock from this phone's when it is off, and notes
    /// by how much, so what it recorded under the old clock can be put right.
    private func setClock(boundary: UInt64, journal: RecordJournal) {
        guard clockRead, let time = characteristics[OmiGATT.timeWrite], let peripheral else { return }
        let unset = pendantEpoch == 0
        guard unset || abs(drift) >= 2 else { return }
        if !unset, abs(drift) > ClockCorrection.threshold {
            do { try journal.noteClock(boundary: boundary, drift: drift) } catch {
                Log.write("could not note the clock: \(error)")
            }
        }
        let seconds = UInt32(Date().timeIntervalSince1970)
        var now = seconds.littleEndian
        peripheral.writeValue(Data(bytes: &now, count: 4), for: time, type: .withResponse)
        Log.write(unset ? "the pendant's clock wasn't set: set" : "the pendant's clock was \(Int(drift)) s off: set")
        // Right from here on: the next copy on this connection has nothing to correct.
        pendantEpoch = seconds
        drift = 0
    }

    /// The copy is over, well or badly. The pendant stays connected; what
    /// recordings are over are written, and it is asked again later.
    private func finishCopy(nextIn delay: TimeInterval, problem: String? = nil) {
        copyDone = true
        session?.connectionLost()
        session = nil
        assemble()
        progress(nil)
        nextCheck = Date().addingTimeInterval(delay)
        if let problem {
            status("\(problem) Trying again shortly.")
        } else {
            status(liveOn ? "Listening" : "Up to date")
        }
    }

    /// The pendant is gone: keep what was heard, and end what was under way.
    /// ", signal -71 dBm, battery 64%", as far as known.
    private var signalNote: String {
        (stats.rssi.map { ", signal \($0) dBm" } ?? "") + (battery.map { ", battery \($0)%" } ?? "")
    }

    private func endConnection() {
        if let connectedAt {
            Log.write("connection lasted \(Int(Date().timeIntervalSince(connectedAt))) s\(signalNote)")
        }
        connectedAt = nil
        session?.connectionLost()
        session = nil
        flushLive(all: true)
        liveOn = false
        if liveHeard > 0 { Log.write("live audio: \(liveHeard) notifications heard, \(liveLost) never arrived") }
        liveLost = 0
        liveHeard = 0
        // A mute held on the phone is kept and applied again on connecting.
        // Meanwhile the pendant, which never knew, stores by itself, and that
        // is copied like the rest: nothing is thrown away unheard.
        clearJob?.finish("The pendant went away.")
        clearJob = nil
        stats.rssi = nil
        stats.connectedAt = nil
        told = PendantSettings()
        tellSettings()
    }

    private func assemble() {
        lastAssemble = Date()
        do {
            // While the pendant still holds uncopied records, the newest
            // recording may carry on in them: hold it back.
            let unread = (session?.latest?.unread ?? 0) > 0
            let moreToCome = peripheral?.state == .connected && (unread || behind)
            let written = try Assembler(layout: layout).run(device: peripheral?.name ?? "Omi", firmware: firmware,
                                                            moreToCome: moreToCome)
            for recording in written {
                Log.write("wrote \(recording.file): \(Int(recording.seconds)) s, \(recording.bytes) bytes")
            }
            forgetOldRecordings()
            if !written.isEmpty { DispatchQueue.main.async { self.relay?.didWrite() } }
        } catch {
            Log.write("could not write recordings: \(error)")
            status("Couldn't write a recording: \(error.localizedDescription)")
        }
    }

    /// The phone's list is of what passed through it lately, not an archive:
    /// a recording the Mac has had for two weeks drops off it.
    private func forgetOldRecordings() {
        var ledger = Ledger.load(from: layout.ledgerURL)
        let cutoff = Date().addingTimeInterval(-14 * 86_400)
        let kept = ledger.recordings.filter {
            $0.importedAt > cutoff || FileManager.default.fileExists(atPath: layout.folder.appendingPathComponent($0.file).path)
        }
        guard kept.count != ledger.recordings.count else { return }
        ledger.recordings = kept
        try? ledger.save(to: layout.ledgerURL)
    }

    // MARK: Live audio

    private func live(_ notification: Data) {
        let bytes = [UInt8](notification.prefix(2))
        if bytes.count == 2 {
            let index = UInt16(bytes[0]) | UInt16(bytes[1]) << 8
            if let last = lastLiveIndex, index != last &+ 1 { liveLost += Int(index &- last &- 1) }
            lastLiveIndex = index
        }
        liveHeard += 1
        // Muted on the phone: heard, and let go.
        guard !phoneMuted else { return }
        heardAudio()
        liveBuffer += packer.receive(notification, at: Date())
    }

    /// Puts live audio heard so far on disk: every couple of seconds, and
    /// whenever listening ends.
    private func flushLive(all: Bool) {
        if all {
            liveBuffer += packer.tick(at: Date().addingTimeInterval(3600)) // whatever is half-packed
        }
        lastLiveFlush = Date()
        guard !liveBuffer.isEmpty else { return }
        let journal = RecordJournal(folder: layout.stateFolder, key: "live-\(tag)")
        let first = journal.nextSeq ?? 0
        let records = liveBuffer.enumerated().map { PendantRecord(seq: first + UInt64($0.offset), bytes: $0.element) }
        liveBuffer = []
        do {
            try journal.append(records)
            tally.add(records: records.count)
        } catch { Log.write("could not save live audio: \(error)") }
    }

    // MARK: Every second the app is awake

    private func tick() {
        let now = Date()
        if liveOn {
            liveBuffer += packer.tick(at: now)
            if now.timeIntervalSince(lastLiveFlush) >= 2 { flushLive(all: false) }
        }
        if let nextCheck, now >= nextCheck {
            if peripheral?.state == .connected {
                self.nextCheck = nil
                if characteristics[OmiGATT.storageData] != nil { copyDone = false }
            } else if peripheral?.state == .disconnected, !connecting {
                self.nextCheck = nil
                connectNow()
            }
        }
        if session == nil, peripheral?.state == .connected { startCopyIfReady() }
        // The pendant's own button may have changed its mute; it doesn't say.
        if peripheral?.state == .connected, now.timeIntervalSince(lastSettingsRead) >= 30 { readSettings() }
        if let session, !session.isFinished, now.timeIntervalSince(session.lastActivity) > session.patience {
            Log.write("the pendant went quiet")
            session.timedOut()
        }
        // A recording is finished once it has been quiet for a minute.
        if session == nil, now.timeIntervalSince(lastAssemble) >= 30,
           RecordJournal.all(in: layout.stateFolder).contains(where: { !$0.isEmpty }) {
            assemble()
        }
    }
}

// MARK: - The companion screens

/// Clearing the pendant's storage: INFO for where it has written to, ADVANCE
/// to there, and its ACK.
private final class ClearJob {
    enum Stage { case info, advance }
    var stage = Stage.info
    var startedAt = Date()
    /// Where the ring was freed to.
    var target: UInt64?
    private var done: ((String?) -> Void)?

    init(done: @escaping (String?) -> Void) {
        self.done = done
    }

    /// Nil when it was done, else why not. Once.
    func finish(_ problem: String?) {
        done?(problem)
        done = nil
    }
}

// New functions for the screens and the firmware update. The copy loop
// (`startCopyIfReady`, `handle`, `assemble`, `tick`, `finishCopy`) is as it
// was: these pause it through the state it already reads, `copyDone` and
// `nextCheck`, and only while no copy is running.
extension PendantLink {
    // MARK: From the app (any queue)

    /// Off: the pendant is copied only when asked ("Copy now"). Kept.
    func setAutoSync(_ on: Bool) {
        queue.async {
            guard on != self.autoSync else { return }
            self.autoSync = on
            UserDefaults.standard.set(on, forKey: "autoSync")
            self.stats.autoSync = on
            Log.write(on ? "auto sync on" : "auto sync off")
            if on {
                self.manualCopy = false
                self.nextCheck = Date()
            }
            self.tellStats()
        }
    }

    /// Frees everything the pendant holds, copied or not, by moving its read
    /// position to where it has written (ADVANCE; ADVANCE_ID from 3.0.24).
    /// Refused while a copy runs or an update has the pendant. `done` gets
    /// nil, or why it didn't happen, on the main queue.
    func clearStorage(done: @escaping (String?) -> Void) {
        queue.async {
            let answer: (String?) -> Void = { problem in DispatchQueue.main.async { done(problem) } }
            guard let peripheral = self.peripheral, peripheral.state == .connected,
                  let storage = self.characteristics[OmiGATT.storageData], self.storageNotifying else {
                return answer("The pendant isn't connected.")
            }
            guard self.session == nil else { return answer("A copy is running. Try when it's done.") }
            guard !self.holding, self.clearJob == nil else { return answer("The pendant is busy.") }
            self.copyDone = true
            self.nextCheck = nil
            self.clearJob = ClearJob { [weak self] problem in
                answer(problem)
                // Copying carries on as before.
                if let self, self.autoSync { self.nextCheck = Date().addingTimeInterval(PendantLink.interval) }
            }
            Log.write("clearing the pendant's storage")
            peripheral.writeValue(StorageCommand.info(), for: storage, type: .withResponse)
            self.tellStats()
        }
    }

    /// For a firmware update: stops live audio and keeps copies from
    /// starting, then calls `ready` on the main queue once none is running.
    /// `false` lets them go again, as on connecting.
    func holdForUpdate(_ on: Bool, ready: (() -> Void)? = nil) {
        queue.async {
            if on {
                self.holding = true
                self.holdReady = ready
                if self.session == nil {
                    self.copyDone = true
                    self.nextCheck = nil
                }
                if self.liveOn, let audio = self.characteristics[OmiGATT.audioData] {
                    self.peripheral?.setNotifyValue(false, for: audio)
                    self.flushLive(all: true)
                    self.liveOn = false
                }
                Log.write("paused for a firmware update")
            } else {
                guard self.holding else { return }
                self.holding = false
                self.holdReady = nil
                Log.write("firmware update over: copying again")
                if let peripheral = self.peripheral, peripheral.state == .connected, self.begun {
                    self.begin(on: peripheral)
                }
            }
            self.stats.holding = self.holding
            self.tellStats()
        }
    }

    // MARK: Every second the app is awake, beside `tick()`

    private func watch() {
        let now = Date()
        // "Copy now" with auto sync off: once its copy has run, no more.
        if manualCopy {
            if session != nil {
                manualCopyRan = true
            } else if manualCopyRan {
                manualCopy = false
                manualCopyRan = false
            }
        }
        if session == nil, holding || clearJob != nil || (!autoSync && !manualCopy) {
            copyDone = true
            nextCheck = nil
        }
        if holding, session == nil, let ready = holdReady {
            holdReady = nil
            DispatchQueue.main.async(execute: ready)
        }
        if let job = clearJob, now.timeIntervalSince(job.startedAt) > 8 {
            clearJob = nil
            Log.write("clearing: the pendant didn't answer")
            job.finish("The pendant didn't answer.")
        }
        if let peripheral, peripheral.state == .connected {
            // What the pendant holds, once a minute while nothing else asks.
            if session == nil, copyDone, clearJob == nil, !holding, storageNotifying,
               now.timeIntervalSince(ownInfoAt) >= 60, nextCheck.map({ $0.timeIntervalSince(now) > 5 }) ?? true,
               let storage = characteristics[OmiGATT.storageData] {
                ownInfoAt = now
                peripheral.writeValue(StorageCommand.info(), for: storage, type: .withResponse)
            }
            if now.timeIntervalSince(lastRSSIRead) >= 10 {
                lastRSSIRead = now
                peripheral.readRSSI()
            }
        }
        tellStats()
    }

    /// Every storage notification, after the copy has had it: INFO replies
    /// say what the pendant holds, and a clear waits on its two answers.
    private func storageReply(_ value: Data) {
        let reply = StorageReply.parse(value)
        if case .info(let info) = reply { observe(info) }
        guard let job = clearJob, session == nil, let peripheral,
              let storage = characteristics[OmiGATT.storageData] else { return }
        switch (job.stage, reply) {
        case (.info, .info(let info)):
            guard info.unread > 0 else {
                clearJob = nil
                Log.write("clearing: nothing to clear")
                job.finish(nil)
                return
            }
            job.stage = .advance
            job.startedAt = Date()
            job.target = info.writeSeq
            Log.write("clearing: freeing \(info.unread) records (\(formatLength(Double(info.unread) * CopiedTally.secondsPerRecord))), up to \(info.writeSeq)")
            let command = info.ringID.map { StorageCommand.advance(ring: $0, to: info.writeSeq) }
                ?? StorageCommand.advance(to: info.writeSeq)
            peripheral.writeValue(command, for: storage, type: .withResponse)
        case (.advance, .ack(let status)):
            // 3.0.21 may answer twice; the first is the answer.
            clearJob = nil
            ownInfoAt = .distantPast
            if status == StorageReply.ok || status == StorageReply.outOfRange {
                // Freed, not copied: not counted in what was copied today.
                if let target = job.target { UserDefaults.standard.set(String(target), forKey: "tallyRead") }
                Log.write("cleared")
                job.finish(nil)
            } else {
                Log.write("clearing: the pendant answered \(status)")
                job.finish("The pendant refused (\(status)).")
            }
        default:
            break
        }
    }

    /// What the pendant holds, and what came off it since it was last asked:
    /// how far its read position moved, less what it overwrote uncopied.
    private func observe(_ info: RingInfo) {
        stats.ring = info
        stats.ringAt = Date()
        let defaults = UserDefaults.standard
        let id = info.ringID.map { String($0, radix: 16) } ?? tag
        if defaults.string(forKey: "tallyRing") == id, clearJob == nil,
           let lastRead = defaults.string(forKey: "tallyRead").flatMap(UInt64.init),
           let lastDropped = defaults.string(forKey: "tallyDropped").flatMap(UInt64.init),
           info.readSeq > lastRead {
            let moved = info.readSeq - lastRead
            let overwritten = info.dropped > lastDropped ? info.dropped - lastDropped : 0
            if moved > overwritten { tally.add(records: Int(moved - overwritten)) }
        }
        defaults.set(id, forKey: "tallyRing")
        defaults.set(String(info.readSeq), forKey: "tallyRead")
        defaults.set(String(info.dropped), forKey: "tallyDropped")
    }

    private func tellStats() {
        stats.copying = session != nil
        stats.clearing = clearJob != nil
        stats.liveHeard = liveHeard
        stats.liveLost = liveLost
        stats.wantMuted = wantMuted
        stats.copiedToday = tally.today()
        guard stats != toldStats else { return }
        toldStats = stats
        let stats = stats
        DispatchQueue.main.async { self.relay?.setStats(stats) }
    }
}

// MARK: - CBCentralManagerDelegate

extension PendantLink: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            connecting = false
            connectOrScan()
            return
        }
        Log.write("Bluetooth \(Self.describe(central.state))")
        // Bluetooth went off or restarted: every connection is gone, with no
        // word of it, and the pendant's handle with them. Asked to connect,
        // a stale handle fails at once, and on 1 Dec that failure was asked
        // again 7,800 times in a tenth of a second. A fresh one is got from
        // its identifier when Bluetooth is back.
        if peripheral != nil {
            endConnection()
            peripheral = nil
        }
        connecting = false
        switch central.state {
        case .poweredOff: status("Bluetooth is off")
        case .unauthorized: status("Bluetooth isn't allowed")
        case .unsupported: status("This device has no Bluetooth LE")
        default: status("Waiting for Bluetooth")
        }
    }

    private static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOff: return "off"
        case .resetting: return "restarting"
        case .unauthorized: return "not allowed"
        case .unsupported: return "unsupported"
        case .poweredOn: return "on"
        default: return "unknown"
        }
    }

    /// iOS started the app again for the pendant: here is the connection it kept.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // Why iOS woke the app, said every time: with nothing restored the
        // relaunch used to leave no trace in the log.
        let restoredList = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        let states = restoredList.map { "\($0.name ?? "a pendant") \(Self.describe($0.state))" }
        let scanning = dict[CBCentralManagerRestoredStateScanServicesKey] != nil
        Log.write("started again by iOS: \(states.isEmpty ? "no pendant" : states.joined(separator: ", "))\(scanning ? ", was scanning" : "")")
        guard let restored = restoredList.first else { return }
        peripheral = restored
        restored.delegate = self
    }

    private static func describe(_ state: CBPeripheralState) -> String {
        switch state {
        case .connected: return "connected"
        case .connecting: return "connecting"
        case .disconnecting: return "disconnecting"
        case .disconnected: return "disconnected"
        @unknown default: return "state \(state.rawValue)"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.peripheral == nil else { return }
        central.stopScan()
        Log.write("found \(peripheral.name ?? "an Omi") (\(peripheral.identifier)), signal \(RSSI)")
        remember(peripheral)
        attach(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connected(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connecting = false
        failedConnects += 1
        // The first, then the 2nd, 4th, 8th...: a run of them can't flood the log.
        if failedConnects & (failedConnects - 1) == 0 {
            Log.write("could not connect\(failedConnects > 1 ? " (\(failedConnects) times)" : ""): \(error?.localizedDescription ?? "no reason given")")
        }
        let quick = connectAskedAt.map { Date().timeIntervalSince($0) < 1 } ?? true
        guard quick else {
            // Refused after a while (the pendant went away mid-way): asked
            // again at once, and iOS holds the request until it is back.
            connectNow()
            return
        }
        // Refused at once: the request is wrong, not the pendant away. Drop
        // the handle, wait 1, 2, 4... up to 20 s, and start over from the
        // identifier. The wait holds background time, so the app isn't
        // suspended with nothing asked of iOS to wake it.
        self.peripheral = nil
        let wait = min(Double(1 << min(failedConnects - 1, 5)), 20)
        var done = false
        let retry = { [weak self] in
            guard let self, !done else { return }
            done = true
            if self.peripheral == nil { self.connectOrScan() }
        }
        let time = BackgroundTime("reconnect") { [weak self] in self?.queue.sync { retry() } }
        queue.asyncAfter(deadline: .now() + wait) {
            retry()
            time.end()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connecting = false
        endConnection()
        progress(nil)
        guard self.peripheral === peripheral else { return }
        Log.write("disconnected: \(error?.localizedDescription ?? "no reason given")")
        assemble()
        // Nothing wakes the app in the background but Bluetooth, so the
        // request to connect again goes in now, not on a timer.
        connectNow()
    }
}

// MARK: - CBPeripheralDelegate

extension PendantLink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let first = [OmiGATT.audioService, OmiGATT.storageService, OmiGATT.timeService]
        let services = (peripheral.services ?? []).sorted {
            (first.firstIndex(of: $0.uuid) ?? first.count) < (first.firstIndex(of: $1.uuid) ?? first.count)
        }
        awaitingServices = Set(services.map(\.uuid))
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    /// Begins once every service has answered, and once per connection. A
    /// connection iOS kept while the app was closed comes back with every
    /// service's characteristics already known, so "none is missing" was
    /// true at the first answer and at each after it: the connection began
    /// once per service (logged as ten "connected" lines in a millisecond).
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let information = [OmiGATT.firmwareRevision, OmiGATT.modelNumber, OmiGATT.serialNumber,
                           OmiGATT.hardwareRevision, OmiGATT.manufacturer]
        for characteristic in service.characteristics ?? [] {
            characteristics[characteristic.uuid] = characteristic
            if information.contains(characteristic.uuid) { peripheral.readValue(for: characteristic) }
        }
        awaitingServices.remove(service.uuid)
        if service.uuid == OmiGATT.audioService { listen(on: peripheral) }
        guard awaitingServices.isEmpty, !begun else { return }
        begun = true
        begin(on: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        stats.rssi = RSSI.intValue
        if Date().timeIntervalSince(lastSignalLog) >= 120 {
            lastSignalLog = Date()
            Log.write("signal \(RSSI.intValue) dBm\(battery.map { ", battery \($0)%" } ?? "")")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error { Log.write("notifications for \(characteristic.uuid): \(error.localizedDescription)") }
        if characteristic.uuid == OmiGATT.audioData, characteristic.isNotifying, !listenLogged {
            listenLogged = true
            Log.write("listening \(sinceLinkUp()) after the link came up")
        }
        if characteristic.uuid == OmiGATT.storageData, characteristic.isNotifying {
            storageNotifying = true
            startCopyIfReady()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let value = characteristic.value else { return }
        switch characteristic.uuid {
        case OmiGATT.storageData:
            session?.received(value)
            storageReply(value)
        case OmiGATT.audioData:
            if liveOn { live(value) }
        case OmiGATT.batteryLevel:
            guard let level = value.first.map(Int.init), level != battery else { return }
            if battery == nil || abs(level - (battery ?? level)) >= 5 || level <= 20 { Log.write("battery \(level)%") }
            battery = level
            DispatchQueue.main.async { self.relay?.setBattery(level) }
        case OmiGATT.timeRead:
            let bytes = [UInt8](value.prefix(4))
            if bytes.count == 4 {
                pendantEpoch = bytes.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
                drift = pendantEpoch == 0 ? 0 : TimeInterval(pendantEpoch) - Date().timeIntervalSince1970
                Log.write(pendantEpoch == 0 ? "the pendant's clock was never set" : "the pendant's clock is \(Int(drift)) s from this phone's")
            }
            clockRead = true
            startCopyIfReady()
        case OmiGATT.firmwareRevision:
            firmware = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
            Log.write("firmware \(firmware ?? "?")")
            settings.firmware = firmware
            tellSettings()
            if let firmware { DispatchQueue.main.async { self.relay?.firmwareRead(firmware) } }
        case OmiGATT.modelNumber, OmiGATT.serialNumber, OmiGATT.hardwareRevision, OmiGATT.manufacturer:
            let text = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
            let found = text.isEmpty ? nil : text
            switch characteristic.uuid {
            case OmiGATT.modelNumber: stats.device.model = found
            case OmiGATT.serialNumber: stats.device.serial = found
            case OmiGATT.hardwareRevision: stats.device.hardware = found
            default: stats.device.manufacturer = found
            }
        case OmiGATT.button:
            pressed(value)
        case OmiGATT.mute:
            guard let muted = value.first.map({ $0 != 0 }) else { return }
            if awaitingTap {
                settings.muted = muted
                pendantMutedSeen = muted
                wantMuted = muted
                tellSettings()
                afterTap(muted)
                return
            }
            // A read sent before a write can come back after it with the old
            // value; shown, it flipped the switch back for up to half a minute.
            if let written = muteWrittenAt, Date().timeIntervalSince(written) < 3, muted != wantMuted { return }
            if !muteChecked {
                muteChecked = true
                if let want = wantMuted, want != muted, pendantMutedSeen == nil || pendantMutedSeen == muted {
                    // Asked for here while the pendant was away: done now.
                    Log.write("the pendant was \(muted ? "muted" : "recording"); \(want ? "muting" : "unmuting") it as asked")
                    settings.muted = muted
                    mute(want, buzz: false)
                    return
                }
                if let seen = pendantMutedSeen, seen != muted {
                    Log.write(muted ? "muted on the pendant while away" : "unmuted on the pendant while away")
                }
            }
            // Otherwise what the pendant says holds, a tap on it included.
            // Muted by itself (a tap while away): the next tap may undo it.
            if muted, pendantMutedSeen == false { mutedHere = false }
            settings.muted = muted
            pendantMutedSeen = muted
            wantMuted = muted
            tellSettings()
        case OmiGATT.brightness:
            settings.brightness = value.first.map(Int.init)
            tellSettings()
        case OmiGATT.gain:
            settings.gain = value.first.map(Int.init)
            tellSettings()
        case OmiGATT.charging:
            settings.charging = value.first.map { $0 != 0 }
            tellSettings()
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let error else { return }
        Log.write("write to \(characteristic.uuid) failed: \(error.localizedDescription)")
        if characteristic.uuid == OmiGATT.mute { muteWrittenAt = nil }
        // What was shown as set may not be: ask the pendant.
        if characteristic.service?.uuid == OmiGATT.settingsService { readSettings() }
    }
}
