import Foundation
import OmiImportCore

// Stand-ins for what the speech agent adds tonight (BRIEF,
// "Interfaces between agents"). Same names and shapes as the brief, so the
// app builds against them now; this file is deleted at merge and the real
// ones take over. None of these does the real thing: options are not sent
// to the helper, `media` is always false, the wishes below don't travel and
// a firmware file isn't sent.

/// Speech: what the helper is asked to listen for.
struct SpeechOptions: Codable, Equatable, Sendable {
    var vocabulary: [String]
    var language: String?
    init(vocabulary: [String] = [], language: String? = nil) {
        self.vocabulary = vocabulary
        self.language = language
    }
}

private enum Stand {
    static var options = SpeechOptions()
    static var learnFrom: Date?
    #if DEBUG
    static var media: Set<String> = []
    #endif
}

extension SpeechQueue {
    var options: SpeechOptions {
        get { Stand.options }
        set { Stand.options = newValue }
    }
}

extension People {
    var learnFrom: Date? {
        get { Stand.learnFrom }
        set { Stand.learnFrom = newValue }
    }
}

extension Transcript {
    var media: Bool {
        #if DEBUG
        return Stand.media.contains(audio)
        #else
        return false
        #endif
    }
}

#if DEBUG
enum PendingSample {
    static func markMedia(_ files: Set<String>) { Stand.media = files }
}
#endif
