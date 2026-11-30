import Foundation

/// Recordings from the pendant that follow one another closely enough to be
/// one conversation: each starts less than `gap` after the one before ended.
/// The pendant ends a recording after a minute of quiet, and a backlog used
/// to be cut every few minutes; a conversation puts those back together.
public struct Conversation: Equatable, Identifiable {
    public static let gap: TimeInterval = 10 * 60

    /// Oldest first.
    public var parts: [Recording]

    public init(parts: [Recording]) {
        self.parts = parts
    }

    /// The first recording's audio file: stable while nothing earlier joins.
    public var id: String { parts[0].file }
    public var start: Date { parts[0].start }
    public var end: Date { parts.map { $0.start.addingTimeInterval($0.seconds) }.max() ?? start }
    /// Audio, adding up the parts.
    public var seconds: Double { parts.reduce(0) { $0 + $1.seconds } }
    public var files: [String] { parts.map(\.file) }

    /// Oldest first.
    public static func group(_ recordings: [Recording], gap: TimeInterval = Conversation.gap) -> [Conversation] {
        var conversations: [Conversation] = []
        var current: [Recording] = []
        var end = Date.distantPast
        for recording in recordings.sorted(by: { $0.start == $1.start ? $0.file < $1.file : $0.start < $1.start }) {
            if !current.isEmpty, recording.start.timeIntervalSince(end) >= gap {
                conversations.append(Conversation(parts: current))
                current = []
            }
            current.append(recording)
            end = max(current.count == 1 ? recording.start : end, recording.start.addingTimeInterval(recording.seconds))
        }
        if !current.isEmpty { conversations.append(Conversation(parts: current)) }
        return conversations
    }
}

/// Which conversations reach Engelbart: those with enough speech, less any
/// that sound like a television, with a choice made by hand over both.
public struct EngelbartRule: Codable, Equatable, Sendable {
    /// Seconds of speech a conversation needs. Zero lets everything through.
    public var leastSpeech: Double
    /// Leave out conversations the speech model took for TV, film or video.
    public var leaveOutMedia: Bool

    public static let standard = EngelbartRule(leastSpeech: 60, leaveOutMedia: true)

    public init(leastSpeech: Double, leaveOutMedia: Bool) {
        self.leastSpeech = leastSpeech
        self.leaveOutMedia = leaveOutMedia
    }

    public enum Verdict: Equatable, Sendable {
        case shown
        /// Shown because it was chosen by hand.
        case chosen
        /// Too little speech.
        case short
        case media
        /// Not transcribed yet.
        case waiting
        /// Left out by hand.
        case leftOut

        public var reaches: Bool { self == .shown || self == .chosen }
    }

    /// `speech` is nil while nothing of it is transcribed.
    public func verdict(speech: Double?, media: Bool, choice: Bool?) -> Verdict {
        if let choice { return choice ? .chosen : .leftOut }
        guard let speech else { return .waiting }
        if leaveOutMedia, media { return .media }
        return speech >= leastSpeech ? .shown : .short
    }
}

/// What the app keeps about the folder's notes, beside the ledger.
public struct FolderState: Codable, Equatable {
    public var version = 1
    /// For each note the app wrote, by path relative to the folder: the
    /// SHA-256 of what it wrote. A note that no longer matches was edited by
    /// a person and is never written over or moved again.
    public var notes: [String: String] = [:]
    /// Conversations put in or left out of Engelbart by hand, by a recording
    /// of theirs (or a cloud note's file). The latest choice among a
    /// conversation's recordings is the conversation's.
    public var choices: [String: Choice] = [:]

    public struct Choice: Codable, Equatable {
        public var include: Bool
        public var at: Date

        public init(include: Bool, at: Date = Date()) {
            self.include = include
            self.at = at
        }
    }

    public init() {}

    /// The choice that holds for a conversation made of these files.
    public func choice(for files: [String]) -> Bool? {
        files.compactMap { choices[$0] }.max { $0.at < $1.at }?.include
    }

    public mutating func choose(_ include: Bool?, for files: [String], at: Date = Date()) {
        for file in files { choices[file] = include.map { Choice(include: $0, at: at) } }
    }

