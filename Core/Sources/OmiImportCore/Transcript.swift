import CryptoKit
import Foundation

/// What was said in one recording, and by whom.
///
/// Kept beside the ledger as JSON, one file a recording. The note in the
/// import folder is written from it, and written again whenever a voice in
/// it is given a name, so the note always carries the names as they are now.
public struct Transcript: Codable, Equatable {
    public var version = 1
    /// The audio file, relative to the import folder.
    public var audio: String
    /// What transcribed it.
    public var engine: String
    public var madeAt: Date
    /// The distinct voices heard in this recording.
    public var voices: [Voice]
    public var lines: [Line]
    /// The SHA-256 of the note as the app last wrote it. A note that no
    /// longer matches was edited by a person and is left alone.
    public var noteDigest: String?
    /// The model the voices' prints came from.
    public var voiceModel: String?

    public struct Voice: Codable, Equatable {
        /// Who it is: a `Person.id`, or empty for a voice too brief to tell.
        public var person: String
        /// How long this voice spoke for.
        public var seconds: Double
        /// What the voice sounds like, as the speech model measures it.
        public var print: [Float]?
        /// Set by hand, so a later guess never replaces it.
        public var confirmed: Bool

        public init(person: String, seconds: Double, print: [Float]? = nil, confirmed: Bool = false) {
            self.person = person
            self.seconds = seconds
            self.print = print
            self.confirmed = confirmed
        }
    }

    public struct Line: Codable, Equatable {
        /// Which of `voices`.
        public var voice: Int
        /// Seconds from the start of the recording.
        public var start: Double
        public var end: Double
        public var text: String

        public init(voice: Int, start: Double, end: Double, text: String) {
            self.voice = voice
            self.start = start
            self.end = end
            self.text = text
        }
    }

    public init(audio: String, engine: String, madeAt: Date = Date(), voices: [Voice], lines: [Line]) {
        self.audio = audio
        self.engine = engine
        self.madeAt = madeAt
        self.voices = voices
        self.lines = lines
    }

    /// The people in it, most talkative first, each once.
    public var personIDs: [String] {
        var seconds: [String: Double] = [:]
        for voice in voices where !voice.person.isEmpty { seconds[voice.person, default: 0] += voice.seconds }
        return seconds.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key)
    }

    public static func load(from url: URL) -> Transcript? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Coding.decoder.decode(Transcript.self, from: data)
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Coding.encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// What the speech model found in a recording, before anyone is named.
public struct SpeechResult: Codable, Equatable {
    public struct Voice: Codable, Equatable {
        public var print: [Float]
        public var seconds: Double

        public init(print: [Float], seconds: Double) {
            self.print = print
            self.seconds = seconds
        }
    }

    public var engine: String
    /// The model the prints come from. Prints from different models can't
    /// be compared, so a person's print is only matched against its own.
    public var voiceModel: String?
    public var voices: [Voice]
    public var lines: [Transcript.Line]

    public init(engine: String, voiceModel: String? = nil, voices: [Voice], lines: [Transcript.Line]) {
        self.engine = engine
        self.voiceModel = voiceModel
        self.voices = voices
        self.lines = lines
    }
}

/// Someone whose voice has been heard. Nameless until named: "Voice 3".
public struct Person: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String?
    /// What they are called until they have a name.
    public var number: Int
    /// What their voice sounds like: the mean of every voice counted as
    /// theirs, weighted by how long each spoke, scaled to length one.
    public var print: [Float]
    /// How much speech is behind `print`.
    public var seconds: Double
    public var addedAt: Date
    /// The model `print` came from.
    public var voiceModel: String?

    public var label: String { name ?? "Voice \(number)" }
}

/// Everyone heard so far, and the rule for telling a voice is one of them.
public struct People: Codable, Equatable {
    public var version = 1
    public var persons: [Person] = []
    public var nextNumber = 1

    // The numbers below were measured on far-field meeting audio put through
    // the pendant's codec, with FluidAudio's speaker embeddings; docs/speech.md
    // has the distributions. Distances are cosine distances: 0 the same
    // direction, 1 unrelated.

