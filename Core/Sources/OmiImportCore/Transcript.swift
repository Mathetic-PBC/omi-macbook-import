import CryptoKit
import Foundation

// MARK: - How the app uses this file
//
// Transcribing (the speech helper, then the app):
//
//     let result: SpeechResult = …            // from the helper, with SpeechOptions
//     let transcript = Transcript(result, audio: file, recordedAt: recording.start, people: &people)
//
//   Voices are matched to the people known so far. They teach the people
//   (enrol someone new, or change what a voice is remembered as) only when
//   `people.learns(recordedAt:media:)`: the recording began on or after
//   `people.learnFrom`, and it is not likely TV, film or video
//   (`transcript.media`). Before that date, or from a television, voices are
//   matched to known people and nothing else.
//
// "Who's this?" (the Mac's list of voices to name):
//
//     people.unnamed(in: transcripts)          // [Unnamed], the wearer first, then most heard
//     unnamed.sample                           // a stretch to play: file (a key of transcripts), start, end
//     let touched = people.name(unnamed, "Mara", in: &transcripts)
//
//   An `Unnamed` is either a person the app enrolled on its own ("Voice 3")
//   or a group of unknown voices from different recordings that sound alike,
//   heard for `People.leastToAsk` seconds or more in all, only from
//   recordings that may teach. Naming one names all of it, then every other
//   recording is matched again, so other recordings of that voice get the
//   name at once. Write the notes of the files in `touched`. Naming the
//   first one while `unnamed.wearer` is true makes that person the wearer,
//   whose short loud voices are then recognised too.
//
//   After any other change to `people` (a merge, a rename, a person
//   forgotten), `people.rematch(&transcripts)` relabels voices that were
//   guessed; voices set by hand (`confirmed`) are never changed.
//
// Setting or moving the date voices are learned from:
//
//     people.learnFrom = date
//     let touched = people.relearn(&transcripts)
//
//   Makes every print again from what may teach under the new date (and
//   voices set by hand), forgets nameless people learned only from before
//   it or from films, and matches every guess again.
//
// Custom words: set `SpeechQueue.options` (`SpeechOptions.words(from:)`
// for a typed list); every recording after that is transcribed with them.
// The first time, about 100 MB more of model is fetched. Words already
// transcribed: `transcript.respell("methodic", as: "Mathetic")` on each.

/// What the speech helper is asked for, besides the audio.
public struct SpeechOptions: Codable, Equatable, Sendable {
    /// Words the recogniser should prefer when it hears something like
    /// them: names, terms, as typed.
    public var vocabulary: [String]
    /// A language code ("en", "de", "ru", …); nil leaves it to the model.
    /// Parakeet v3 can only be held to an alphabet (Latin, Cyrillic or
    /// Greek), not to one language: see docs/speech.md.
    public var language: String?

    public init(vocabulary: [String] = [], language: String? = nil) {
        self.vocabulary = vocabulary
        self.language = language
    }

    /// The words of a comma-separated list as typed: trimmed, without
    /// empty entries or repeats (ignoring case). New lines count as commas.
    public static func words(from text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}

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
    /// When the recording began, if known.
    public var recordedAt: Date?
    /// The sound is most likely a television, film or video rather than
    /// people in the room: its voices teach nobody anything, and none of
    /// them is put to the user to name.
    public var media: Bool = false
    /// The distinct voices heard in this recording.
    public var voices: [Voice]
    public var lines: [Line]
    /// The SHA-256 of the note as the app last wrote it. A note that no
    /// longer matches was edited by a person and is left alone.
    public var noteDigest: String?
    /// The model the voices' prints came from.
    public var voiceModel: String?

