import Foundation

extension People {
    /// Who a recording's voices are when it began before voices were being
    /// learned: someone already known, or nobody. No one is enrolled and no
    /// print changes.
    public func match(_ voices: [SpeechResult.Voice], model: String?) -> [String] {
        var copy = self
        let known = Set(persons.map(\.id))
        return copy.identify(voices, model: model).map { known.contains($0) ? $0 : "" }
    }

    /// Learns voices again from `since` on, for when what was learned before
    /// is wrong (a film heard as people, a voice put on the wrong person).
    ///
    /// Everyone named keeps their name; their print is made again from the
    /// voices given to them by hand, or kept as it is when there are none.
    /// Everyone unnamed is forgotten. Then every voice not given by hand is
    /// worked out again, oldest recording first: before `since` only matched
    /// to someone known, from `since` on learned from as new recordings are.
    ///
    /// `starts` gives each transcript's recording start, by audio file.
    public mutating func relearn(transcripts: inout [String: Transcript], starts: [String: Date], since: Date) {
        var fresh = People()
        fresh.nextNumber = nextNumber
        for person in persons where person.name != nil {
            var rebuilt = person
            let confirmed = transcripts.values.flatMap { transcript in
                transcript.voices.filter { $0.confirmed && $0.person == person.id && $0.print != nil
                    && (transcript.voiceModel == person.voiceModel) }
            }
            if !confirmed.isEmpty {
                let total = confirmed.reduce(0) { $0 + min($1.seconds, People.mostWeight) }
                var sum = [Float](repeating: 0, count: confirmed[0].print!.count)
                for voice in confirmed where voice.print!.count == sum.count {
                    let weight = Float(min(voice.seconds, People.mostWeight))
                    for (index, value) in People.unit(voice.print!).enumerated() { sum[index] += value * weight }
                }
                rebuilt.print = People.unit(sum)
                rebuilt.seconds = min(total, People.mostWeight)
            }
            fresh.persons.append(rebuilt)
        }
        let named = Set(fresh.persons.map(\.id))
        let order = transcripts.keys.sorted { (starts[$0] ?? .distantPast) < (starts[$1] ?? .distantPast) }
        for file in order {
            guard var transcript = transcripts[file] else { continue }
            let open = transcript.voices.indices.filter { !transcript.voices[$0].confirmed || !named.contains(transcript.voices[$0].person) }
            let voices = open.map { SpeechResult.Voice(print: transcript.voices[$0].print ?? [], seconds: transcript.voices[$0].seconds) }
            let learning = (starts[file] ?? .distantPast) >= since
            let who = learning ? fresh.identify(voices, model: transcript.voiceModel) : fresh.match(voices, model: transcript.voiceModel)
            for (index, person) in zip(open, who) {
                transcript.voices[index].person = person
                transcript.voices[index].confirmed = false
            }
            transcripts[file] = transcript
        }
        self = fresh
    }
}
