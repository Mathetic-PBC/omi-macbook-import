import Accelerate
import Foundation

/// A named voice the app has stored: the running average of that person's
/// embeddings from the recordings they were recognised in.
public struct Voiceprint: Sendable, Codable, Equatable {
    /// The app's identifier for the person.
    public var id: String
    /// Unit-length embedding, `SpeechPipeline.embeddingDimension` long.
    public var embedding: [Float]
    /// Seconds of speech averaged into it so far.
    public var speechSeconds: Double
    /// Recordings averaged into it so far.
    public var recordings: Int
    /// The model the embedding came from. Distances mean something only
    /// between embeddings of the same model, so a voiceprint from another
    /// model is never matched.
    public var model: String

    public init(
        id: String, embedding: [Float], speechSeconds: Double, recordings: Int = 1,
        model: String = SpeechPipeline.embeddingModel
    ) {
        self.id = id
        self.embedding = Voiceprint.normalized(embedding)
        self.speechSeconds = speechSeconds
        self.recordings = recordings
        self.model = model
    }

    /// A voiceprint from the first recording a person is named in.
    public init(id: String, speaker: RecordingSpeaker) {
        self.init(id: id, embedding: speaker.embedding, speechSeconds: speaker.speechSeconds)
    }

    /// `vector` scaled to length 1 (unchanged if it is all zeros).
    public static func normalized(_ vector: [Float]) -> [Float] {
        var sum: Float = 0
        vDSP_svesq(vector, 1, &sum, vDSP_Length(vector.count))
        guard sum > 0 else { return vector }
        var scale = 1 / sum.squareRoot()
        var result = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &scale, &result, 1, vDSP_Length(vector.count))
        return result
    }

    /// Cosine distance, 0 (same direction) to 2 (opposite). For two
    /// unit-length vectors this is 1 minus their dot product.
    public static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 2 }
        var dot: Float = 0
        var aa: Float = 0
        var bb: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        vDSP_svesq(a, 1, &aa, vDSP_Length(a.count))
        vDSP_svesq(b, 1, &bb, vDSP_Length(b.count))
        guard aa > 0, bb > 0 else { return 2 }
        return 1 - dot / (aa * bb).squareRoot()
    }
}

/// How one speaker of a recording compares with the stored voiceprints.
public struct VoiceMatch: Sendable, Codable, Equatable {
    /// Index of the speaker in the recording.
    public var speaker: Int
    /// The voiceprint this speaker is taken to be, or nil for a voice not
    /// known (or not known surely enough).
    public var voiceprintID: String?
    /// The closest voiceprint, accepted or not: what to offer as a guess.
    public var nearestID: String?
    /// Distance to the closest voiceprint.
    public var distance: Float
    /// Distance to the second closest voiceprint, when there is one.
    public var runnerUpDistance: Float?
    /// Sure enough to fold this recording's embedding into the voiceprint.
    public var updatesVoiceprint: Bool
    /// Another speaker of the same recording matched the same voiceprint
    /// more closely: most likely one person the diarizer split in two.
    public var sharesVoiceprint: Bool
}

/// Matches the speakers of a recording to stored voiceprints and keeps the
/// voiceprints up to date.
///
/// The defaults come from nine far-field meetings (14 people) put through
/// the pendant's codec. Between two recordings of 14 to 39 minutes the same
/// person was at most 0.23 apart (median 0.08) and two different people at
/// least 0.47 (median 0.88); through a different microphone the same
/// person stayed under 0.24. With only 10 to 20 s of someone's speech the
/// same person reached 0.36, and with under 5 s the distance says little
/// (median 0.52).
public struct VoiceprintMatcher: Sendable {
    /// A speaker is a stored voice when the cosine distance is at most this.
    public var acceptDistance: Float
    /// Matches at least this close are averaged into the voiceprint.
    public var updateDistance: Float
    /// The closest voiceprint must beat the second closest by this much.
    public var margin: Float
    /// Speakers with less speech than this are not named, only offered as
    /// a guess (`nearestID`): their embedding rests on too little audio.
    public var minimumSpeechSeconds: Double
    /// Speech needed before a recording may change a voiceprint. Also the
    /// amount below which a stored voiceprint counts as provisional: any
    /// accepted match with this much speech then updates it.
    public var minimumUpdateSpeechSeconds: Double
    /// Speech seconds beyond which a voiceprint stops gaining weight, so
    /// that it can still follow a voice (or a microphone) that changes.
    public var weightCapSeconds: Double

