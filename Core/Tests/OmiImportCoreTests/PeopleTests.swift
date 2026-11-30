import XCTest
@testable import OmiImportCore

/// Voices matched to people, and the notes that carry their names.
final class PeopleTests: XCTestCase {
    var folder: URL!
    var layout: RecordingLayout!
    let start = Date(timeIntervalSince1970: 1_795_000_000) // 2026-11-18 11:06:40 UTC

    // Three voices pointing three ways, and one near the first.
    let mara: [Float] = [1, 0, 0, 0]
    let maraAgain: [Float] = [0.97, 0.2, 0.05, 0]
    let dana: [Float] = [0, 1, 0, 0]
    let stranger: [Float] = [0, 0, 1, 0]

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("omi-people-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        layout = RecordingLayout(folder: folder, timeZone: TimeZone(identifier: "UTC")!)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func result(_ voices: [([Float], Double)], lines: [(Int, Double, String)]) -> SpeechResult {
        SpeechResult(engine: "test engine",
                     voices: voices.map { SpeechResult.Voice(print: $0.0, seconds: $0.1) },
                     lines: lines.map { Transcript.Line(voice: $0.0, start: $0.1, end: $0.1 + 2, text: $0.2) })
    }

    func testAVoiceHeardAgainIsTheSamePerson() {
        var people = People()
        let first = people.identify(mara, seconds: 30)
        XCTAssertEqual(people.label(first), "Voice 1")
        // Twenty seconds is enough to be recognised by, not to learn from.
        XCTAssertEqual(people.identify(maraAgain, seconds: 20), first)
        XCTAssertEqual(people[first]!.seconds, 30)
        XCTAssertEqual(people.identify(maraAgain, seconds: 45), first)
        let second = people.identify(dana, seconds: 30)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(people.label(second), "Voice 2")
        XCTAssertEqual(people.persons.count, 2)
        // The print moved towards what was heard, and is still length one.
        let print = people[first]!.print
        XCTAssertGreaterThan(print[1], 0)
        XCTAssertEqual(print.reduce(0) { $0 + $1 * $1 }, 1, accuracy: 0.0001)
        XCTAssertEqual(people[first]!.seconds, 75)
    }

    func testAFewWordsFromAStrangerEnrolNobody() {
        var people = People()
        _ = people.identify(mara, seconds: 30)
        XCTAssertEqual(people.identify(stranger, seconds: 2), "")
        XCTAssertEqual(people.label(""), "Unknown")
        XCTAssertEqual(people.persons.count, 1)
        // A sentence from someone known is still theirs; a word or two is
        // too little to say.
        XCTAssertEqual(people.identify(maraAgain, seconds: 5), people.persons[0].id)
        XCTAssertEqual(people.identify(maraAgain, seconds: 2), "")
        XCTAssertEqual(people.persons[0].seconds, 30, "a short match teaches the print nothing")
    }

    func testVoicesOfOneRecordingAreSettledTogether() {
        var people = People()
        let me = people.enroll(mara, seconds: 60, name: "Mara")
        func voices(_ prints: [[Float]]) -> [SpeechResult.Voice] { prints.map { .init(print: $0, seconds: 30) } }

        // Two voices nearest the same person: the nearer is them; one that
        // is merely nearest, and not close, is somebody else.
        let far: [Float] = [0.65, 0.76, 0, 0]
        XCTAssertGreaterThan(People.distance(mara, far), People.sureVoice)
        XCTAssertLessThan(People.distance(mara, far), People.sameVoice)
        var who = people.identify(voices([far, maraAgain]))
        XCTAssertEqual(who[1], me)
        XCTAssertNotEqual(who[0], me)
        XCTAssertEqual(people.label(who[0]), "Voice 2")

        // The model split one person in two: both halves are them.
        who = people.identify(voices([maraAgain, [0.98, 0.1, 0.1, 0]]))
        XCTAssertEqual(who, [me, me])

        // Two new voices that sound alike are one new person.
        let before = people.persons.count
        who = people.identify(voices([[0, 0, 0.1, 1], [0, 0, 0.2, 1]]))
        XCTAssertEqual(who[0], who[1])
        XCTAssertEqual(people.persons.count, before + 1)
    }