    /// A voice this close to a known person is that person. Across
    /// recordings the same person measured at most 0.34 apart and two
    /// different people at least 0.43, given a minute of speech each.
    public static var sameVoice: Float = 0.40
    /// A match has to be this close before it changes what the person's
    /// voice is remembered as, before a short voice is believed at all, and
    /// before two voices in one recording are taken for the same person.
    public static var sureVoice: Float = 0.30
    /// The nearest person has to be nearer than the next by this much.
    /// Otherwise the voice is left unknown rather than given a likely name.
    public static var clearBy: Float = 0.10
    /// A voice that spoke for less than this is not enrolled as someone
    /// new and teaches no print anything: people enrolled from less were
    /// missed a quarter of the time later.
    public static var leastToEnroll: Double = 30
    /// A voice that spoke for less than this is matched only when it is
    /// `sureVoice` close.
    public static var leastToTrust: Double = 10
    /// Under this, a voice is too short to say anything about.
    public static var leastToMatch: Double = 3
    /// Speech beyond this adds nothing more to a print's weight, so a print
    /// can still follow a voice, or a microphone, that changes.
    static let mostWeight: Double = 600

    public init() {}

    public subscript(id: String) -> Person? { persons.first { $0.id == id } }

    public func label(_ id: String) -> String { self[id]?.label ?? "Unknown" }

    /// Cosine distance: 0 the same direction, 1 unrelated.
    public static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 2 }
        var dot: Float = 0, aa: Float = 0, bb: Float = 0
        for index in a.indices {
            dot += a[index] * b[index]
            aa += a[index] * a[index]
            bb += b[index] * b[index]
        }
        guard aa > 0, bb > 0 else { return 2 }
        return 1 - dot / (aa.squareRoot() * bb.squareRoot())
    }

    public func nearest(to print: [Float]) -> (person: Person, distance: Float)? {
        persons.map { ($0, Self.distance($0.print, print)) }.min { $0.1 < $1.1 }
    }

    /// Who the voices of one new recording are, taken together. For each:
    /// someone known, someone new, or (empty) too brief or too uncertain to
    /// say.
    ///
    /// A voice can only be the person it is nearest to. When two voices of
    /// one recording are nearest the same person, the nearer takes the name;
    /// the other shares it only if it is `sureVoice` close (one person the
    /// model split in two) and is otherwise someone else.
    public mutating func identify(_ voices: [SpeechResult.Voice], model: String? = nil, now: Date = Date()) -> [String] {
        struct Guess {
            var voice: Int
            var person: String
            var distance: Float
            var next: Float?
        }
        let known = persons.filter { $0.voiceModel == model && !$0.print.isEmpty }
        var guesses: [Guess] = []
        for (index, voice) in voices.enumerated() where !voice.print.isEmpty && !known.isEmpty {
            let ranked = known.map { (id: $0.id, distance: Self.distance($0.print, voice.print)) }.sorted { $0.distance < $1.distance }
            guesses.append(Guess(voice: index, person: ranked[0].id, distance: ranked[0].distance,
                                 next: ranked.count > 1 ? ranked[1].distance : nil))
        }

        var result = [String](repeating: "", count: voices.count)
        var settled = Set<Int>()
        var taken = Set<String>()
        for guess in guesses.sorted(by: { $0.distance < $1.distance }) {
            let seconds = voices[guess.voice].seconds
            guard seconds >= Self.leastToMatch else { settled.insert(guess.voice); continue }
            let long = seconds >= Self.leastToEnroll
            guard guess.distance <= (seconds >= Self.leastToTrust ? Self.sameVoice : Self.sureVoice) else { continue }
            if let next = guess.next, next - guess.distance < Self.clearBy {
                // Between two people: no name is better than a likely one.
                settled.insert(guess.voice)
                continue
            }
            if taken.contains(guess.person) {
                guard guess.distance <= Self.sureVoice else { continue }
            } else {
                taken.insert(guess.person)
                if long, guess.distance <= Self.sureVoice {
                    strengthen(guess.person, with: voices[guess.voice].print, seconds: seconds)
                }
            }
            result[guess.voice] = guess.person
            settled.insert(guess.voice)
        }

        // Whoever is left and spoke long enough is someone new. Two of them
        // that sound alike are one new person, not two.
        var enrolled: [String] = []
        let rest = voices.indices.filter { !settled.contains($0) && !voices[$0].print.isEmpty && voices[$0].seconds >= Self.leastToEnroll }
        for index in rest.sorted(by: { voices[$0].seconds > voices[$1].seconds }) {
            if let same = enrolled.first(where: { Self.distance(self[$0]?.print ?? [], voices[index].print) <= Self.sureVoice }) {
                strengthen(same, with: voices[index].print, seconds: voices[index].seconds)
                result[index] = same
            } else {
                let id = enroll(voices[index].print, seconds: voices[index].seconds, model: model, now: now)
                enrolled.append(id)
                result[index] = id
            }
        }
        return result
    }

    /// Who one voice is, by itself.
    public mutating func identify(_ print: [Float], seconds: Double, model: String? = nil, now: Date = Date()) -> String {
        identify([SpeechResult.Voice(print: print, seconds: seconds)], model: model, now: now)[0]
    }

    @discardableResult
    public mutating func enroll(_ print: [Float], seconds: Double, name: String? = nil, model: String? = nil,
                                now: Date = Date()) -> String {
        let person = Person(id: UUID().uuidString, name: name, number: nextNumber, print: Self.unit(print),
                            seconds: min(seconds, Self.mostWeight), addedAt: now, voiceModel: model)
        nextNumber += 1
        persons.append(person)
        return person.id
    }

    /// Counts more speech as this person's.
    public mutating func strengthen(_ id: String, with print: [Float], seconds: Double) {
        guard let index = persons.firstIndex(where: { $0.id == id }), persons[index].print.count == print.count else { return }
        let old = Float(persons[index].seconds), new = Float(min(seconds, Self.mostWeight))
        guard old + new > 0 else { return }
        let added = Self.unit(print)
        let mixed = zip(persons[index].print, added).map { ($0 * old + $1 * new) / (old + new) }
        persons[index].print = Self.unit(mixed)
        persons[index].seconds = min(Double(old + new), Self.mostWeight)
    }

    /// Gives a person a name. If someone already has that name, the two are
    /// one person: returns the id that is left, which every transcript that
    /// mentioned the other should now use.
    @discardableResult
    public mutating func name(_ id: String, _ name: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = persons.firstIndex(where: { $0.id == id }) else { return id }
        if let other = persons.first(where: { $0.id != id && $0.name?.caseInsensitiveCompare(name) == .orderedSame }) {
            merge(id, into: other.id)
            return other.id
        }
        persons[index].name = name
        return id
    }

    /// Folds one person into another: their speech counts as the other's.
    public mutating func merge(_ id: String, into other: String) {
        guard id != other, let from = self[id], self[other] != nil else { return }
        strengthen(other, with: from.print, seconds: from.seconds)
        persons.removeAll { $0.id == id }
    }

    public mutating func remove(_ id: String) {
        persons.removeAll { $0.id == id }
    }

    static func unit(_ vector: [Float]) -> [Float] {
        let length = vector.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? vector.map { $0 / length } : vector
    }

    public static func load(from url: URL) -> People {
        guard let data = try? Data(contentsOf: url) else { return People() }
        return (try? Coding.decoder.decode(People.self, from: data)) ?? People()
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Coding.compact.encode(self).write(to: url, options: .atomic)
    }
}

