import CryptoKit
import Foundation

/// How a recording gets from the phone to the Mac that keeps it.
///
/// The phone encrypts each finished recording and leaves it in a mailbox (a
/// small server; see `Mailbox`). The Mac collects it whenever it is awake,
/// checks it, files it, and tells the mailbox it may let go. The phone
/// deletes its copy once the mailbox has confirmed the whole recording; from
/// then until the Mac collects it, the mailbox's copy is the only one.
///
/// What travels with the audio is the `HandoffOffer`: when the recording
/// started, how long it is, from which pendant, and its SHA-256, which the
/// Mac checks before it keeps anything.
public struct HandoffOffer: Codable, Equatable {
    public var version = 1
    public var start: Date
    public var seconds: Double
    public var bytes: Int
    public var sha256: String
    public var device: String
    public var firmware: String?
    public var clockNote: String?

    public init(start: Date, seconds: Double, bytes: Int, sha256: String, device: String,
                firmware: String? = nil, clockNote: String? = nil) {
        self.start = start
        self.seconds = seconds
        self.bytes = bytes
        self.sha256 = sha256
        self.device = device
        self.firmware = firmware
        self.clockNote = clockNote
    }

    /// A finished recording in the phone's own folder, measured.
    public init(_ recording: Recording, in folder: URL) throws {
        let url = folder.appendingPathComponent(recording.file)
        let bytes = (try FileManager.default.attributesOfItem(atPath: url.path))[.size] as? Int ?? 0
        self.init(start: recording.start, seconds: recording.seconds, bytes: bytes,
                  sha256: try FileDigest.sha256(of: url), device: recording.device,
                  firmware: recording.firmware, clockNote: recording.clockNote)
    }

    /// The name the mailbox knows this recording by. Made from the audio's
    /// hash, so offering the same recording twice is offering one thing.
    public var mailboxID: UUID {
        var bytes = [UInt8](SHA256.hash(data: Data("omi-import item \(sha256)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x40
        bytes[8] = bytes[8] & 0x3F | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

public enum HandoffError: Error, Equatable {
    /// It got here and isn't what it said it was.
    case refused(String)
}

// MARK: - The pairing code

/// The secret the Mac makes and the phone is given once. Twenty characters,
/// 100 bits, from an alphabet with no letters that read as digits.
public enum Pairing {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    public static let length = 20

    public static func newCode() -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
    }

    /// The code as typed, tidied: any case, with or without dashes, I and L
    /// for 1, O for 0. Nil when it isn't a whole code.
    public static func normalize(_ typed: String) -> String? {
        var out = ""
        for character in typed.uppercased() {
            switch character {
            case "I", "L": out.append("1")
            case "O": out.append("0")
            case _ where alphabet.contains(character): out.append(character)
            case "-", " ", "\n": continue
            default: return nil
            }
        }
        return out.count == length ? out : nil
    }

    /// In fives, for reading across a room.
    public static func display(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 5).map { offset -> String in
            let start = code.index(code.startIndex, offsetBy: offset)
            return String(code[start..<(code.index(start, offsetBy: 5, limitedBy: code.endIndex) ?? code.endIndex)])
        }.joined(separator: "-")
    }
}

/// Everything the phone needs to use the Mac's mailbox, as one link: where
/// the mailbox is and the pairing code. The Mac shows it as a QR code.
///
///     omirelay://pair?at=https%3A%2F%2F…%2Ffunctions%2Fv1%2Fmailbox&code=0123456789ABCDEFGHJK
public struct PairingLink: Equatable {
    public var mailbox: URL
    public var code: String

    public init(mailbox: URL, code: String) {
        self.mailbox = mailbox
        self.code = code
    }

    public init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "omirelay", parts.host == "pair",
              let at = parts.queryItems?.first(where: { $0.name == "at" })?.value,
              let mailbox = MailboxAddress.url(from: at),
              let code = parts.queryItems?.first(where: { $0.name == "code" })?.value.flatMap(Pairing.normalize)
        else { return nil }
        self.init(mailbox: mailbox, code: code)
    }

    public var text: String {
        var parts = URLComponents()
        parts.scheme = "omirelay"
        parts.host = "pair"
        parts.queryItems = [URLQueryItem(name: "at", value: mailbox.absoluteString), URLQueryItem(name: "code", value: code)]
        return parts.string ?? ""
    }
}

public enum MailboxAddress {
    /// A mailbox's address from what was typed or pasted: the function's own
    /// URL, or just the Supabase project's, which the path is added to.
    public static func url(from typed: String) -> URL? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)"),
              parts.scheme == "https" || parts.host == "127.0.0.1" || parts.host == "localhost",
              let host = parts.host, host.contains(".") || host == "localhost"
        else { return nil }
        if parts.path.isEmpty || parts.path == "/" { parts.path = "/functions/v1/mailbox" }
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}

public enum FileDigest {
    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().hex
    }
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: - The Mac's side

/// Puts a recording that arrived into the import folder: the audio, a note
/// beside it, and a line in the ledger. One recording at a time.
public actor HandoffStore {
    public let layout: RecordingLayout

    public init(layout: RecordingLayout) {
        self.layout = layout
    }

    /// Where this recording already is, if it was taken before. A recording
    /// deleted from the folder since still counts: it is not taken again.
    public func held(_ offer: HandoffOffer) -> String? {
        Ledger.load(from: layout.ledgerURL).recordings.first { $0.digest == offer.sha256 }?.file
    }

    /// Clears what a collection cut short left behind.
    public func sweep() {
        try? FileManager.default.removeItem(at: layout.incomingFolder)
    }

    /// A folder of its own for one item on its way in.
    public func staging() throws -> URL {
        let url = layout.incomingFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Takes a file that arrived whole. Throws, and removes it, when it
    /// isn't what the offer said. Taking the same recording twice gives the
    /// first one back.
    public func place(_ offer: HandoffOffer, temporary: URL, digest: String, now: Date = Date()) throws -> Recording {
        let manager = FileManager.default
        let size = (try? manager.attributesOfItem(atPath: temporary.path))?[.size] as? Int ?? -1
        guard digest == offer.sha256, size == offer.bytes else {
            try? manager.removeItem(at: temporary)
            throw HandoffError.refused("The recording didn't arrive whole.")
        }
        var ledger = Ledger.load(from: layout.ledgerURL)
        if let existing = ledger.recordings.first(where: { $0.digest == digest }) {
            try? manager.removeItem(at: temporary)
            return existing
        }
        let day = layout.dayFolder(for: offer.start)
        try manager.createDirectory(at: day, withIntermediateDirectories: true)
        let base = layout.baseName(for: offer.start) { name in
            manager.fileExists(atPath: day.appendingPathComponent("\(name).opus").path)
                || manager.fileExists(atPath: day.appendingPathComponent("\(name).md").path)
        }
        let audio = day.appendingPathComponent("\(base).opus")
        try manager.moveItem(at: temporary, to: audio)
        let recording = Recording(file: "\(day.lastPathComponent)/\(audio.lastPathComponent)", start: offer.start,
                                  seconds: offer.seconds, bytes: size, device: offer.device, firmware: offer.firmware,
                                  clockNote: offer.clockNote, importedAt: now, digest: digest)
        try layout.write(note: layout.note(for: recording), for: recording, previous: nil)
        ledger.recordings.append(recording)
        try ledger.save(to: layout.ledgerURL)
        return recording
    }
}