    func testBetweenTwoPeopleIsNobody() {
        var people = People()
        _ = people.enroll([1, 0.2, 0, 0], seconds: 60, name: "Ann")
        _ = people.enroll([1, -0.2, 0, 0], seconds: 60, name: "Bea")
        // As close to one as to the other: no name rather than a likely one,
        // and nobody new is made of it.
        XCTAssertEqual(people.identify(mara, seconds: 30), "")
        XCTAssertEqual(people.persons.count, 2)
    }

    func testPrintsFromAnotherModelAreNotCompared() {
        var people = People()
        let old = people.enroll(mara, seconds: 60, name: "Mara", model: "model one")
        let new = people.identify(mara, seconds: 30, model: "model two")
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(people.identify(maraAgain, seconds: 30, model: "model one"), old)
    }

    func testNamingWithANameSomeoneHasMakesThemOne() {
        var people = People()
        let a = people.identify(mara, seconds: 30)
        let b = people.identify(dana, seconds: 30)
        XCTAssertEqual(people.name(a, " Mara "), a)
        XCTAssertEqual(people.label(a), "Mara")
        XCTAssertEqual(people.name(b, "mara"), a)
        XCTAssertEqual(people.persons.count, 1)
        XCTAssertEqual(people[a]!.seconds, 60)
    }

    func testNamingAVoiceInOneRecordingNamesItEverywhere() throws {
        var people = People()
        var monday = Transcript(result([(mara, 40), (dana, 30)], lines: [(0, 0, "Morning."), (1, 3, "Hi.")]),
                                audio: "2026-11-18/a.opus", people: &people, now: start)
        var tuesday = Transcript(result([(maraAgain, 25)], lines: [(0, 0, "Note to self.")]),
                                 audio: "2026-11-19/b.opus", people: &people, now: start)
        XCTAssertEqual(monday.voices[0].person, tuesday.voices[0].person, "the same voice on both days")
        let voice1 = monday.voices[0].person

        // "Mara" already exists from another device, say.
        let me = people.enroll(mara, seconds: 10, name: "Mara")
        let merged = monday.assign(voice: 0, to: me, people: &people)
        XCTAssertEqual(merged?.from, voice1)
        XCTAssertEqual(merged?.into, me)
        XCTAssertNil(people[voice1])
        XCTAssertTrue(tuesday.replace(person: voice1, with: me))
        XCTAssertEqual(people.label(tuesday.voices[0].person), "Mara")
        XCTAssertTrue(monday.voices[0].confirmed)

        // Correcting a named guess changes this recording only.
        let danaID = monday.voices[1].person
        people.name(danaID, "Dana")
        XCTAssertNil(tuesday.assign(voice: 0, to: danaID, people: &people))
        XCTAssertNotNil(people[me], "Mara is still a person")
        XCTAssertEqual(people.label(tuesday.voices[0].person), "Dana")
    }

    func testTheNoteSaysWhoSaidWhatAndWhen() throws {
        var people = People()
        let recording = Recording(file: "2026-11-18/2026-11-18 11-06-40.opus", start: start, seconds: 95, bytes: 1000,
                                  device: "Omi", firmware: "3.0.24", importedAt: start.addingTimeInterval(3600))
        var transcript = Transcript(result([(mara, 40), (dana, 30), (stranger, 1)],
                                           lines: [(0, 0, "Where did we land on the study design?"), (1, 14.2, "Two arms, sixty people."),
                                                   (2, 70, "Excuse me.")]),
                                    audio: recording.file, people: &people, now: start.addingTimeInterval(4000))
        people.name(transcript.voices[0].person, "Mara")

        let note = layout.note(for: recording, transcript: transcript, people: people)
        XCTAssertEqual(note, """
        # Omi · Wednesday 18 November 2026, 11:06

        - Started: 2026-11-18 11:06:40 +00:00
        - Length: 1 min 35 s
        - Speakers: Mara, Voice 2
        - Audio: [2026-11-18 11-06-40.opus](2026-11-18%2011-06-40.opus)
        - Pendant: Omi, firmware 3.0.24
        - Imported: 2026-11-18 12:06
        - Transcribed: 2026-11-18 12:13, on this Mac, by test engine

        ## Transcript

        **Mara** (11:06:40) Where did we land on the study design?

        **Voice 2** (11:06:54) Two arms, sixty people.

        **Unknown** (11:07:50) Excuse me.

        """)

        // Written over the plain note from import, then over itself…
        try layout.write(note: layout.note(for: recording), for: recording, previous: nil)
        transcript.noteDigest = try layout.write(note: note, for: recording, previous: nil)
        XCTAssertNotNil(transcript.noteDigest)
        people.name(transcript.voices[1].person, "Dana")
        let renamed = layout.note(for: recording, transcript: transcript, people: people)
        transcript.noteDigest = try layout.write(note: renamed, for: recording, previous: transcript.noteDigest)
        XCTAssertTrue(try String(contentsOf: layout.noteURL(for: recording.file), encoding: .utf8).contains("**Dana** (11:06:54)"))

        // …but never over what a person wrote in it.
        try Data((renamed + "\nMy own thoughts.\n").utf8).write(to: layout.noteURL(for: recording.file))
        XCTAssertNil(try layout.write(note: note, for: recording, previous: transcript.noteDigest))
        XCTAssertTrue(try String(contentsOf: layout.noteURL(for: recording.file), encoding: .utf8).contains("My own thoughts."))

        // The transcript and the people survive being saved.
        let url = layout.transcriptURL(for: recording.file)
        XCTAssertEqual(url.path, folder.appendingPathComponent(".omi-import/transcripts/2026-11-18/2026-11-18 11-06-40.json").path)
        try transcript.save(to: url)
        try people.save(to: layout.peopleURL)
        XCTAssertEqual(Transcript.load(from: url)?.lines, transcript.lines)
        XCTAssertEqual(People.load(from: layout.peopleURL).persons.map(\.name), people.persons.map(\.name))
    }

