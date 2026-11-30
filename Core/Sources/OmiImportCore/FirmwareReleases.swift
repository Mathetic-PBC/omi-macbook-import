import CryptoKit
import Foundation

/// Which official firmware a pendant would be offered, decided the way
/// Omi's own app decides it, from BasedHardware/omi's GitHub releases.
///
/// Read on 2026-11-30 from BasedHardware/omi `main` (269ce95):
/// `backend/routers/firmware.py` (`/v2/firmware/latest`) and
/// `backend/utils/github_releases.py`, which the app's
/// `app/lib/pages/home/firmware_mixin.dart` asks. A release is a GitHub
/// release tagged `Omi_CV1_v<version>` whose body carries a block
///
///     <!-- KEY_VALUE_START
///     release_firmware_version:3.0.24
///     minimum_firmware_required:3.0.6
///     rollout_percent:0
///     blocked:false
///     ...
///     KEY_VALUE_END -->
///
/// and an asset whose name holds "ota" and ends ".zip". It is offered when
/// it is not a draft or pre-release, not blocked, newer than what is
/// installed, the installed firmware meets its minimum, and it is out to
/// everyone or to this pendant's cohort. Omi's server can also aim a
/// release at named accounts or app channels; this app is neither, so those
/// never match, the same as for an anonymous Omi app. A release that
/// requires a known bootloader is never offered: the phone can't measure it.
public enum FirmwareCatalog {
    /// The tag prefix for the Omi CV1 pendant (`_get_release_prefix`).
    public static let cv1 = "Omi_CV1"

    public static func isCV1(model: String?) -> Bool {
        guard let model else { return true }
        return ["Omi CV 1", "nrf5340", "Omi CV1"].contains(model.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The model as a person would write it: "Omi CV 1" is "Omi CV1".
    public static func displayModel(_ model: String?) -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return nil }
        return ["Omi CV 1", "nrf5340"].contains(model) ? "Omi CV1" : model
    }

    // MARK: Versions

    /// "3.0.21", "v3.0.21" → [3, 0, 21]; padded to three numbers; nil when
    /// any part isn't a number (`_parse_firmware_version`).
    public static func version(_ text: String?) -> [Int]? {
        guard var text = text?.replacingOccurrences(of: "\u{0}", with: "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !text.isEmpty else { return nil }
        if text.hasPrefix("v") { text.removeFirst() }
        var parts: [Int] = []
        for piece in text.split(separator: ".", omittingEmptySubsequences: false) {
            guard let number = Int(piece) else { return nil }
            parts.append(number)
        }
        while parts.count < 3 { parts.append(0) }
        return parts
    }

    /// True when `a` is a newer version than `b`. False when either can't be read.
    public static func isNewer(_ a: String?, than b: String?) -> Bool {
        guard let a = version(a), let b = version(b) else { return false }
        return a.lexicographicallyPrecedes(b) == false && a != b
    }

    // MARK: GitHub

    /// The tags to look at, newest version first, from
    /// `GET /repos/BasedHardware/omi/git/matching-refs/tags/Omi_CV1_v`.
    public static func tags(fromRefs data: Data, prefix: String = cv1) -> [String] {
        struct Ref: Decodable { var ref: String }
        let refs = (try? JSONDecoder().decode([Ref].self, from: data)) ?? []
        let pattern = "^\(prefix)_v[0-9]+(\\.[0-9]+){1,2}$"
        let tags = refs.map { $0.ref.replacingOccurrences(of: "refs/tags/", with: "") }
            .filter { $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
        return tags.sorted { a, b in
            let x = version(String(a.dropFirst(prefix.count + 2))) ?? []
            let y = version(String(b.dropFirst(prefix.count + 2))) ?? []
            return y.lexicographicallyPrecedes(x)
        }
    }

    /// One release, from `GET /repos/BasedHardware/omi/releases/tags/<tag>`.
    public static func release(from data: Data) -> FirmwareRelease? {
        struct Asset: Decodable {
            var name: String
            var browser_download_url: URL?
        }
        struct Release: Decodable {
            var tag_name: String?
            var draft: Bool?
            var prerelease: Bool?
            var published_at: String?
            var body: String?
            var assets: [Asset]?
        }
        guard let raw = try? JSONDecoder().decode(Release.self, from: data), let tag = raw.tag_name else { return nil }
        let pairs = keyValues(raw.body ?? "")
        let zip = raw.assets?.first { $0.name.lowercased().contains("ota") && $0.name.hasSuffix(".zip") }
        return FirmwareRelease(tag: tag, version: pairs["release_firmware_version"], published: raw.published_at.flatMap(Self.date),
                               draft: raw.draft ?? false, prerelease: raw.prerelease ?? false,
                               zip: zip?.browser_download_url, zipName: zip?.name, keyValues: pairs,
                               guardedBootloader: (raw.body ?? "").range(of: "required_bootloader_sha256", options: .caseInsensitive) != nil)
    }

    private static func date(_ text: String) -> Date? {
        ISO8601DateFormatter().date(from: text)
    }

    /// The `<!-- KEY_VALUE_START … KEY_VALUE_END -->` block as key → value
    /// (`extract_key_value_pairs`). Older bodies end lines with CR LF, which
    /// Swift holds as one character: lines are split on any line break.
    public static func keyValues(_ body: String) -> [String: String] {
        guard let start = body.range(of: "<!-- KEY_VALUE_START"),
              let end = body.range(of: "KEY_VALUE_END -->", range: start.upperBound..<body.endIndex) else { return [:] }
        var pairs: [String: String] = [:]
        for line in body[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            pairs[key] = value
        }
        return pairs
    }

    // MARK: The policy

    /// `_release_is_eligible` for an anonymous app that can't measure the
    /// bootloader. `serial` is the pendant's DIS serial, when it has one: it
    /// places the pendant in a stable cohort for partial roll-outs.
    public static func isEligible(_ release: FirmwareRelease, serial: String?) -> Bool {
        let pairs = release.keyValues
        if (pairs["blocked"] ?? "false").lowercased() != "false" { return false }
        if release.guardedBootloader || pairs["required_bootloader_sha256"] != nil { return false }
        // Aimed at named accounts or channels: this app is in neither. With
        // channels named, nobody outside them gets it at all.
        if pairs["channels"] != nil { return false }
        if let uids = pairs["allow_uid_sha256"] {
            // A malformed list fails closed, as on Omi's server.
            let list = uids.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard list.allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) else { return false }
        }
        let percentText = pairs["rollout_percent"] ?? "100"
        guard let percent = Int(percentText), (0...100).contains(percent), percentText.allSatisfy(\.isNumber) else { return false }
        if percent == 100 { return true }
        guard percent > 0, let id = cohortID(serial: serial) else { return false }
        return cohortBucket(id) < percent
    }

    /// The device id Omi's app sends: the hex SHA-256 of the serial.
    public static func cohortID(serial: String?) -> String? {
        guard let serial, !serial.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return SHA256.hash(data: Data(serial.utf8)).hex
    }

    /// 0–99: the first eight bytes of SHA-256 of the device id, big-endian, mod 100.
    public static func cohortBucket(_ id: String) -> Int {
        let digest = Array(SHA256.hash(data: Data(id.utf8)))
        let value = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Int(value % 100)
    }

    /// A release this pendant could take: published, has a version and a
    /// file, and passes the policy.
    public static func isUsable(_ release: FirmwareRelease, serial: String?) -> Bool {
        !release.draft && !release.prerelease && release.published != nil && version(release.version) != nil
            && release.zip != nil && isEligible(release, serial: serial)
    }

    /// Offered as an update to a pendant running `current` (`_find_candidate_releases`).
    public static func isOffered(_ release: FirmwareRelease, current: String?, serial: String?) -> Bool {
        guard isUsable(release, serial: serial), let installed = version(current), let offered = version(release.version),
              installed.lexicographicallyPrecedes(offered) else { return false }
        if let minimum = version(release.keyValues["minimum_firmware_required"]), installed.lexicographicallyPrecedes(minimum) {
            return false
        }
        return true
    }
}

/// One official firmware release, as read from GitHub.
public struct FirmwareRelease: Codable, Equatable, Sendable {
    public var tag: String
    /// `release_firmware_version`.
    public var version: String?
    public var published: Date?
    public var draft: Bool
    public var prerelease: Bool
    /// The OTA file.
    public var zip: URL?
    public var zipName: String?
    public var keyValues: [String: String]
    /// The body names a required bootloader.
    public var guardedBootloader: Bool

