import Foundation
import OmiImportCore
import OmiSpeech
import OpusAudio

/// The real speech engine: Parakeet for the words and FluidAudio's diarizer
/// for who spoke when, both on this Mac. Only ever runs in the helper.
struct FluidSpeech: SpeechEngine {
    let name = "Parakeet v3 with FluidAudio 0.18.5"

    /// The models are fetched from Hugging Face the first time, about
    /// 500 MB (100 MB more once there are custom words), and kept in
    /// Application Support/FluidAudio.
    func prepare(status: (String) -> Void) async throws {
        let models = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let have = (try? FileManager.default.contentsOfDirectory(atPath: models.path))?.isEmpty == false
        if !have { status("Getting the speech models, once") }
    }

    func transcribe(_ audio: URL, options: SpeechOptions) async throws -> SpeechResult {
        let file = try OpusFile(url: audio, sampleRate: 16_000)
        var configuration = SpeechPipeline.Configuration()
        configuration.vocabulary = options.vocabulary
        configuration.language = options.language
        let found = try await SpeechPipeline(configuration: configuration).transcribe(file)
        // The model numbers its speakers; the transcript counts its voices
        // from zero, with one more for words it gave to nobody.
        var voices = found.speakers.map {
            SpeechResult.Voice(print: $0.embedding, seconds: $0.speechSeconds,
                               sample: $0.sample.map { Transcript.Span(start: $0.lowerBound, end: $0.upperBound) },
                               wearer: $0.wearer)
        }
        var position = Dictionary(found.speakers.enumerated().map { ($0.element.index, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let lines = found.utterances.compactMap { utterance -> OmiImportCore.Transcript.Line? in
            let text = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            if position[utterance.speaker] == nil {
                position[utterance.speaker] = voices.count
                voices.append(.init(print: [], seconds: 0))
            }
            return .init(voice: position[utterance.speaker]!, start: utterance.start, end: utterance.end, text: text)
        }
        // A voice nobody heard a word from is no use to the transcript.
        let used = Set(lines.map(\.voice))
        let kept = voices.indices.filter { used.contains($0) }
        let renumber = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($0.element, $0.offset) })
        return SpeechResult(engine: name, voiceModel: SpeechPipeline.embeddingModel, voices: kept.map { voices[$0] },
                            lines: lines.map { .init(voice: renumber[$0.voice]!, start: $0.start, end: $0.end, text: $0.text) },
                            media: found.sound.media)
    }
}
