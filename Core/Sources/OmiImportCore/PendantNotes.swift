import CryptoKit
import Foundation

// What the phone and the Mac tell each other about the pendant beyond the
// three notes in Mailbox.swift: a firmware file sent from the Mac to the
// phone, and what came off the pendant today.

// MARK: - A firmware file, from the Mac to the phone

extension MailboxNote {
    /// Mac → phone: a firmware file to install, as an offer (this note) and
    /// its parts (`firmware-1`, `firmware-2`, …).
    public static let firmware = "firmware"

    static func firmwarePart(_ index: Int) -> String { "firmware-\(index)" }
}

/// What the Mac offers: which file, how big, and how many notes it is in.
public struct FirmwareOffer: Codable, Equatable, Sendable {
    /// New with every file sent; the parts are bound to it.
    public var id: UUID
    /// What the person called it on the Mac, e.g. "3.0.24 tap to mute".
    public var version: String
    /// The file's name, for showing.
    public var name: String
    public var bytes: Int
    public var sha256: String
    public var parts: Int
    public var at: Date
    /// The Mac took it back; the phone forgets it.
    public var withdrawn: Bool?

    public init(id: UUID = UUID(), version: String, name: String, bytes: Int, sha256: String, parts: Int,
                at: Date = Date(), withdrawn: Bool? = nil) {
        self.id = id
        self.version = version
        self.name = name
        self.bytes = bytes
        self.sha256 = sha256
        self.parts = parts
        self.at = at
        self.withdrawn = withdrawn
    }
}

/// A firmware file carried as sealed notes, not as a mailbox item.
///
/// Items are recordings: the Mac collects every ready item and files it.
/// A firmware file never becomes one, so the collector can't mistake it for
/// a recording. A note holds at most 65,536 characters (the `mailbox_docs`
/// table), so the file is cut into parts of 48,000 bytes, each sealed with
/// ChaCha20-Poly1305 under a key of its own (HKDF of the content key,
/// "firmware") and bound to its offer, its number and the count, so parts
/// can't be swapped between files or reordered. The parts go up first and
/// the offer last, so an offer is never seen before what it names. The
/// phone checks the whole against the offer's SHA-256 before using it.
public enum FirmwareNotes {
    /// Under 65,536 characters once sealed (28 bytes more) and in base64 (4/3).
    public static let partBytes = 48_000
    /// A pendant's update file is about 0.4 MB; this is far above it.
    public static let maxBytes = 8 << 20

    static func key(_ keys: MailboxKeys) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: keys.content, info: Data("firmware".utf8), outputByteCount: 32)
    }

    static func binding(_ id: UUID, _ index: Int, _ count: Int) -> Data {
        Data("\(id.uuidString.lowercased())/\(index)/\(count)".utf8)
    }

    public enum Failure: Error, Equatable {
        case tooBig(Int)
        case empty
    }

    /// The notes that carry `data`: the parts in order, then the offer.
    public static func seal(_ data: Data, version: String, name: String, keys: MailboxKeys,
                            id: UUID = UUID(), at: Date = Date()) throws -> (offer: FirmwareOffer, notes: [(name: String, body: String)]) {
        guard !data.isEmpty else { throw Failure.empty }
        guard data.count <= maxBytes else { throw Failure.tooBig(data.count) }
        let count = (data.count + partBytes - 1) / partBytes
        let key = key(keys)
        var notes: [(name: String, body: String)] = []
        for index in 0..<count {
            let chunk = data.subdata(in: (index * partBytes)..<min(data.count, (index + 1) * partBytes))
            let box = try ChaChaPoly.seal(chunk, using: key, authenticating: binding(id, index + 1, count))
            notes.append((MailboxNote.firmwarePart(index + 1), box.combined.base64EncodedString()))
        }
        let offer = FirmwareOffer(id: id, version: version, name: name, bytes: data.count,
                                  sha256: SHA256.hash(data: data).hex, parts: count, at: at)
        notes.append((MailboxNote.firmware, try Sealed.note(offer, keys: keys)))
        return (offer, notes)
    }

    /// The offer in the notes, if there is one this code can read.
    public static func offer(in notes: [String: String], keys: MailboxKeys) -> FirmwareOffer? {
        guard let body = notes[MailboxNote.firmware], !body.isEmpty else { return nil }
        return try? Sealed.read(FirmwareOffer.self, note: body, keys: keys)
    }

    /// The file the notes carry, checked against its offer. Nil when there is
    /// no offer, it was withdrawn, or a part hasn't arrived yet; throws
    /// `SealedError.damaged` when a part or the whole doesn't check out.
    public static func open(_ notes: [String: String], keys: MailboxKeys) throws -> (offer: FirmwareOffer, data: Data)? {
        guard let offer = offer(in: notes, keys: keys), offer.withdrawn != true else { return nil }
        guard offer.parts > 0, offer.bytes <= maxBytes else { throw SealedError.damaged }
        let key = key(keys)
        var data = Data(capacity: offer.bytes)
        for index in 1...offer.parts {
            guard let body = notes[MailboxNote.firmwarePart(index)], !body.isEmpty else { return nil }
            guard let combined = Data(base64Encoded: body), let box = try? ChaChaPoly.SealedBox(combined: combined),
                  let chunk = try? ChaChaPoly.open(box, using: key, authenticating: binding(offer.id, index, offer.parts))
            else {
                // A part left from an earlier file, not yet replaced: still arriving.
                return nil
            }
            data.append(chunk)
        }
        guard data.count == offer.bytes, SHA256.hash(data: data).hex == offer.sha256 else { throw SealedError.damaged }
        return (offer, data)
    }

    /// Writes the file the notes carry into `folder`, named after the offer.
    public static func save(_ notes: [String: String], keys: MailboxKeys, into folder: URL) throws -> (offer: FirmwareOffer, url: URL)? {
        guard let (offer, data) = try open(notes, keys: keys) else { return nil }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("firmware-\(offer.id.uuidString.lowercased()).zip")
        try data.write(to: url, options: .atomic)
        return (offer, url)
    }
}

