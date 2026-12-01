import Foundation
import OmiImportCore
import Security
import UIKit

enum Paths {
    /// The app's own folder. Nothing in it is an archive: recordings wait
    /// here only until the Mac has them. The name stays `OmiRelay`: renaming
    /// it would strand what is waiting in it.
    static let home: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let home = support.appendingPathComponent("OmiRelay", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }()

    static var recordings: URL { home.appendingPathComponent("Recordings", isDirectory: true) }
    static var log: URL { home.appendingPathComponent("omi-relay.log") }
    static var copiedToday: URL { home.appendingPathComponent("copied-today.json") }
    static var firmware: URL { home.appendingPathComponent("Firmware", isDirectory: true) }

    /// Everything in the app's folder readable while the phone is locked,
    /// once it has been unlocked after starting up: the journals, the
    /// recordings waiting, the encrypted copies in the outbox, the log.
    ///
    /// That is iOS's default for an app without the data-protection
    /// entitlement, and this app has none, so new files get it. This walk is
    /// the check: anything found in a stricter class (an entitlement added
    /// later, a file made some other way) is moved to it, so the overnight
    /// copy can't fail with "file is locked". Run at every launch while the
    /// phone is unlocked; cheap after the first.
    static func protectForOvernight() {
        let manager = FileManager.default
        let wanted = FileProtectionType.completeUntilFirstUserAuthentication
        var fixed = 0
        func protect(_ url: URL) {
            guard let current = (try? manager.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType,
                  current != wanted, current != .none else { return }
            if (try? manager.setAttributes([.protectionKey: wanted], ofItemAtPath: url.path)) != nil { fixed += 1 }
        }
        protect(home)
        if let walker = manager.enumerator(at: home, includingPropertiesForKeys: nil) {
            for case let url as URL in walker { protect(url) }
        }
        if fixed > 0 { Log.write("made \(fixed) files readable while locked") }
    }
}

/// A plain text log of what the pendant said and what was done about it.
/// The app can show and share it, which is how a first run on a real
/// pendant is read.
enum Log {
    private static let queue = DispatchQueue(label: "com.mathetic.OmiRelay.log")
    private static let limit = 1024 * 1024
    private static let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func write(_ message: String) {
        let line = "\(stamp.string(from: Date())) \(message)\n"
        #if DEBUG
        FileHandle.standardError.write(Data(line.utf8))
        #endif
        queue.async {
            let url = Paths.log
            let manager = FileManager.default
            if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > limit {
                // Keep the newer half rather than starting from nothing.
                if let data = try? Data(contentsOf: url) {
                    try? data.suffix(limit / 2).write(to: url, options: .atomic)
                } else {
                    try? manager.removeItem(at: url)
                }
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    /// The last lines of the log, oldest first.
    static func tail(_ count: Int = 400) -> [String] {
        queue.sync {
            guard let data = try? Data(contentsOf: Paths.log) else { return [] }
            let text = String(decoding: data.suffix(256 * 1024), as: UTF8.self)
            return Array(text.split(separator: "\n").suffix(count).map(String.init))
        }
    }
}

/// What the Mac's QR code said: where the mailbox is and the pairing code.
/// Kept in the keychain and nowhere else.
enum SavedPairing {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.mathetic.OmiRelay.mailbox",
        kSecAttrAccount as String: "pairing-link",
    ]

    static var value: PairingLink? {
        #if DEBUG
        if let text = ProcessInfo.processInfo.environment["OMI_RELAY_PAIR"] { return PairingLink(text) }
        #endif
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8).flatMap(PairingLink.init)
    }

    static func save(_ link: PairingLink) -> Bool {
        remove()
        var item = query
        item[kSecValueData as String] = Data(link.text.utf8)
        // Readable while the phone is locked, which is when most sending happens.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove() {
        SecItemDelete(query as CFDictionary)
    }

    /// Every build since the first saved the pairing readable after first
    /// unlock. In case one didn't, the saved item is moved to that class
    /// whenever it can be read; an item readable only while unlocked would
    /// stop every upload the moment the phone locks.
    static func ensureReadableWhileLocked() {
        var query = query
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any] else { return }
        let current = attributes[kSecAttrAccessible as String] as? String
        guard current != (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String) else { return }
        let status = SecItemUpdate(self.query as CFDictionary,
                                   [kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary)
        Log.write("pairing was readable only as \(current ?? "?"); moved to after first unlock: \(status == errSecSuccess ? "done" : "failed \(status)")")
    }
}

func formatBytes(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

/// Audio length, as few words as will do: "45 s", "12 min", "2 h 10 min", "36 h".
func formatLength(_ seconds: Double) -> String {
    let total = Int(seconds.rounded())
    if total < 60 { return "\(total) s" }
    let minutes = total / 60
    if minutes < 60 { return "\(minutes) min" }
    let hours = minutes / 60, rest = minutes % 60
    if hours >= 10 || rest == 0 { return "\(hours) h" }
    return "\(hours) h \(rest) min"
}

extension Int {
    /// 4259780 → "4,259,780".
    var grouped: String { formatted(.number.grouping(.automatic)) }
}

/// Running time asked of iOS while the app is in the background, about half
/// a minute. iOS kills an app that holds it past its end, so when it runs
/// out it is given back at once, after `whenOut` has had the last moment.
/// Safe from any queue (UIApplication's calls for this are).
final class BackgroundTime {
    private let lock = NSLock()
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String, whenOut: (() -> Void)? = nil) {
        // Held strongly by its own handler, so it can't be dropped unended.
        let id = UIApplication.shared.beginBackgroundTask(withName: name) {
            whenOut?()
            self.end()
        }
        lock.lock()
        self.id = id
        lock.unlock()
    }

    func end() {
        lock.lock()
        let ending = id
        id = .invalid
        lock.unlock()
        if ending != .invalid { UIApplication.shared.endBackgroundTask(ending) }
    }
}
