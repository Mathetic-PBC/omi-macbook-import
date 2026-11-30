import Foundation

/// The packets of an Ogg stream (RFC 3533), in order, header packets
/// included. Reads the pages and joins packets that cross them; does not
/// check CRCs, since a damaged page is what is being looked for.
public enum OggPackets {
    public static func read(_ url: URL) throws -> [Data]? {
        read(try Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// Nil when the bytes aren't a run of Ogg pages from the start.
    public static func read(_ data: Data) -> [Data]? {
        let bytes = [UInt8](data)
        var packets: [Data] = []
        var current: [UInt8] = []
        var index = 0
        while index < bytes.count {
            guard index + 27 <= bytes.count, bytes[index] == 0x4F, bytes[index + 1] == 0x67,
                  bytes[index + 2] == 0x67, bytes[index + 3] == 0x53 else { return nil }
            let count = Int(bytes[index + 26])
            guard index + 27 + count <= bytes.count else { return nil }
            var body = index + 27 + count
            for segment in bytes[(index + 27)..<(index + 27 + count)] {
                let length = Int(segment)
                guard body + length <= bytes.count else { return nil }
                current += bytes[body..<(body + length)]
                body += length
                if length < 255 {
                    packets.append(Data(current))
                    current = []
                }
            }
            index = body
        }
        return packets
    }
}

/// Recordings the pendant never made: a damaged stretch of its ring read
/// back as audio. Their packets are not the pendant's shape (one mono 20 ms
/// frame each, the same test as `PendantRecord.isSound`), or their start is
/// impossible. They are moved, with their notes and transcripts, into
/// `.omi-import/quarantine/` under the same relative paths, and their ledger
/// lines into `quarantine/ledger.json`. Nothing is deleted.
public struct Quarantine {
    public let layout: RecordingLayout

    public init(layout: RecordingLayout) {
        self.layout = layout
    }

    public var folder: URL { layout.stateFolder.appendingPathComponent("quarantine", isDirectory: true) }
    public var ledgerURL: URL { folder.appendingPathComponent("ledger.json") }

    public enum Reason: String, Equatable {
        /// Most packets aren't one mono 20 ms Opus frame, or no audio at all.
        case shape
        /// Starts before 2024 or after tomorrow.
        case date
    }

    /// 2024-01-01 00:00 UTC, as `PendantRecord.earliest`.
    public static let earliest = Date(timeIntervalSince1970: TimeInterval(PendantRecord.earliest))

    /// The end of tomorrow, where `now` is.
    public static func latest(now: Date, calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 2, to: today) ?? now.addingTimeInterval(2 * 86_400)
    }

    /// One audio packet the pendant could have made.
    public static func isPendantFrame(_ packet: Data) -> Bool {
        guard let toc = packet.first else { return false }
        return toc & 0x07 == 0 && OpusPacket.samples(packet) == 960
    }

    /// Whether a recording could have begun then.
    public static func isPossible(_ start: Date, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        start >= earliest && start <= latest(now: now, calendar: calendar)
    }

    /// Why this recording is damaged, or nil when it is sound. Audio that
    /// isn't there can't be judged by its shape, only by its date.
    public static func reason(start: Date, audio: URL, now: Date = Date(), calendar: Calendar = .current) -> Reason? {
        guard FileManager.default.fileExists(atPath: audio.path) else {
            return isPossible(start, now: now, calendar: calendar) ? nil : .date
        }
        let packets = (try? OggPackets.read(audio)) ?? nil
        guard let packets else { return .shape }
        // The first two packets are the Opus headers (RFC 7845 §5).
        let sound = packets.dropFirst(2)
        // Most packets, not all: a real 4-minute recording of his had one
        // odd packet in 12,994; damaged ones are bad nearly throughout.
        let bad = sound.filter { !isPendantFrame($0) }.count
        if sound.isEmpty || bad * 2 > sound.count { return .shape }
        return isPossible(start, now: now, calendar: calendar) ? nil : .date
    }

    /// What `run` would move, without moving it.
    public func damaged(now: Date = Date()) -> [(recording: Recording, reason: Reason)] {
        Ledger.load(from: layout.ledgerURL).recordings.compactMap { recording in
            Self.reason(start: recording.start, audio: layout.folder.appendingPathComponent(recording.file), now: now)
                .map { (recording, $0) }
        }
    }

    /// Moves every damaged recording aside and drops it from the ledger.
    /// Running it again finds nothing more to do.
    @discardableResult
    public func run(now: Date = Date(), only files: Set<String>? = nil) throws -> [(recording: Recording, reason: Reason)] {
        var found = damaged(now: now)
        if let files { found = found.filter { files.contains($0.recording.file) } }
        guard !found.isEmpty else { return [] }
        let manager = FileManager.default
        var aside = Ledger.load(from: ledgerURL)
        var emptied = Set<URL>()
        for (recording, _) in found {
            let note = (recording.file as NSString).deletingPathExtension + ".md"
            let transcript = "transcripts/" + (recording.file as NSString).deletingPathExtension + ".json"
            let moves: [(URL, String)] = [
                (layout.folder.appendingPathComponent(recording.file), recording.file),
                (layout.folder.appendingPathComponent(note), note),
                (layout.stateFolder.appendingPathComponent("held/" + note), note),
                (layout.transcriptURL(for: recording.file), transcript),
            ]
            for (from, relative) in moves where manager.fileExists(atPath: from.path) {
                let to = Self.free(folder.appendingPathComponent(relative))
                try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.moveItem(at: from, to: to)
                emptied.insert(from.deletingLastPathComponent())
            }
            if !aside.recordings.contains(recording) { aside.recordings.append(recording) }
        }
        try aside.save(to: ledgerURL)
        var ledger = Ledger.load(from: layout.ledgerURL)
        let gone = Set(found.map(\.recording.file))
        ledger.recordings.removeAll { gone.contains($0.file) }
        try ledger.save(to: layout.ledgerURL)
        // Day folders left with nothing in them (macOS's .DS_Store aside) go.
        for directory in emptied where directory.standardizedFileURL != layout.folder.standardizedFileURL {
            Self.removeIfEmpty(directory)
        }
        return found
    }

    /// The URL itself, or the same name with " 2", " 3"… when it is taken.
    static func free(_ url: URL) -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var counter = 2
        while true {
            let candidate = url.deletingLastPathComponent().appendingPathComponent("\(base) \(counter)" + (ext.isEmpty ? "" : ".\(ext)"))
            if !manager.fileExists(atPath: candidate.path) { return candidate }
            counter += 1
        }
    }

    static func removeIfEmpty(_ directory: URL) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path),
              names.allSatisfy({ $0 == ".DS_Store" }) else { return }
        try? manager.removeItem(at: directory)
    }
}
