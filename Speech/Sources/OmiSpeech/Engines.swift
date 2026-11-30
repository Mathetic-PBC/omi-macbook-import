@preconcurrency import CoreML
import FluidAudio
import Foundation

// The only file that talks to FluidAudio. Everything it returns is one of
// the plain types in Types.swift.

/// Lets FluidAudio read from any `SampleSource`.
private struct FluidSource: AudioSampleSource {
    let base: any SampleSource
    var sampleCount: Int { base.sampleCount }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        try base.copySamples(into: destination, offset: offset, count: count)
    }
}

extension SpeechPipeline.ComputeUnits {
    var coreML: MLComputeUnits {
        switch self {
        case .cpuOnly: return .cpuOnly
        case .cpuAndGPU: return .cpuAndGPU
        case .cpuAndNeuralEngine: return .cpuAndNeuralEngine
        case .all: return .all
        }
    }
}

extension SpeechPipeline.RecognitionModel {
    var version: AsrModelVersion {
        switch self {
        case .parakeetV2: return .v2
        case .parakeetV3: return .v3
        case .parakeetUltra: return .ultra
        case .parakeetRedux: return .redux
        case .phonon2: return .phonon2
        case .phonon25: return .phonon25
        case .bark3: return .bark3
        case .bark3Clean: return .bark3Clean
        case .parakeet110m: return .tdtCtc110m
        }
    }

    /// The folder FluidAudio keeps this model in, under the models directory.
    var folderName: String {
        let repo: Repo
        switch self {
        case .parakeetV2: repo = .parakeetV2
        case .parakeetV3: repo = .parakeetV3
        case .parakeetUltra: repo = .parakeetUltra
        case .parakeetRedux: repo = .parakeetRedux
        case .phonon2: repo = .phonon2
        case .phonon25: repo = .phonon25
        case .bark3: repo = .bark3
        case .bark3Clean: repo = .bark3Clean
        case .parakeet110m: repo = .parakeetTdtCtc110m
        }
        return repo.folderName
    }
}

enum FluidSetup {
    /// Keeps transcript text out of the system log: FluidAudio logs decoded
    /// text at debug level. Also turns downloads off when asked.
    static func apply(offline: Bool) {
        AppLogger.minimumLevel = .warning
        if offline { ModelHub.offlineMode = true }
    }

    static func modelsRoot(_ custom: URL?) -> URL {
        custom ?? MLModelConfigurationUtils.defaultModelsDirectory()
    }
}

/// Speech recognition: Parakeet through FluidAudio's `AsrManager`.
final class Recognizer {
    private var manager: AsrManager?
    private var decoderLayers = 2

    init(configuration: SpeechPipeline.Configuration) async throws {
        let model = configuration.recognitionModel
        let directory = FluidSetup.modelsRoot(configuration.modelsDirectory)
            .appendingPathComponent(model.folderName, isDirectory: true)
        var mlConfiguration: MLModelConfiguration?
        if let units = configuration.recognitionComputeUnits {
            mlConfiguration = MLModelConfigurationUtils.defaultConfiguration(computeUnits: units.coreML)
        }
        let models = try await AsrModels.downloadAndLoad(
            to: directory,
            configuration: mlConfiguration,
            version: model.version,
            encoderComputeUnits: configuration.recognitionEncoderComputeUnits?.coreML)
        // The decoder's blank token and the encoder's width differ between
        // model versions (the 110M model has its own); say so, as
        // FluidAudio's own command-line tool does.
        let version = model.version
        let asr = AsrManager(
            config: ASRConfig(
                tdtConfig: TdtConfig(blankId: version.blankId),
                encoderHiddenSize: version.encoderHiddenSize,
                parallelChunkConcurrency: configuration.recognitionConcurrency),
            models: models)
        decoderLayers = await asr.decoderLayerCount
        manager = asr
        // "en", "en-US" and "en_GB" all mean English.
        language = configuration.language
            .flatMap { $0.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first }
            .flatMap { Language(rawValue: String($0)) }
        vocabularyLeastScore = Float(configuration.vocabularyLeastScore)
        let terms = configuration.vocabulary.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !terms.isEmpty {
            // Custom words: a second, small model (Parakeet CTC 110M, about
            // 100 MB) listens for them, and a word of the transcript is
            // replaced only where the custom word fits the sound better,
            // and well enough (`vocabularyLeastScore`).
            // The thresholds favour leaving a correctly heard word alone
            // over catching every custom word (FluidAudio #967).
            let ctc = try await CtcModels.load(
                from: FluidSetup.modelsRoot(configuration.modelsDirectory)
                    .appendingPathComponent(CtcModelVariant.ctc110m.repo.folderName, isDirectory: true))
            vocabulary = try await VocabularyBoostingSession(
                vocabulary: CustomVocabularyContext(terms: terms.map { CustomVocabularyTerm(text: $0) }),
                ctcModels: ctc,
                thresholds: .init(cbw: Float(configuration.vocabularyBoost), minSimilarity: Float(configuration.vocabularySimilarity)))
        }
    }

