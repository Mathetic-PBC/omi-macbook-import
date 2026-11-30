import XCTest
@testable import OmiImportCore

/// Learning voices again from a date: names kept, the rest found again.
final class RelearnTests: XCTestCase {
    let mara: [Float] = [1, 0, 0, 0]
    let dana: [Float] = [0, 1, 0, 0]
    let actor: [Float] = [0, 0, 1, 0]
    let before = Date(timeIntervalSince1970: 1_795_000_000)
    let since = Date(timeIntervalSince1970: 1_795_100_000)
    let after = Date(timeIntervalSince1970: 1_795_200_000)

    func transcript(_ file: String, _ voices: [([Float], Double)], people: inout People) -> Transcript {
        Transcript(SpeechResult(engine: "test", voices: voices.map { .init(print: $0.0, seconds: $0.1) },
                                lines: voices.indices.map { .init(voice: $0, start: Double($0), end: Double($0) + 1, text: "x") }),
                   audio: file, people: &people)
    }

    func testMatchingNeverEnrolsOrLearns() {
        var people = People()
        let id = people.enroll(mara, seconds: 60, name: "Mara")
        let print = people[id]!.print
        XCTAssertEqual(people.match([.init(print: [0.98, 0.15, 0, 0], seconds: 90), .init(print: actor, seconds: 90)], model: nil), [id, ""])
        XCTAssertEqual(people.persons.count, 1)
        XCTAssertEqual(people[id]!.print, print)
    }

    func testRelearnKeepsNamesAndForgetsWhatTheFilmTaught() {
        var people = People()
        // A film before the date enrolled a voice and pulled Mara's print.
        var film = transcript("film", [(actor, 600)], people: &people)
        let maraID = people.enroll(mara, seconds: 40, name: "Mara")
        var named = transcript("talk", [(mara, 40), (dana, 45)], people: &people)
        named.voices[0].person = maraID
        named.voices[0].confirmed = true
        film.voices[0].person = people.persons.first { $0.name == nil }?.id ?? ""
        people.strengthen(maraID, with: actor, seconds: 600)
        XCTAssertGreaterThan(People.distance(people[maraID]!.print, mara), 0.1)

        var transcripts = ["film": film, "talk": named]
        people.relearn(transcripts: &transcripts, starts: ["film": before, "talk": after], since: since)

        XCTAssertEqual(people[maraID]?.name, "Mara")
        XCTAssertLessThan(People.distance(people[maraID]!.print, mara), 0.001, "made again from the voice named by hand")
        XCTAssertEqual(transcripts["film"]?.voices[0].person, "", "before the date: matched only, nobody enrolled")
        XCTAssertEqual(transcripts["talk"]?.voices[0].person, maraID)
        XCTAssertTrue(transcripts["talk"]!.voices[0].confirmed)
        let dana = transcripts["talk"]!.voices[1].person
        XCTAssertFalse(dana.isEmpty, "after the date: someone new is learned")
        XCTAssertNil(people[dana]?.name)
        XCTAssertEqual(people.persons.count, 2)
    }
}