public extension MailboxClient {
    /// The Mac's side: leaves a firmware file for the phone. The phone picks
    /// it up on its next look in the mailbox (about a minute) and keeps it,
    /// ready to install. Sending another replaces it.
    @discardableResult
    func sendFirmware(_ zip: URL, version: String) async throws -> FirmwareOffer {
        let data = try Data(contentsOf: zip)
        let sealed = try FirmwareNotes.seal(data, version: version, name: zip.lastPathComponent, keys: keys)
        // Parts first, offer last: the offer is never read before its parts are there.
        for note in sealed.notes where note.name != MailboxNote.firmware {
            try await leaveRaw(name: note.name, body: note.body)
        }
        try await leaveRaw(name: MailboxNote.firmware, body: sealed.notes.last!.body)
        return sealed.offer
    }

    /// The phone's side, for a one-off look: the firmware file waiting in
    /// the mailbox, written to `folder`, with its version. Nil when there is
    /// none or it hasn't all arrived.
    func fetchFirmware(into folder: URL = FileManager.default.temporaryDirectory) async throws -> (version: String, url: URL)? {
        let notes = try await notes().notes
        guard let saved = try FirmwareNotes.save(notes, keys: keys, into: folder) else { return nil }
        return (saved.offer.version, saved.url)
    }

    /// The Mac's side: takes the file back and empties its parts, so neither
    /// device downloads them again. The Mac does this once the phone reports
    /// holding the file (`PendantReport.customFirmware`) or has installed it.
    func withdrawFirmware() async throws {
        let notes = try await notes().notes
        guard var offer = FirmwareNotes.offer(in: notes, keys: keys) else { return }
        offer.withdrawn = true
        try await leave(offer, as: MailboxNote.firmware)
        for index in 1...max(1, offer.parts) where notes[MailboxNote.firmwarePart(index)]?.isEmpty == false {
            try await leaveRaw(name: MailboxNote.firmwarePart(index), body: "")
        }
    }
}

// MARK: - What came off the pendant today

/// Bytes and seconds of audio taken off the pendant on one day of the
/// phone's calendar.
public struct CopiedToday: Codable, Equatable, Sendable {
    /// "2026-11-30", in the phone's time zone.
    public var day: String
    public var bytes: Int
    public var seconds: Double

    public init(day: String, bytes: Int = 0, seconds: Double = 0) {
        self.day = day
        self.bytes = bytes
        self.seconds = seconds
    }

    /// The `day` for a date, in this device's time zone.
    public static func key(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// Adds up what came off the pendant, per local day, in a small JSON file,
/// so the figure survives the app being suspended, closed or relaunched.
/// Thread-safe.
public final class CopiedTally {
    /// Measured on a real pendant: 21,600 records held 1,967 s of audio.
    public static let secondsPerRecord = 1_967.0 / 21_600
    /// How long a write may wait: what is added meanwhile is in memory only.
    public static let saveEvery: TimeInterval = 10
    static let keepDays = 31

    private let url: URL
    private let calendar: Calendar
    private let lock = NSLock()
    private var days: [String: CopiedToday]
    private var dirty = false
    private var savedAt = Date.distantPast

    public init(url: URL, timeZone: TimeZone = .current) {
        self.url = url
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([CopiedToday].self, from: $0) } ?? []
        days = Dictionary(saved.map { ($0.day, $0) }, uniquingKeysWith: { a, b in a.bytes >= b.bytes ? a : b })
    }

    public func day(_ date: Date) -> String {
        CopiedToday.key(for: date, timeZone: calendar.timeZone)
    }

    public func add(bytes: Int, seconds: Double, at date: Date = Date()) {
        guard bytes > 0 || seconds > 0 else { return }
        lock.lock()
        let key = day(date)
        var entry = days[key] ?? CopiedToday(day: key)
        entry.bytes += bytes
        entry.seconds += seconds
        days[key] = entry
        dirty = true
        let due = date.timeIntervalSince(savedAt) >= Self.saveEvery
        lock.unlock()
        if due { save() }
    }

    /// Records of the pendant's ring, 444 bytes each.
    public func add(records: Int, at date: Date = Date()) {
        add(bytes: records * PendantRecord.size, seconds: Double(records) * Self.secondsPerRecord, at: date)
    }

    public func today(at date: Date = Date()) -> CopiedToday {
        lock.lock()
        defer { lock.unlock() }
        let key = day(date)
        return days[key] ?? CopiedToday(day: key)
    }

    /// Writes what was added since the last write.
    public func save() {
        lock.lock()
        guard dirty else {
            lock.unlock()
            return
        }
        let recent = days.values.sorted { $0.day > $1.day }.prefix(Self.keepDays)
        days = Dictionary(recent.map { ($0.day, $0) }, uniquingKeysWith: { a, _ in a })
        let data = try? JSONEncoder().encode(Array(recent))
        dirty = false
        savedAt = Date()
        lock.unlock()
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
