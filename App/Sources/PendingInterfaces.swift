import Foundation
import OmiImportCore

// Stand-ins for what the speech and phone agents add tonight (BRIEF,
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
    static var wishes: [String: Any] = [:]
    #if DEBUG
    static var report: [String: Any] = [:]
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

/// Phone: what the pendant report gains.
struct PendantCopied: Codable, Equatable {
    var bytes: Int
    var seconds: Double
}

extension PendantReport {
    private func value<T>(_ key: String) -> T? {
        #if DEBUG
        return Stand.report[key] as? T
        #else
        return nil
        #endif
    }
    /// Records in the ring not yet copied, its size, written and dropped, in records.
    var ringUnread: Int? { value("ringUnread") }
    var ringCapacity: Int? { value("ringCapacity") }
    var ringWritten: Int? { value("ringWritten") }
    var ringDropped: Int? { value("ringDropped") }
    var model: String? { value("model") }
    var hardwareRevision: String? { value("hardwareRevision") }
    var serial: String? { value("serial") }
    var copiedToday: PendantCopied? { value("copiedToday") }
    var latestFirmware: String? { value("latestFirmware") }
}

extension PendantWishes {
    var firmwareUpdate: String? {
        get { Stand.wishes["firmwareUpdate"] as? String }
        set { Stand.wishes["firmwareUpdate"] = newValue }
    }
    var clearStorage: Date? {
        get { Stand.wishes["clearStorage"] as? Date }
        set { Stand.wishes["clearStorage"] = newValue }
    }
    var autoSync: Bool? {
        get { Stand.wishes["autoSync"] as? Bool }
        set { Stand.wishes["autoSync"] = newValue }
    }
}

struct PendingInterfaceError: LocalizedError {
    var errorDescription: String? { "Needs the phone app's update." }
}

extension MailboxClient {
    func sendFirmware(_ zip: URL, version: String) async throws {
        throw PendingInterfaceError()
    }
}

#if DEBUG
enum PendingSample {
    /// For snapshots: fills in what the phone will report.
    static func fill() {
        Stand.report = [
            "ringUnread": 76_000, "ringCapacity": 300_000, "ringWritten": 1_204_000, "ringDropped": 0,
            "model": "Omi CV1", "hardwareRevision": "CV1 rev 2", "serial": "A1B2C3",
            "copiedToday": PendantCopied(bytes: 84_000_000, seconds: 3_900), "latestFirmware": "3.0.24",
        ]
    }

    static func markMedia(_ files: Set<String>) { Stand.media = files }
}
#endif