extension Transcript {
    /// A transcript from what the speech model found, with each voice
    /// matched to someone known or enrolled as someone new.
    public init(_ result: SpeechResult, audio: String, people: inout People, now: Date = Date()) {
        let who = people.identify(result.voices, model: result.voiceModel, now: now)
        let voices = zip(result.voices, who).map { voice, person in
            Voice(person: person, seconds: voice.seconds, print: voice.print.isEmpty ? nil : voice.print)
        }
        self.init(audio: audio, engine: result.engine, madeAt: now, voices: voices, lines: result.lines)
        voiceModel = result.voiceModel
    }

    /// Says by hand who a voice in this recording is. Their print learns
    /// from it. When the voice was someone nameless heard only by guess, the
    /// nameless person is folded into the named one everywhere; `merged`
    /// then says which id was replaced.
    public mutating func assign(voice index: Int, to person: String, people: inout People) -> (from: String, into: String)? {
        guard voices.indices.contains(index), people[person] != nil else { return nil }
        let before = voices[index].person
        voices[index].person = person
        voices[index].confirmed = true
        guard before != person else { return nil }
        if let old = people[before], old.name == nil {
            people.merge(before, into: person)
            return (before, person)
        }
        if let print = voices[index].print { people.strengthen(person, with: print, seconds: voices[index].seconds) }
        return nil
    }

    /// Uses `into` wherever this transcript says `from`. True when it did.
    public mutating func replace(person from: String, with into: String) -> Bool {
        var changed = false
        for index in voices.indices where voices[index].person == from {
            voices[index].person = into
            changed = true
        }
        return changed
    }
}

enum Coding {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    /// For files that are mostly numbers.
    static let compact: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

extension Data {
    var sha256: String { SHA256.hash(data: self).hex }
}