    private var language: Language?
    private var vocabulary: VocabularyBoostingSession?
    private var vocabularyLeastScore: Float = 0

    /// Words of `samples` (16 kHz mono), with `offset` seconds added to their times.
    func transcribe(_ samples: [Float], offset: Double) async throws -> [Word] {
        guard let manager else { return [] }
        // Under 0.3 s there is nothing the model will take.
        guard samples.count >= ASRConstants.minimumRequiredSamples(forSampleRate: 16_000) else { return [] }
        var state = TdtDecoderState.make(decoderLayers: decoderLayers)
        let result = try await manager.transcribe(samples, decoderState: &state, language: language)
        let tokens = result.tokenTimings ?? []
        var words = Self.words(from: tokens, offset: offset)
        if let vocabulary, !tokens.isEmpty,
           let rescored = await vocabulary.rescore(text: result.text, tokenTimings: tokens, audioSamples: samples),
           rescored.wasModified {
            let changes = rescored.replacements.compactMap { change -> (Range<Int>, String)? in
                guard change.shouldReplace, let range = change.tokenRange, let text = change.replacementWord,
                      (change.replacementScore ?? -.infinity) >= vocabularyLeastScore else { return nil }
                return (range, text)
            }
            words = Self.respell(words, tokens: tokens, changes: changes)
            replacedWords += changes.count
        }
        return words
    }

    /// Custom words put in so far, for measuring.
    private(set) var replacedWords = 0

    /// Lets go of the models so their memory can be reused.
    func unload() async {
        await manager?.cleanup()
        manager = nil
    }

    /// Joins sub-word pieces into words. A piece that starts with the
    /// word-boundary mark (or a space) opens a new word.
    static func words(from tokens: [TokenTiming], offset: Double) -> [Word] {
        wordsWithTokens(from: tokens, offset: offset).map(\.word)
    }

    /// The words, each with the range of `tokens` it was made from.
    static func wordsWithTokens(from tokens: [TokenTiming], offset: Double) -> [(word: Word, tokens: Range<Int>)] {
        var words: [(word: Word, tokens: Range<Int>)] = []
        var first = 0
        var last = 0
        var text = ""
        var start = 0.0
        var end = 0.0
        var confidence: Float = 1

        func flush() {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            words.append((Word(text: trimmed, start: start + offset, end: end + offset, confidence: confidence), first..<(last + 1)))
        }
        for (index, token) in tokens.enumerated() {
            let piece = token.token
            if piece.isEmpty || piece == "<blank>" || piece == "<pad>" || piece == "<unk>" { continue }
            if isWordBoundary(piece) || text.isEmpty {
                flush()
                text = stripWordBoundaryPrefix(piece)
                start = token.startTime
                confidence = token.confidence
                first = index
            } else {
                text += piece
                confidence = min(confidence, token.confidence)
            }
            end = token.endTime
            last = index
        }
        flush()
        return words
    }

    /// The words with custom ones put in: each change replaces the words
    /// made from its token range by one word, keeping the punctuation that
    /// ended the last of them.
    static func respell(_ words: [Word], tokens: [TokenTiming], changes: [(tokens: Range<Int>, text: String)]) -> [Word] {
        guard !changes.isEmpty else { return words }
        let spans = wordsWithTokens(from: tokens, offset: 0).map(\.tokens)
        guard spans.count == words.count else { return words }
        var result = words
        // From the end, so earlier indices stay valid.
        let ordered = changes.sorted { $0.tokens.lowerBound > $1.tokens.lowerBound }
        var used = IndexSet()
        for change in ordered {
            let hit = spans.indices.filter { spans[$0].overlaps(change.tokens) }
            guard let firstWord = hit.first, let lastWord = hit.last, !used.contains(integersIn: firstWord...lastWord) else { continue }
            used.insert(integersIn: firstWord...lastWord)
            var text = change.text
            if let mark = result[lastWord].text.last, ".,?!;:".contains(mark), text.last.map({ !".,?!;:".contains($0) }) ?? true {
                text.append(mark)
            }
            let merged = Word(
                text: text, start: result[firstWord].start, end: result[lastWord].end,
                confidence: result[firstWord...lastWord].map(\.confidence).min() ?? 1)
            result.replaceSubrange(firstWord...lastWord, with: [merged])
        }
        return result
    }
}