    /// A stretch of the recording, in seconds from its start.
    public struct Span: Codable, Equatable, Hashable, Sendable {
        public var start: Double
        public var end: Double
        public init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }
        public var seconds: Double { end - start }
    }

    public struct Voice: Codable, Equatable {
        /// Who it is: a `Person.id`, or empty for a voice too brief or too
        /// uncertain to tell.
        public var person: String
        /// How long this voice spoke for.
        public var seconds: Double
        /// What the voice sounds like, as the speech model measures it.
        public var print: [Float]?
        /// Set by hand, so a later guess never replaces it.
        public var confirmed: Bool
        /// A stretch where this voice, and only it, is speaking: what to
        /// play when asking who it is.
        public var sample: Span?
        /// Sounds like the person wearing the pendant: much louder than
        /// anyone else, because the pendant is on their chest.
        public var wearer: Bool

        public init(person: String, seconds: Double, print: [Float]? = nil, confirmed: Bool = false,
                    sample: Span? = nil, wearer: Bool = false) {
            self.person = person
            self.seconds = seconds
            self.print = print
            self.confirmed = confirmed
            self.sample = sample
            self.wearer = wearer
        }

        enum CodingKeys: String, CodingKey { case person, seconds, print, confirmed, sample, wearer }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            person = try values.decode(String.self, forKey: .person)
            seconds = try values.decode(Double.self, forKey: .seconds)
            print = try values.decodeIfPresent([Float].self, forKey: .print)
            confirmed = try values.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
            sample = try values.decodeIfPresent(Span.self, forKey: .sample)
            wearer = try values.decodeIfPresent(Bool.self, forKey: .wearer) ?? false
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

    enum CodingKeys: String, CodingKey {
        case version, audio, engine, madeAt, recordedAt, media, voices, lines, noteDigest, voiceModel
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        audio = try values.decode(String.self, forKey: .audio)
        engine = try values.decode(String.self, forKey: .engine)
        madeAt = try values.decode(Date.self, forKey: .madeAt)
        recordedAt = try values.decodeIfPresent(Date.self, forKey: .recordedAt)
        media = try values.decodeIfPresent(Bool.self, forKey: .media) ?? false
        voices = try values.decode([Voice].self, forKey: .voices)
        lines = try values.decode([Line].self, forKey: .lines)
        noteDigest = try values.decodeIfPresent(String.self, forKey: .noteDigest)
        voiceModel = try values.decodeIfPresent(String.self, forKey: .voiceModel)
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

    /// When a recording began, from its file name ("2026-11-21/2026-11-21
    /// 10-45-32.opus", local time), for transcripts made without being told.
    public static func start(ofAudio audio: String, timeZone: TimeZone = .current) -> Date? {
        let name = (audio as NSString).lastPathComponent
        guard name.count >= 19 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.date(from: String(name.prefix(19)))
    }

    /// Writes `word` as `spelling` wherever it was transcribed (whole
    /// words, ignoring case, keeping the punctuation around them). For a
    /// custom word added after the fact. Gives how many were changed.
    @discardableResult
    public mutating func respell(_ word: String, as spelling: String) -> Int {
        let target = word.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty, target != spelling else { return 0 }
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: target) + "(?![\\p{L}\\p{N}])"
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return 0 }
        let template = NSRegularExpression.escapedTemplate(for: spelling)
        var count = 0
        for index in lines.indices {
            let text = lines[index].text
            let range = NSRange(text.startIndex..., in: text)
            let found = expression.numberOfMatches(in: text, range: range)
            guard found > 0 else { continue }
            lines[index].text = expression.stringByReplacingMatches(in: text, range: range, withTemplate: template)
            count += found
        }
        return count
    }
}

/// What the speech model found in a recording, before anyone is named.
public struct SpeechResult: Codable, Equatable {
    public struct Voice: Codable, Equatable {
        public var print: [Float]
        public var seconds: Double
        /// Where this voice alone is speaking, for playing it back.
        public var sample: Transcript.Span?
        /// Sounds like the pendant's wearer (see `Transcript.Voice.wearer`).
        public var wearer: Bool

        public init(print: [Float], seconds: Double, sample: Transcript.Span? = nil, wearer: Bool = false) {
            self.print = print
            self.seconds = seconds
            self.sample = sample
            self.wearer = wearer
        }