    // MARK: - What may teach, and what is put to the user to name

    func testRecordingsBeforeTheStartDateAndFilmsTeachNobody() {
        var people = People()
        let me = people.enroll(mara, seconds: 60, name: "Mara")
        people.learnFrom = start
        let before = start.addingTimeInterval(-3600)
        // Before the date: a known voice is still recognised, nobody new
        // is enrolled, and no print moves.
        let old = Transcript(result([(maraAgain, 40), (dana, 40)], lines: [(0, 0, "a"), (1, 3, "b")]),
                             audio: "x/old.opus", recordedAt: before, people: &people)
        XCTAssertEqual(old.voices.map(\.person), [me, ""])
        XCTAssertEqual(people.persons.count, 1)
        XCTAssertEqual(people[me]!.seconds, 60)
        XCTAssertEqual(people[me]!.print, mara)

        // A film after the date teaches nothing either, and says so.
        var film = result([(dana, 200)], lines: [(0, 0, "c")])
        film.media = true
        let watched = Transcript(film, audio: "x/film.opus", recordedAt: start.addingTimeInterval(60), people: &people)
        XCTAssertTrue(watched.media)
        XCTAssertEqual(watched.voices.map(\.person), [""])
        XCTAssertEqual(people.persons.count, 1)

        // From the date on, as before.
        let new = Transcript(result([(maraAgain, 40), (dana, 40)], lines: [(0, 0, "a"), (1, 3, "b")]),
                             audio: "x/new.opus", recordedAt: start, people: &people)
        XCTAssertEqual(new.voices[0].person, me)
        XCTAssertEqual(people.persons.count, 2)
        XCTAssertEqual(people[me]!.seconds, 100)
        XCTAssertEqual(new.recordedAt, start)
    }

    func testTheTimeARecordingBeganComesFromItsFileName() {
        let utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(Transcript.start(ofAudio: "2026-11-18/2026-11-18 11-06-40.opus", timeZone: utc), start)
        XCTAssertEqual(Transcript.start(ofAudio: "2026-11-18/2026-11-18 11-06-40 2.opus", timeZone: utc), start)
        XCTAssertNil(Transcript.start(ofAudio: "x/a.opus"))
        // With a date to learn from and no time for the recording, it teaches nothing.
        var people = People()
        people.learnFrom = start
        XCTAssertFalse(people.learns(recordedAt: nil, media: false))
        XCTAssertTrue(People().learns(recordedAt: nil, media: false))
        XCTAssertFalse(People().learns(recordedAt: start, media: true))
    }

    func testOldTranscriptsAndPeopleStillLoad() throws {
        let transcript = #"{"audio":"a.opus","engine":"e","lines":[{"end":2,"start":0,"text":"Hi.","voice":0}],"madeAt":"2026-11-18T11:06:40Z","version":1,"voices":[{"confirmed":false,"person":"","seconds":4}]}"#
        let loaded = try Coding.decoder.decode(Transcript.self, from: Data(transcript.utf8))
        XCTAssertFalse(loaded.media)
        XCTAssertNil(loaded.recordedAt)
        XCTAssertNil(loaded.voices[0].sample)
        XCTAssertFalse(loaded.voices[0].wearer)
        let people = #"{"nextNumber":2,"persons":[],"version":1}"#
        XCTAssertNil(try Coding.decoder.decode(People.self, from: Data(people.utf8)).learnFrom)
    }