    public init(tag: String, version: String?, published: Date?, draft: Bool = false, prerelease: Bool = false,
                zip: URL?, zipName: String? = nil, keyValues: [String: String] = [:], guardedBootloader: Bool = false) {
        self.tag = tag
        self.version = version
        self.published = published
        self.draft = draft
        self.prerelease = prerelease
        self.zip = zip
        self.zipName = zipName
        self.keyValues = keyValues
        self.guardedBootloader = guardedBootloader
    }

    public var changelog: [String] {
        (keyValues["changelog"] ?? "").split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// Whether a firmware update may start now. The phone shows the first
/// reason it may not.
public enum UpdateGate: Equatable, Sendable {
    case notConnected
    /// Below half: an update takes minutes of radio, and a pendant that dies
    /// mid-copy at restart has to retry it.
    case batteryLow(Int?)
    /// A copy is under way; it is let finish first.
    case copying
    /// The pendant holds audio not yet copied, and an update may erase its
    /// storage. Asked about, not refused outright.
    case uncopied(seconds: Double)
    case busy

    public static let minimumBattery = 50
    /// About 30 s of audio. Firmware from 3.0.24 stores while connected, so
    /// its ring is never quite empty; this much is not worth a question.
    public static let negligibleRecords = 330

    /// Nil when the update may go ahead.
    public static func check(connected: Bool, battery: Int?, uncopiedRecords: Int?, copying: Bool,
                             updating: Bool, acceptLoss: Bool) -> UpdateGate? {
        if updating { return .busy }
        guard connected else { return .notConnected }
        guard let battery, battery >= minimumBattery else { return .batteryLow(battery) }
        if copying { return .copying }
        if let records = uncopiedRecords, records > negligibleRecords, !acceptLoss {
            return .uncopied(seconds: Double(records) * CopiedTally.secondsPerRecord)
        }
        return nil
    }
}

/// The version an MCUboot image says it is, from its header: magic
/// 0x96f3b83d, then at byte 20 major u8, minor u8, revision u16 LE.
/// Official CV1 files up to 3.0.21 say 0.0.0.
public enum ImageHeader {
    public static func version(of image: Data) -> String? {
        let bytes = [UInt8](image.prefix(32))
        guard bytes.count >= 28, bytes[0] == 0x3d, bytes[1] == 0xb8, bytes[2] == 0xf3, bytes[3] == 0x96 else { return nil }
        let revision = Int(bytes[22]) | Int(bytes[23]) << 8
        return "\(bytes[20]).\(bytes[21]).\(revision)"
    }
}