    public static func load(from url: URL) -> FolderState {
        guard let data = try? Data(contentsOf: url) else { return FolderState() }
        return (try? Coding.decoder.decode(FolderState.self, from: data)) ?? FolderState()
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Coding.encoder.encode(self).write(to: url, options: .atomic)
    }
}

extension RecordingLayout {
    public var folderStateURL: URL { stateFolder.appendingPathComponent("folder.json") }
    /// Notes left out of Engelbart, under the same relative paths.
    public var heldFolder: URL { stateFolder.appendingPathComponent("held", isDirectory: true) }
    /// Notes the app wrote that a later note replaced: a recording's own
    /// note once it is part of a conversation's.
    public var supersededFolder: URL { stateFolder.appendingPathComponent("superseded", isDirectory: true) }

    /// A note's path, relative to the folder, for a recording's audio file.
    public static func notePath(for file: String) -> String {
        (file as NSString).deletingPathExtension + ".md"
    }

    public static func heldPath(_ note: String) -> String { ".omi-import/held/" + note }
}

/// Puts each conversation's note where it belongs: in its day's folder,
/// which Engelbart reads, or in `.omi-import/held/`, which it doesn't. A
/// conversation's note takes the name of its first recording. The notes its
/// other recordings had before are moved to `.omi-import/superseded/`.
///
/// A note is only ever written over, or moved, when it is still exactly what
/// the app last wrote there (or the plain note written at import). One a
/// person has edited stays as it is, where it is.
public struct NoteArranger {
    public let layout: RecordingLayout
    private let manager = FileManager.default

    public init(layout: RecordingLayout) {
        self.layout = layout
    }

    public enum Placement: Equatable {
        /// Where Engelbart reads it; the path relative to the folder.
        case shown(String)
        case held(String)
        /// A person edited the note at this path; nothing was changed.
        case edited(String)

        public var path: String {
            switch self { case .shown(let path), .held(let path), .edited(let path): return path }
        }
    }

    public struct Summary: Equatable {
        public var written = 0
        public var moved = 0
        public var superseded = 0
        public var edited = 0

        public init() {}
    }

    private func url(_ relative: String) -> URL { layout.folder.appendingPathComponent(relative) }

    /// True when the note at `relative` is the app's own; nil when there is none.
    private func ours(_ relative: String, state: FolderState, legacy: (Data) -> Bool) -> Bool? {
        guard let data = try? Data(contentsOf: url(relative)) else { return nil }
        if let digest = state.notes[relative], digest == data.sha256 { return true }
        return legacy(data)
    }

    /// Recognises a recording's note as the app's from before conversations:
    /// the plain note from import, or the transcribed note whose digest the
    /// transcript kept.
    public func legacyCheck(for parts: [Recording], transcripts: [String: Transcript]) -> (Data) -> Bool {
        { data in
            let digest = data.sha256
            return parts.contains { part in
                transcripts[part.file]?.noteDigest == digest || layout.isPlainNote(data, for: part)
            }
        }
    }