    /// Short voices of the same stranger in three recordings: none is
    /// enough to enrol anyone, together they are put to the user once, and
    /// naming them names a fourth recording too.
    func testUnknownVoicesAcrossRecordingsAreAskedAboutOnce() {
        var people = People()
        let me = people.enroll(mara, seconds: 60, name: "Mara")
        var transcripts: [String: Transcript] = [:]
        let near: [[Float]] = [[0.1, 0.98, 0.1, 0], [0.05, 1, 0.12, 0], [0.12, 0.97, 0.05, 0]]
        for (day, print) in near.enumerated() {
            var made = result([(mara, 40), (print, 6)], lines: [(0, 0, "a"), (1, 3, "b")])
            made.voices[1].sample = Transcript.Span(start: 3, end: 3 + Double(day + 2))
            transcripts["d\(day).opus"] = Transcript(made, audio: "d\(day).opus", people: &people)
        }
        XCTAssertEqual(people.persons.count, 1, "six seconds enrols nobody")
        XCTAssertTrue(transcripts.values.allSatisfy { $0.voices[1].person.isEmpty })
        // A film is never asked about.
        var film = result([(stranger, 300)], lines: [(0, 0, "c")])
        film.media = true
        transcripts["film.opus"] = Transcript(film, audio: "film.opus", people: &people)

        let asked = people.unnamed(in: transcripts)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked[0].members.count, 3)
        XCTAssertEqual(asked[0].seconds, 18)
        XCTAssertEqual(asked[0].recordings, 3)
        XCTAssertEqual(asked[0].sample, Unnamed.Sample(file: "d2.opus", start: 3, end: 7), "the longest stretch")
        XCTAssertNil(asked[0].person)
        XCTAssertTrue(people.unnamed(in: transcripts, least: 30).isEmpty, "not heard enough to ask about")

        // A fourth recording of the same voice, transcribed before she was named.
        transcripts["d3.opus"] = Transcript(result([(dana, 12)], lines: [(0, 0, "d")]), audio: "d3.opus", people: &people)
        XCTAssertEqual(transcripts["d3.opus"]!.voices[0].person, "")