        enum CodingKeys: String, CodingKey { case print, seconds, sample, wearer }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            print = try values.decode([Float].self, forKey: .print)
            seconds = try values.decode(Double.self, forKey: .seconds)
            sample = try values.decodeIfPresent(Transcript.Span.self, forKey: .sample)
            wearer = try values.decodeIfPresent(Bool.self, forKey: .wearer) ?? false
        }
    }

    public var engine: String
    /// The model the prints come from. Prints from different models can't
    /// be compared, so a person's print is only matched against its own.
    public var voiceModel: String?
    public var voices: [Voice]
    public var lines: [Transcript.Line]
    /// Most likely a television, film or video (see `Transcript.media`).
    public var media: Bool

    public init(engine: String, voiceModel: String? = nil, voices: [Voice], lines: [Transcript.Line], media: Bool = false) {
        self.engine = engine
        self.voiceModel = voiceModel
        self.voices = voices
        self.lines = lines
        self.media = media
    }

    enum CodingKeys: String, CodingKey { case engine, voiceModel, voices, lines, media }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        engine = try values.decode(String.self, forKey: .engine)
        voiceModel = try values.decodeIfPresent(String.self, forKey: .voiceModel)
        voices = try values.decode([Voice].self, forKey: .voices)
        lines = try values.decode([Transcript.Line].self, forKey: .lines)
        media = try values.decodeIfPresent(Bool.self, forKey: .media) ?? false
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
    /// Recordings that began before this teach nobody anything: their
    /// voices are matched to people already known, and never enrol anyone
    /// or change what a voice is remembered as. Nil: every recording does.
    public var learnFrom: Date?
    /// Who wears the pendant, once known: the person a voice flagged as the
    /// wearer was named as.
    public var wearer: String?

    // The numbers below were measured on far-field meeting audio put through
    // the pendant's codec, and checked on the pendant's own recordings, with
    // FluidAudio's speaker embeddings; docs/speech.md has the distributions.
    // Distances are cosine distances: 0 the same direction, 1 unrelated.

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
    /// Unknown voices are put to the user to name once this much of them
    /// has been heard, over all recordings.
    public static var leastToAsk: Double = 10
    /// Unknown voices of different recordings are taken for one voice, to
    /// ask about once, when every two of them are at most this far apart.
    public static var groupVoices: Float = 0.30
    /// At most this many unknown voices, the longest, are grouped at once.
    public static var mostToGroup = 600
    /// Speech beyond this adds nothing more to a print's weight, so a print
    /// can still follow a voice, or a microphone, that changes.
    static let mostWeight: Double = 600

    public init() {}

    enum CodingKeys: String, CodingKey { case version, persons, nextNumber, learnFrom, wearer }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decodeIfPresent(Int.self, forKey: .version) ?? 1
        persons = try values.decodeIfPresent([Person].self, forKey: .persons) ?? []
        nextNumber = try values.decodeIfPresent(Int.self, forKey: .nextNumber) ?? persons.count + 1
        learnFrom = try values.decodeIfPresent(Date.self, forKey: .learnFrom)
        wearer = try values.decodeIfPresent(String.self, forKey: .wearer)
    }

    public subscript(id: String) -> Person? { persons.first { $0.id == id } }

    public func label(_ id: String) -> String { self[id]?.label ?? "Unknown" }

    /// Whether a recording that began at `recordedAt` may teach anyone
    /// anything: not before `learnFrom`, and never from a television.
    public func learns(recordedAt: Date?, media: Bool) -> Bool {
        guard !media else { return false }
        guard let learnFrom else { return true }
        guard let recordedAt else { return false }
        return recordedAt >= learnFrom
    }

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
    /// say. With `learn` false nobody is enrolled and no print changes.
    ///
    /// A voice can only be the person it is nearest to. When two voices of
    /// one recording are nearest the same person, the nearer takes the name;
    /// the other shares it only if it is `sureVoice` close (one person the
    /// model split in two) and is otherwise someone else.
    ///
    /// A voice flagged as the wearer's, when the wearer is known, is the
    /// wearer at `sameVoice` however briefly it spoke (from `leastToMatch`):
    /// the pendant is on their chest, so a loud voice is theirs far more
    /// often than not.
    public mutating func identify(_ voices: [SpeechResult.Voice], model: String? = nil, learn: Bool = true,
                                  now: Date = Date()) -> [String] {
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
            let voice = voices[guess.voice]
            let seconds = voice.seconds
            guard seconds >= Self.leastToMatch else { settled.insert(guess.voice); continue }
            let long = seconds >= Self.leastToEnroll
            let theWearer = voice.wearer && guess.person == wearer
            let enough = seconds >= Self.leastToTrust || theWearer ? Self.sameVoice : Self.sureVoice
            guard guess.distance <= enough else { continue }
            if let next = guess.next, next - guess.distance < Self.clearBy {
                // Between two people: no name is better than a likely one.
                settled.insert(guess.voice)
                continue
            }
            if taken.contains(guess.person) {
                guard guess.distance <= Self.sureVoice else { continue }
            } else {
                taken.insert(guess.person)
                if learn, long, guess.distance <= Self.sureVoice {
                    strengthen(guess.person, with: voice.print, seconds: seconds)
                }
            }
            result[guess.voice] = guess.person
            settled.insert(guess.voice)
        }
        guard learn else { return result }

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
    public mutating func identify(_ print: [Float], seconds: Double, model: String? = nil, learn: Bool = true,
                                  now: Date = Date()) -> String {
        identify([SpeechResult.Voice(print: print, seconds: seconds)], model: model, learn: learn, now: now)[0]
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

    /// The person called `name`, ignoring case.
    public func named(_ name: String) -> Person? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return persons.first { $0.name?.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Folds one person into another: their speech counts as the other's.
    public mutating func merge(_ id: String, into other: String) {
        guard id != other, let from = self[id], self[other] != nil else { return }
        strengthen(other, with: from.print, seconds: from.seconds)
        persons.removeAll { $0.id == id }
        if wearer == id { wearer = other }
    }

    public mutating func remove(_ id: String) {
        persons.removeAll { $0.id == id }
        if wearer == id { wearer = nil }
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

// MARK: - Voices to name

/// A voice nobody has named: someone the app enrolled on its own
/// ("Voice 3"), or unknown voices of several recordings that sound alike.
public struct Unnamed: Equatable, Identifiable {
    public struct Member: Equatable, Hashable {
        /// The recording, as keyed in the transcripts.
        public var file: String
        /// Which of its voices.
        public var voice: Int
        public init(file: String, voice: Int) {
            self.file = file
            self.voice = voice
        }
    }

    /// A stretch to play.
    public struct Sample: Equatable {
        public var file: String
        public var start: Double
        public var end: Double
    }

    /// The nameless person's id, or "voices:" and its first member, which
    /// stays the same while the group does.
    public var id: String
    /// Set when this is a nameless person the app enrolled.
    public var person: String?
    public var members: [Member]
    /// Speech heard, over all members.
    public var seconds: Double
    /// Recordings it was heard in.
    public var recordings: Int
    /// The members' prints averaged, weighted by how long each spoke.
    public var print: [Float]
    /// Where to hear it: the member's longest stretch alone, at most 10 s.
    public var sample: Sample?
    /// Most of its speech sounded like the pendant's wearer.
    public var wearer: Bool
}

extension People {
    /// Voices to ask about: nameless people, and groups of unknown voices
    /// heard for `least` seconds or more. The wearer's voice comes first,
    /// then the most heard. Only recordings that may teach count: none from
    /// before `learnFrom`, none that are likely TV or film.
    public func unnamed(in transcripts: [String: Transcript], least: Double = People.leastToAsk) -> [Unnamed] {
        var result: [Unnamed] = []
        // Members of each nameless person, and unknown voices to group.
        var byPerson: [String: [Unnamed.Member]] = [:]
        var loose: [(member: Unnamed.Member, voice: Transcript.Voice, model: String?)] = []
        for (file, transcript) in transcripts.sorted(by: { $0.key < $1.key })
        where learns(recordedAt: transcript.recordedAt ?? Transcript.start(ofAudio: transcript.audio), media: transcript.media) {
            for (index, voice) in transcript.voices.enumerated() {
                let member = Unnamed.Member(file: file, voice: index)
                if voice.person.isEmpty {
                    if let print = voice.print, !print.isEmpty, voice.seconds >= Self.leastToMatch {
                        loose.append((member, voice, transcript.voiceModel))
                    }
                } else if let person = self[voice.person], person.name == nil {
                    byPerson[person.id, default: []].append(member)
                }
            }
        }
        // Loud voices count as the wearer's only until the wearer is
        // known: after that the wearer's own are matched to them, and the
        // loud ones left are someone close by, or two voices taken for one.
        func describe(_ members: [Unnamed.Member]) -> (seconds: Double, recordings: Int, sample: Unnamed.Sample?, wearer: Bool) {
            var seconds = 0.0, wearerSeconds = 0.0
            var best: (Double, Unnamed.Sample)?
            for member in members {
                guard let voice = transcripts[member.file]?.voices[member.voice] else { continue }
                seconds += voice.seconds
                if voice.wearer { wearerSeconds += voice.seconds }
                if let span = voice.sample, span.seconds > (best?.0 ?? 0) {
                    best = (span.seconds, Unnamed.Sample(file: member.file, start: span.start, end: min(span.end, span.start + 10)))
                }
            }
            return (seconds, Set(members.map(\.file)).count, best?.1, wearerSeconds > seconds / 2)
        }
        for person in persons where person.name == nil {
            let members = byPerson[person.id] ?? []
            let about = describe(members)
            result.append(Unnamed(id: person.id, person: person.id, members: members, seconds: max(about.seconds, person.seconds),
                                  recordings: about.recordings, print: person.print, sample: about.sample, wearer: about.wearer && wearer == nil))
        }

        // Unknown voices, grouped so that every two in a group are close
        // (complete linkage): one person, asked about once. The longest
        // `mostToGroup` are grouped; the rest wait until some are named.
        if loose.count > Self.mostToGroup {
            loose = Array(loose.sorted { $0.voice.seconds > $1.voice.seconds }.prefix(Self.mostToGroup))
        }
        let count = loose.count
        let prints = loose.map { Self.unit($0.voice.print ?? []) }
        // Distances between groups; a merged group is as far from another
        // as its farthest member.
        var apart = [Float](repeating: 2, count: count * count)
        for i in 0..<count {
            for j in (i + 1)..<max(i + 1, count) where loose[i].model == loose[j].model && prints[i].count == prints[j].count {
                let distance = Self.distance(prints[i], prints[j])
                apart[i * count + j] = distance
                apart[j * count + i] = distance
            }
        }
        var groups: [[Int]?] = (0..<count).map { [$0] }
        while true {
            var best: (Int, Int, Float)?
            for i in 0..<count where groups[i] != nil {
                for j in (i + 1)..<max(i + 1, count) where groups[j] != nil {
                    let distance = apart[i * count + j]
                    if distance <= Self.groupVoices, distance < (best?.2 ?? .infinity) { best = (i, j, distance) }
                }
            }
            guard let (i, j, _) = best else { break }
            groups[i]! += groups[j]!
            groups[j] = nil
            for k in 0..<count where groups[k] != nil && k != i {
                let distance = max(apart[i * count + k], apart[j * count + k])
                apart[i * count + k] = distance
                apart[k * count + i] = distance
            }
        }
        for group in groups.compactMap({ $0 }) {
            let members = group.map { loose[$0].member }
            let about = describe(members)
            guard about.seconds >= least else { continue }
            var sum = [Float](repeating: 0, count: loose[group[0]].voice.print?.count ?? 0)
            for index in group {
                let print = Self.unit(loose[index].voice.print ?? [])
                guard print.count == sum.count else { continue }
                let weight = Float(min(loose[index].voice.seconds, Self.mostWeight))
                for k in sum.indices { sum[k] += print[k] * weight }
            }
            result.append(Unnamed(id: "voices:\(members[0].file)#\(members[0].voice)", person: nil, members: members,
                                  seconds: about.seconds, recordings: about.recordings, print: Self.unit(sum),
                                  sample: about.sample, wearer: about.wearer && wearer == nil))
        }
        return result.sorted { $0.wearer != $1.wearer ? $0.wearer : $0.seconds > $1.seconds }
    }

    /// Names a voice from `unnamed(in:)`. A name someone already has means
    /// that person. Its voices are marked as set by hand, and every
    /// recording is matched again, so the voice is recognised wherever else
    /// it was heard. Gives the recordings whose labels changed.
    @discardableResult
    public mutating func name(_ unnamed: Unnamed, _ name: String, in transcripts: inout [String: Transcript]) -> Set<String> {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [] }
        var touched = Set<String>()
        let id: String
        if let person = unnamed.person, self[person] != nil {
            id = self.name(person, name)
            if id != person {
                for file in Array(transcripts.keys) where transcripts[file]?.replace(person: person, with: id) == true {
                    touched.insert(file)
                }
            }
        } else if let known = named(name) {
            id = known.id
            strengthen(id, with: unnamed.print, seconds: unnamed.seconds)
        } else {
            let model = unnamed.members.first.flatMap { transcripts[$0.file]?.voiceModel }
            id = enroll(unnamed.print, seconds: unnamed.seconds, name: name, model: model)
        }
        for member in unnamed.members {
            guard var transcript = transcripts[member.file], transcript.voices.indices.contains(member.voice) else { continue }
            transcript.voices[member.voice].person = id
            transcript.voices[member.voice].confirmed = true
            transcripts[member.file] = transcript
            touched.insert(member.file)
        }
        if unnamed.wearer, wearer == nil { wearer = id }
        return touched.union(rematch(&transcripts))
    }

    /// Applies the rules as they are now to everything heard so far, for
    /// after `learnFrom` is set or moved. Every print is made again from the
    /// voices set by hand and the long voices (`leastToEnroll`) of
    /// recordings that may teach; a nameless person heard only where
    /// nothing may be learned is forgotten; then every guess is matched
    /// again. A named person with nothing to learn from keeps their print.
    /// Gives the recordings whose labels changed.
    @discardableResult
    public mutating func relearn(_ transcripts: inout [String: Transcript]) -> Set<String> {
        var sums: [String: (print: [Float], seconds: Double)] = [:]
        for transcript in transcripts.values {
            let teaches = learns(recordedAt: transcript.recordedAt ?? Transcript.start(ofAudio: transcript.audio),
                                 media: transcript.media)
            for voice in transcript.voices where !voice.person.isEmpty {
                guard let print = voice.print, !print.isEmpty,
                      voice.confirmed || (teaches && voice.seconds >= Self.leastToEnroll) else { continue }
                let unit = Self.unit(print)
                let weight = Float(min(voice.seconds, Self.mostWeight))
                var sum = sums[voice.person] ?? ([Float](repeating: 0, count: unit.count), 0)
                guard sum.print.count == unit.count else { continue }
                for k in unit.indices { sum.print[k] += unit[k] * weight }
                sum.seconds += voice.seconds
                sums[voice.person] = sum
            }
        }
        var touched = Set<String>()
        for person in persons {
            if let sum = sums[person.id], sum.seconds > 0 {
                guard let index = persons.firstIndex(where: { $0.id == person.id }) else { continue }
                persons[index].print = Self.unit(sum.print)
                persons[index].seconds = min(sum.seconds, Self.mostWeight)
            } else if person.name == nil {
                remove(person.id)
                for file in Array(transcripts.keys) where transcripts[file]?.replace(person: person.id, with: "") == true {
                    touched.insert(file)
                }
            }
        }
        return touched.union(rematch(&transcripts))
    }

    /// Matches every voice that was guessed (not set by hand) again, with
    /// the people as they are now, teaching nobody anything. Call after
    /// naming, merging or forgetting someone. Gives the recordings whose
    /// labels changed.
    @discardableResult
    public mutating func rematch(_ transcripts: inout [String: Transcript]) -> Set<String> {
        var touched = Set<String>()
        for file in Array(transcripts.keys) {
            guard var transcript = transcripts[file] else { continue }
            let voices = transcript.voices.map {
                SpeechResult.Voice(print: $0.print ?? [], seconds: $0.seconds, sample: $0.sample, wearer: $0.wearer)
            }
            let fresh = identify(voices, model: transcript.voiceModel, learn: false)
            // Voices set by hand keep their person, and that person is
            // theirs: a guess may not take it.
            let held = Set(transcript.voices.filter(\.confirmed).map(\.person))
            var changed = false
            for index in transcript.voices.indices where !transcript.voices[index].confirmed {
                let now = transcript.voices[index].person
                var next = fresh[index]
                if held.contains(next) { next = "" }
                // A person the app enrolled from this very voice is kept
                // even when the stricter rematch would not name it.
                if next.isEmpty, self[now] != nil, transcript.voices[index].seconds >= Self.leastToEnroll { next = now }
                if next != now {
                    transcript.voices[index].person = next
                    changed = true
                }
            }
            if changed {
                transcripts[file] = transcript
                touched.insert(file)
            }
        }
        return touched
    }
}

extension Transcript {
    /// A transcript from what the speech model found, with each voice
    /// matched to someone known or, when the recording may teach
    /// (`People.learns`), enrolled as someone new. `recordedAt` defaults to
    /// the time in the audio's file name.
    public init(_ result: SpeechResult, audio: String, recordedAt: Date? = nil, people: inout People, now: Date = Date()) {
        let began = recordedAt ?? Transcript.start(ofAudio: audio)
        let learn = people.learns(recordedAt: began, media: result.media)
        let who = people.identify(result.voices, model: result.voiceModel, learn: learn, now: now)
        let voices = zip(result.voices, who).map { voice, person in
            Voice(person: person, seconds: voice.seconds, print: voice.print.isEmpty ? nil : voice.print,
                  sample: voice.sample, wearer: voice.wearer)
        }
        self.init(audio: audio, engine: result.engine, madeAt: now, voices: voices, lines: result.lines)
        voiceModel = result.voiceModel
        self.recordedAt = began
        media = result.media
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
        if voices[index].wearer, people.wearer == nil { people.wearer = person }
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