    /// Writes one conversation's note, shown or held.
    @discardableResult
    public func place(_ conversation: Conversation, include: Bool, transcripts: [String: Transcript], people: People,
                      state: inout FolderState, summary: inout Summary) throws -> Placement {
        let primary = RecordingLayout.notePath(for: conversation.id)
        let held = RecordingLayout.heldPath(primary)
        let (want, other) = include ? (primary, held) : (held, primary)
        let legacy = legacyCheck(for: [conversation.parts[0]], transcripts: transcripts)

        switch ours(other, state: state, legacy: legacy) {
        case .some(false):
            summary.edited += 1
            return .edited(other)
        case .some(true):
            switch ours(want, state: state, legacy: legacy) {
            case .some(false):
                summary.edited += 1
                return .edited(want)
            case .some(true):
                try supersede(other, state: &state, summary: &summary)
            case nil:
                try manager.createDirectory(at: url(want).deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.moveItem(at: url(other), to: url(want))
                if let digest = state.notes.removeValue(forKey: other) { state.notes[want] = digest }
                summary.moved += 1
                Quarantine.removeIfEmpty(url(other).deletingLastPathComponent())
            }
        case nil:
            break
        }

        if ours(want, state: state, legacy: legacy) == false {
            summary.edited += 1
            return .edited(want)
        }
        let text = layout.note(for: conversation.parts, transcripts: transcripts, people: people,
                               in: url(want).deletingLastPathComponent())
        let data = Data(text.utf8)
        if (try? Data(contentsOf: url(want))) != data {
            try manager.createDirectory(at: url(want).deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url(want), options: .atomic)
            summary.written += 1
        }
        state.notes[want] = data.sha256
        return include ? .shown(want) : .held(want)
    }

    /// Every conversation's note, then the notes no conversation uses any
    /// more: a recording's own note once it is a later part of a
    /// conversation, or a conversation's note once an earlier recording
    /// joined it.
    @discardableResult
    public func arrange(_ conversations: [Conversation], include: (Conversation) -> Bool, transcripts: [String: Transcript],
                        people: People, state: inout FolderState) throws -> (placements: [String: Placement], summary: Summary) {
        var summary = Summary()
        var placements: [String: Placement] = [:]
        for conversation in conversations {
            placements[conversation.id] = try place(conversation, include: include(conversation), transcripts: transcripts,
                                                    people: people, state: &state, summary: &summary)
        }
        try sweep(conversations, keeping: Set(placements.values.map(\.path)), transcripts: transcripts,
                  state: &state, summary: &summary)
        return (placements, summary)
    }

    /// Moves aside the app's notes that no conversation is using.
    public func sweep(_ conversations: [Conversation], keeping: Set<String>, transcripts: [String: Transcript],
                      state: inout FolderState, summary: inout Summary) throws {
        var candidates: [String: (Data) -> Bool] = [:]
        for conversation in conversations {
            for part in conversation.parts {
                let check = legacyCheck(for: [part], transcripts: transcripts)
                let path = RecordingLayout.notePath(for: part.file)
                candidates[path] = check
                candidates[RecordingLayout.heldPath(path)] = check
            }
        }
        for path in state.notes.keys where candidates[path] == nil { candidates[path] = { _ in false } }
        for (path, legacy) in candidates where !keeping.contains(path) {
            switch ours(path, state: state, legacy: legacy) {
            case .some(true): try supersede(path, state: &state, summary: &summary)
            case nil: state.notes[path] = nil
            case .some(false): break
            }
        }
    }

    private func supersede(_ relative: String, state: inout FolderState, summary: inout Summary) throws {
        let trimmed = relative.hasPrefix(".omi-import/held/") ? String(relative.dropFirst(".omi-import/held/".count)) : relative
        let to = Quarantine.free(layout.supersededFolder.appendingPathComponent(trimmed))
        try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: url(relative), to: to)
        state.notes[relative] = nil
        summary.superseded += 1
        let directory = url(relative).deletingLastPathComponent()
        // A day folder with nothing in it is gone from Engelbart too; one
        // with audio stays.
        if directory.path.hasPrefix(layout.heldFolder.path) { Quarantine.removeIfEmpty(directory) }
    }

    /// Moves a cloud note between its day's folder and `held/`. The cloud
    /// copy writes only to the shown path, and only over its own text, so a
    /// held note is never brought back by it.
    @discardableResult
    public func placeCloudNote(_ item: CloudState.Item, include: Bool, summary: inout Summary) throws -> Placement {
        let shown = item.file, held = RecordingLayout.heldPath(item.file)
        let isShown = manager.fileExists(atPath: url(shown).path), isHeld = manager.fileExists(atPath: url(held).path)
        if include {
            guard isHeld, !isShown else { return isShown ? .shown(shown) : .held(held) }
            try manager.moveItem(at: url(held), to: url(shown))
            summary.moved += 1
            Quarantine.removeIfEmpty(url(held).deletingLastPathComponent())
            return .shown(shown)
        }
        guard isShown else { return .held(held) }
        guard let text = try? String(contentsOf: url(shown), encoding: .utf8), CloudSync.digest(text) == item.digest else {
            summary.edited += 1
            return .edited(shown)
        }
        guard !isHeld else { return .edited(shown) }
        try manager.createDirectory(at: url(held).deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: url(shown), to: url(held))
        summary.moved += 1
        return .held(held)
    }
}