        let touched = people.name(asked[0], "Dana", in: &transcripts)
        let dana = people.named("Dana")!.id
        XCTAssertEqual(touched, ["d0.opus", "d1.opus", "d2.opus", "d3.opus"])
        XCTAssertEqual(transcripts["d3.opus"]!.voices[0].person, dana, "recognised at once elsewhere")
        XCTAssertFalse(transcripts["d3.opus"]!.voices[0].confirmed, "a guess, not set by hand")
        XCTAssertTrue(transcripts["d1.opus"]!.voices[1].confirmed)
        XCTAssertEqual(transcripts["d1.opus"]!.voices[0].person, me)
        XCTAssertTrue(people.unnamed(in: transcripts).isEmpty)
    }

    func testAVoiceTheAppEnrolledIsAskedAboutAndNamedEverywhere() {
        var people = People()
        var transcripts: [String: Transcript] = [:]
        transcripts["a.opus"] = Transcript(result([(mara, 40)], lines: [(0, 0, "a")]), audio: "a.opus", people: &people)
        transcripts["b.opus"] = Transcript(result([(maraAgain, 35)], lines: [(0, 0, "b")]), audio: "b.opus", people: &people)
        let asked = people.unnamed(in: transcripts)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked[0].person, people.persons[0].id)
        XCTAssertEqual(asked[0].recordings, 2)
        // Named with a name somebody already has: they are one person.
        let other = people.enroll(dana, seconds: 20, name: "Mara")
        people.name(asked[0], "mara", in: &transcripts)
        XCTAssertEqual(people.persons.map(\.id), [other])
        XCTAssertEqual(transcripts["a.opus"]!.voices[0].person, other)
        XCTAssertEqual(transcripts["b.opus"]!.voices[0].person, other)
    }

    func testTheWearerIsKnownFromAFewLoudWords() {
        var people = People()
        let me = people.enroll(mara, seconds: 120, name: "Mara")
        let short = SpeechResult.Voice(print: [0.65, 0.76, 0, 0], seconds: 5)  // 0.35 away: between sure and same
        XCTAssertGreaterThan(People.distance(mara, short.print), People.sureVoice)
        XCTAssertLessThan(People.distance(mara, short.print), People.sameVoice)
        XCTAssertEqual(people.identify([short], learn: false), [""], "five seconds is too little for anyone else")
        var loud = short
        loud.wearer = true
        XCTAssertEqual(people.identify([loud], learn: false), [""], "nobody is known to wear it yet")
        // Naming a loud voice makes its person the wearer.
        var transcript = Transcript(SpeechResult(engine: "e", voices: [loud], lines: []), audio: "a.opus", people: &people)
        _ = transcript.assign(voice: 0, to: me, people: &people)
        XCTAssertEqual(people.wearer, me)
        let between: [Float] = [0.62, 0.78, 0, 0]  // about 0.38 away
        XCTAssertEqual(people.identify([.init(print: between, seconds: 5, wearer: true)], learn: false), [me])
        XCTAssertEqual(people.identify([.init(print: between, seconds: 5)], learn: false), [""])
        XCTAssertEqual(people.identify([.init(print: between, seconds: 2, wearer: true)], learn: false), [""], "too short for anything")
    }

    /// Learned from everything, then told to learn only from a date on:
    /// what came only from before is forgotten, the rest is learned again.
    func testMovingTheDateLearnsAgainFromWhatMayTeach() {
        var people = People()
        var transcripts: [String: Transcript] = [:]
        let before = start.addingTimeInterval(-86_400), after = start.addingTimeInterval(3600)
        transcripts["old.opus"] = Transcript(result([(mara, 60), (stranger, 200)], lines: [(0, 0, "a"), (1, 3, "b")]),
                                             audio: "old.opus", recordedAt: before, people: &people)
        XCTAssertEqual(people.persons.count, 2, "both enrolled while everything taught")
        let maraID = transcripts["old.opus"]!.voices[0].person
        people.name(maraID, "Mara")
        let tilted: [Float] = [0.9, 0, 0, 0.44]
        transcripts["new.opus"] = Transcript(result([(tilted, 40)], lines: [(0, 0, "c")]),
                                             audio: "new.opus", recordedAt: after, people: &people)
        XCTAssertEqual(transcripts["new.opus"]!.voices[0].person, maraID)

        people.learnFrom = start
        let touched = people.relearn(&transcripts)
        XCTAssertEqual(people.persons.map(\.id), [maraID], "the stranger was only ever heard before the date")
        XCTAssertEqual(transcripts["old.opus"]!.voices[1].person, "")
        XCTAssertTrue(touched.contains("old.opus"))
        // Mara is now remembered from the recording after the date alone.
        XCTAssertLessThan(People.distance(people[maraID]!.print, tilted), 0.001)
        XCTAssertEqual(people[maraID]!.seconds, 40)
        XCTAssertEqual(transcripts["old.opus"]!.voices[0].person, maraID, "still recognised before the date")
    }

    func testCustomWordsAndRespelling() {
        XCTAssertEqual(SpeechOptions.words(from: " Engelbart, mathetic ,,Hamming\nengelbart "), ["Engelbart", "mathetic", "Hamming"])
        var transcript = Transcript(audio: "a.opus", engine: "e", voices: [], lines: [
            .init(voice: 0, start: 0, end: 1, text: "My methodic essay, methodic. Not unmethodic."),
            .init(voice: 0, start: 1, end: 2, text: "Methodic!"),
        ])
        XCTAssertEqual(transcript.respell("methodic", as: "Mathetic"), 3)
        XCTAssertEqual(transcript.lines.map(\.text), ["My Mathetic essay, Mathetic. Not unmethodic.", "Mathetic!"])
        XCTAssertEqual(transcript.respell("x$1", as: "$0"), 0)
    }

    func testARecordingWithNoSpeechSaysSo() {
        let recording = Recording(file: "2026-11-18/x.opus", start: start, seconds: 12, bytes: 10, device: "Omi", importedAt: start)
        let transcript = Transcript(audio: recording.file, engine: "test engine", madeAt: start, voices: [], lines: [])
        XCTAssertTrue(layout.note(for: recording, transcript: transcript).hasSuffix("## Transcript\n\nNo speech found.\n"))
    }
}