    public init(
        acceptDistance: Float = 0.40, updateDistance: Float = 0.30, margin: Float = 0.10,
        minimumSpeechSeconds: Double = 10, minimumUpdateSpeechSeconds: Double = 30,
        weightCapSeconds: Double = 600
    ) {
        self.acceptDistance = acceptDistance
        self.updateDistance = updateDistance
        self.margin = margin
        self.minimumSpeechSeconds = minimumSpeechSeconds
        self.minimumUpdateSpeechSeconds = minimumUpdateSpeechSeconds
        self.weightCapSeconds = weightCapSeconds
    }

    /// One match per speaker.
    ///
    /// A speaker can only be its closest voiceprint, never the second
    /// closest. When two speakers of one recording are closest to the same
    /// voiceprint, the closer one takes it; the other is named too only if
    /// it is within `updateDistance` (one person split in two), and is
    /// otherwise left unknown rather than handed to the next voiceprint.
    /// That last case is how a person who is not in the room gets named.
    public func match(_ speakers: [RecordingSpeaker], to voiceprints: [Voiceprint]) -> [VoiceMatch] {
        let prints = voiceprints.filter { $0.model == SpeechPipeline.embeddingModel }
        struct Candidate {
            var position: Int
            var print: Int
            var distance: Float
            var runnerUp: Float?
        }
        var candidates: [Candidate] = []
        for (position, speaker) in speakers.enumerated() where !speaker.embedding.isEmpty && !prints.isEmpty {
            let distances = prints.map { Voiceprint.distance(speaker.embedding, $0.embedding) }
            let order = distances.indices.sorted { distances[$0] < distances[$1] }
            candidates.append(
                Candidate(
                    position: position, print: order[0], distance: distances[order[0]],
                    runnerUp: order.count > 1 ? distances[order[1]] : nil))
        }

        var owner: [Int: Float] = [:]  // voiceprint -> distance of the speaker that holds it
        var accepted: [Int: Bool] = [:]  // speaker position -> shares the voiceprint
        for candidate in candidates.sorted(by: { $0.distance < $1.distance }) {
            guard candidate.distance <= acceptDistance else { continue }
            guard speakers[candidate.position].speechSeconds >= minimumSpeechSeconds else { continue }
            if let runnerUp = candidate.runnerUp, runnerUp - candidate.distance < margin { continue }
            if owner[candidate.print] != nil {
                guard candidate.distance <= updateDistance else { continue }
                accepted[candidate.position] = true
            } else {
                owner[candidate.print] = candidate.distance
                accepted[candidate.position] = false
            }
        }

        var byPosition: [Int: Candidate] = [:]
        for candidate in candidates { byPosition[candidate.position] = candidate }
        return speakers.enumerated().map { position, speaker in
            let candidate = byPosition[position]
            let shares = accepted[position]
            return VoiceMatch(
                speaker: speaker.index,
                voiceprintID: shares == nil ? nil : candidate.map { prints[$0.print].id },
                nearestID: candidate.map { prints[$0.print].id },
                distance: candidate?.distance ?? 2,
                runnerUpDistance: candidate?.runnerUp,
                updatesVoiceprint: shares == false && speaker.speechSeconds >= minimumUpdateSpeechSeconds
                    && candidate.map {
                        $0.distance <= updateDistance || prints[$0.print].speechSeconds < minimumUpdateSpeechSeconds
                    } == true,
                sharesVoiceprint: shares == true)
        }
    }

    /// The voiceprint after one more recording of the same person: the
    /// average of the old embedding and the new one, each weighted by the
    /// seconds of speech behind it, scaled back to unit length. The old
    /// one's weight stops growing at `weightCapSeconds`.
    public func updated(_ voiceprint: Voiceprint, with speaker: RecordingSpeaker) -> Voiceprint {
        guard speaker.embedding.count == voiceprint.embedding.count, speaker.speechSeconds > 0 else {
            return voiceprint
        }
        let oldWeight = Float(min(voiceprint.speechSeconds, weightCapSeconds))
        let newWeight = Float(min(speaker.speechSeconds, weightCapSeconds))
        var sum = [Float](repeating: 0, count: voiceprint.embedding.count)
        for index in sum.indices {
            sum[index] = oldWeight * voiceprint.embedding[index] + newWeight * speaker.embedding[index]
        }
        var result = voiceprint
        result.embedding = Voiceprint.normalized(sum)
        result.speechSeconds += speaker.speechSeconds
        result.recordings += 1
        return result
    }
}