/// Who spoke when, plus one voice embedding per speaker: FluidAudio's
/// offline pipeline (pyannote community-1 segmentation, WeSpeaker
/// embeddings, VBx clustering).
final class Diarizer {
    private var manager: OfflineDiarizerManager?

    init(configuration: SpeechPipeline.Configuration) async throws {
        var config = OfflineDiarizerConfig.default
        config.segmentation.batchSize = configuration.diarizerBatchSize
        config.embedding.batchSize = configuration.diarizerBatchSize
        config.segmentation.stepRatio = configuration.diarizerStepRatio
        config.clustering.threshold = configuration.clusteringThreshold
        config.clustering.numSpeakers = configuration.speakerCount
        config.clustering.minSpeakers = configuration.minimumSpeakers
        config.clustering.maxSpeakers = configuration.maximumSpeakers
        config.postProcessing.exclusiveSegments = configuration.exclusiveTurns
        let diarizer = OfflineDiarizerManager(config: config)
        var mlConfiguration: MLModelConfiguration?
        if let units = configuration.diarizerComputeUnits {
            let made = MLModelConfiguration()
            made.computeUnits = units.coreML
            mlConfiguration = made
        }
        try await diarizer.prepareModels(
            directory: FluidSetup.modelsRoot(configuration.modelsDirectory), configuration: mlConfiguration)
        manager = diarizer
    }

    struct Output {
        var turns: [SpeakerTurn]
        var speakers: [RecordingSpeaker]
    }

    /// Diarizes `source` from start to end. Speakers are numbered in the
    /// order they first speak.
    func diarize(_ source: any SampleSource, progress: (@Sendable (Double) -> Void)? = nil) async throws -> Output {
        guard let manager else { return Output(turns: [], speakers: []) }
        let result: DiarizationResult
        do {
            result = try await manager.process(
                audioSource: FluidSource(base: source), audioLoadingSeconds: 0,
                progressCallback: { done, total in progress?(Double(done) / Double(max(1, total))) })
        } catch OfflineDiarizationError.noSpeechDetected {
            return Output(turns: [], speakers: [])
        }
        let segments = result.segments.sorted { $0.startTimeSeconds < $1.startTimeSeconds }
        var indexOf: [String: Int] = [:]
        var turns: [SpeakerTurn] = []
        var seconds: [Double] = []
        for segment in segments {
            let index: Int
            if let known = indexOf[segment.speakerId] {
                index = known
            } else {
                index = indexOf.count
                indexOf[segment.speakerId] = index
                seconds.append(0)
            }
            let start = Double(segment.startTimeSeconds)
            let end = Double(segment.endTimeSeconds)
            turns.append(SpeakerTurn(speaker: index, start: start, end: end))
            seconds[index] += max(0, end - start)
        }
        var speakers = (0..<indexOf.count).map {
            RecordingSpeaker(index: $0, speechSeconds: seconds[$0], embedding: [])
        }
        for (identifier, embedding) in result.speakerDatabase ?? [:] {
            guard let index = indexOf[identifier] else { continue }
            speakers[index].embedding = Voiceprint.normalized(embedding)
        }
        return Output(turns: turns, speakers: speakers)
    }

    /// One embedding per span of `source`, each scaled to unit length:
    /// the voice of known stretches, with no segmentation or clustering.
    func embed(_ source: any SampleSource, spans: [Range<Double>]) async throws -> [[Float]] {
        guard let manager, !spans.isEmpty else { return [] }
        let raw = try await manager.embedSpans(audioSource: FluidSource(base: source), spans: spans)
        return raw.map(Voiceprint.normalized)
    }

    func unload() {
        manager = nil
    }
}
