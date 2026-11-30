import CoreBluetooth
import Foundation
import iOSMcuManagerLibrary
import OmiImportCore
import UIKit

/// A firmware file the phone holds, ready to install.
struct FirmwareFile: Codable, Equatable {
    enum Source: String, Codable {
        case official, files, mac
    }

    /// "3.0.24", or what the Mac called it ("3.0.24 tap to mute"), or
    /// "custom" when nothing says.
    var version: String
    /// The file's own name.
    var name: String
    var bytes: Int
    var source: Source
    /// Its name in `Paths.firmware`.
    var path: String
    /// The Mac's offer it came from.
    var offerID: UUID?

    var url: URL { Paths.firmware.appendingPathComponent(path) }
}

/// Firmware updates: which official release this pendant could have (the
/// way Omi's own app decides), a custom file from Files or from the Mac, and
/// installing either over Bluetooth with Nordic's McuManager, as Omi's app
/// does.
///
/// The pendant takes one Bluetooth connection, and on iOS that connection
/// belongs to the system: McuManager's own CBCentralManager, asking for the
/// same pendant, shares the link this app already holds rather than making a
/// second one. While it works, `PendantLink` is held: no copy runs and live
/// audio is off. The pendant restarts at the end, reconnects, and the
/// firmware it then reports says whether the update took.
@MainActor
final class FirmwareCenter: NSObject, ObservableObject {
    static let shared = FirmwareCenter()

    enum Phase: Equatable {
        case idle
        case preparing
        /// Waiting for a copy to stop.
        case waiting
        case uploading(Double)
        /// Uploaded; the pendant checks, restarts, and is confirmed.
        case restarting
    }

    /// The newest official release this pendant could take, newer or not.
    @Published private(set) var latest: FirmwareRelease?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var checkProblem: String?
    @Published private(set) var custom: FirmwareFile?
    @Published private(set) var fileProblem: String?
    @Published private(set) var phase = Phase.idle
    /// How the last update ended: "Now on 3.0.24", or why not.
    @Published private(set) var result: String?
    @Published private(set) var resultIsProblem = false

    private weak var relay: Relay?
    private var checking = false
    private var manager: FirmwareUpgradeManager?
    private var transport: McuMgrBleTransport?
    private var controller: FirmwareUpgradeController?
    private var installing: FirmwareFile?
    private var installedBefore: String?
    /// Uploaded: once the pendant has restarted, the firmware it reports is
    /// the verdict, given when McuManager has finished too.
    private var verifying = false
    private var sawRestart = false
    private var reported: String?
    private var imageSizes: [Int] = []
    private var imageIndex = 0
    private var lastBytes = 0
    private var failedOffer: UUID?

    private static let checkEvery: TimeInterval = 12 * 3600
    private static let stateKey = "firmwareState"

    private struct Saved: Codable {
        var latest: FirmwareRelease?
        var checkedAt: Date?
        var custom: FirmwareFile?
        var result: String?
        var resultIsProblem: Bool?
    }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.stateKey),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            latest = saved.latest
            checkedAt = saved.checkedAt
            custom = saved.custom.flatMap { FileManager.default.fileExists(atPath: $0.url.path) ? $0 : nil }
            result = saved.result
            resultIsProblem = saved.resultIsProblem ?? false
        }
    }

    private func save() {
        let saved = Saved(latest: latest, checkedAt: checkedAt, custom: custom, result: result, resultIsProblem: resultIsProblem)
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: Self.stateKey) }
    }

    func start(relay: Relay) {
        self.relay = relay
        check()
    }

    var isBusy: Bool { phase != .idle }

    /// The official release offered as an update to what the pendant runs.
    var offered: FirmwareRelease? {
        guard let latest, let installed = relay?.pendant.firmware else { return nil }
        return FirmwareCatalog.isOffered(latest, current: installed, serial: relay?.stats.device.serial) ? latest : nil
    }

    /// For the Mac: how the update is going or how the last one ended.
    var reportStatus: String? {
        switch phase {
        case .idle: return result
        case .preparing, .waiting: return "starting"
        case .uploading(let done): return "updating \(Int(done * 100))%"
        case .restarting: return "restarting"
        }
    }

    // MARK: Official releases

    /// Asks GitHub at most every 12 hours (it allows 60 requests an hour
    /// without an account; a check is 2 to 4).
    func check(force: Bool = false) {
        guard !checking, relay?.isSample != true else { return }
        if !force, let checkedAt, Date().timeIntervalSince(checkedAt) < Self.checkEvery { return }
        checking = true
        let serial = relay?.stats.device.serial
        Task {
            defer { checking = false }
            do {
                latest = try await Self.newestOfficial(serial: serial)
                checkedAt = Date()
                checkProblem = nil
                save()
                Log.write("firmware: newest official for this pendant is \(latest?.version ?? "none")")
            } catch {
                checkProblem = "GitHub didn't answer"
                Log.write("firmware: couldn't check GitHub: \(error.localizedDescription)")
            }
        }
    }

    /// The CV1 tags, newest first, then each release until one this pendant
    /// could take: the one Omi's app would offer it, if newer than its own.
    nonisolated static func newestOfficial(serial: String?) async throws -> FirmwareRelease? {
        let api = "https://api.github.com/repos/BasedHardware/omi"
        func get(_ path: String) async throws -> Data? {
            var request = URLRequest(url: URL(string: api + path)!)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { return nil }
            guard status == 200 else { throw URLError(.badServerResponse) }
            return data
        }
        guard let refs = try await get("/git/matching-refs/tags/\(FirmwareCatalog.cv1)_v") else { return nil }
        for tag in FirmwareCatalog.tags(fromRefs: refs).prefix(6) {
            guard let data = try await get("/releases/tags/\(tag)"), let release = FirmwareCatalog.release(from: data) else { continue }
            if FirmwareCatalog.isUsable(release, serial: serial) { return release }
        }
        return nil
    }

    // MARK: Custom files

    /// A file picked in Files.
    func importFile(_ picked: URL) {
        fileProblem = nil
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.createDirectory(at: Paths.firmware, withIntermediateDirectories: true)
            let path = "custom-\(UUID().uuidString.lowercased()).zip"
            let target = Paths.firmware.appendingPathComponent(path)
            try FileManager.default.copyItem(at: picked, to: target)
            let version = try Self.version(of: target, name: picked.lastPathComponent)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.size] as? Int ?? 0
            adopt(FirmwareFile(version: version, name: picked.lastPathComponent, bytes: bytes, source: .files, path: path))
            Log.write("firmware: took \(picked.lastPathComponent) from Files (\(version), \(bytes) bytes)")
        } catch {
            fileProblem = "Not a firmware file"
            Log.write("firmware: \(picked.lastPathComponent) isn't a firmware file: \(error)")
        }
    }

    /// The Mac's notes, on each visit: a file it sent, once all of it is there.
    func mailboxNotes(_ notes: [String: String], keys: MailboxKeys) {
        guard let offer = FirmwareNotes.offer(in: notes, keys: keys), offer.withdrawn != true,
              offer.id != custom?.offerID, offer.id != failedOffer else { return }
        do {
            guard let saved = try FirmwareNotes.save(notes, keys: keys, into: Paths.firmware) else { return }
            _ = try Self.version(of: saved.url, name: offer.name)
            adopt(FirmwareFile(version: offer.version, name: offer.name, bytes: offer.bytes, source: .mac,
                               path: saved.url.lastPathComponent, offerID: offer.id))
            Log.write("firmware: \(offer.version) from the Mac, \(offer.bytes) bytes")
        } catch {
            failedOffer = offer.id
            Log.write("firmware: the file from the Mac didn't check out: \(error)")
        }
    }

    private func adopt(_ file: FirmwareFile) {
        if let old = custom, old.path != file.path { try? FileManager.default.removeItem(at: old.url) }
        custom = file
        save()
    }

    func forgetCustom() {
        if let custom { try? FileManager.default.removeItem(at: custom.url) }
        custom = nil
        save()
    }

    /// The version a firmware file says it is: its main image's header, or
    /// failing that its name. Official CV1 files say 0.0.0 inside.
    #if DEBUG
    nonisolated static func describe(_ url: URL) {
        func print(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        do {
            let package = try McuMgrPackage(from: url)
            for image in package.images {
                print("firmware check: image \(image.image) slot \(image.slot) \(image.data.count) bytes, hash \(image.hash.prefix(8).map { String(format: "%02x", $0) }.joined()), header version \(ImageHeader.version(of: image.data) ?? "none")")
            }
            print("firmware check: version \(try version(of: url, name: url.lastPathComponent))")
        } catch {
            print("firmware check: failed \(error)")
        }
    }
    #endif

    nonisolated static func version(of url: URL, name: String) throws -> String {
        let package = try McuMgrPackage(from: url)
        guard !package.images.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let main = package.images.first { $0.image == 0 } ?? package.images[0]
        if let version = ImageHeader.version(of: main.data), version != "0.0.0" { return version }
        if let range = name.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) { return String(name[range]) }
        return "custom"
    }

    // MARK: Installing

    enum Target {
        case official(FirmwareRelease)
        case file(FirmwareFile)

        var version: String {
            switch self {
            case .official(let release): return release.version ?? "?"
            case .file(let file): return file.version
            }
        }
    }

    /// Why an update can't start now; nil when it can.
    func gate(acceptLoss: Bool) -> UpdateGate? {
        guard let relay else { return .notConnected }
        return UpdateGate.check(connected: relay.connected, battery: relay.battery,
                                uncopiedRecords: relay.stats.ring.map { Int($0.unread) },
                                copying: relay.stats.copying || relay.progress != nil,
                                updating: isBusy, acceptLoss: acceptLoss)
    }

    /// The Mac asked for `version`. True when that is settled (started, or
    /// refused for good); false to be asked again on the next visit, after
    /// the copy this starts.
    func macAsks(_ version: String) -> Bool {
        guard !isBusy else { return true }
        let target: Target
        if let custom, custom.version == version {
            target = .file(custom)
        } else if let latest, latest.version == version {
            target = .official(latest)
        } else {
            finish("No firmware \(version) on the phone", problem: true)
            return true
        }
        switch gate(acceptLoss: false) {
        case nil:
            install(target)
            return true
        case .uncopied:
            relay?.copyNow()
            return false
        case .copying, .notConnected:
            return false
        case .batteryLow(let level):
            finish("Not updated: battery \(level.map { "\($0)%" } ?? "unknown")", problem: true)
            return true
        case .busy:
            return true
        }
    }

    /// Starts an update the gates allow; `install` itself checks nothing
    /// but that the pendant is known.
    func install(_ target: Target) {
        guard !isBusy, let relay, let identifier = relay.pendantIdentifier else { return }
        phase = .preparing
        result = nil
        installedBefore = relay.pendant.firmware
        Log.write("firmware: installing \(target.version) over \(installedBefore ?? "?")")
        Task {
            do {
                let file: FirmwareFile
                switch target {
                case .official(let release): file = try await download(release)
                case .file(let custom): file = custom
                }
                let package = try McuMgrPackage(from: file.url)
                installing = file
                imageSizes = package.images.map(\.data.count)
                phase = .waiting
                relay.link?.holdForUpdate(true) { [weak self] in
                    Task { @MainActor in self?.upload(package, to: identifier) }
                }
            } catch {
                finish(error is URLError ? "Download failed" : "File not readable", problem: true)
                Log.write("firmware prepare: \(error.localizedDescription)")
            }
        }
    }

    private func download(_ release: FirmwareRelease) async throws -> FirmwareFile {
        guard let zip = release.zip, let version = release.version else { throw URLError(.badURL) }
        let path = "official-\(version).zip"
        let target = Paths.firmware.appendingPathComponent(path)
        if !FileManager.default.fileExists(atPath: target.path) {
            let (temporary, response) = try await URLSession.shared.download(from: zip)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            try FileManager.default.createDirectory(at: Paths.firmware, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: temporary, to: target)
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.size] as? Int ?? 0
        return FirmwareFile(version: version, name: release.zipName ?? path, bytes: bytes, source: .official, path: path)
    }

    private func upload(_ package: McuMgrPackage, to identifier: UUID) {
        guard phase == .waiting else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        let transport = McuMgrBleTransport(identifier)
        let manager = FirmwareUpgradeManager(transport: transport, delegate: self)
        manager.logDelegate = self
        self.transport = transport
        self.manager = manager
        imageIndex = 0
        lastBytes = 0
        phase = .uploading(0)
        // As firmware/README.md says: confirm only, settings kept (erasing
        // them loses the mute and the clock), one packet at a time. The
        // bootloader keeps no old copy, so "test" mode gains nothing.
        let configuration = FirmwareUpgradeConfiguration(estimatedSwapTime: 0, eraseAppSettings: false, pipelineDepth: 1,
                                                         upgradeMode: .confirmOnly)
        manager.start(package: package, using: configuration)
    }

    /// Only while uploading; after that the pendant finishes by itself.
    func cancel() {
        guard case .uploading = phase else { return }
        controller?.cancel()
    }

    /// The pendant reported its firmware, as it does on every connection.
    func pendantRuns(_ firmware: String) {
        guard verifying, sawRestart else { return }
        reported = firmware
        if phase == .idle { verdict() }
    }

    private func verdict() {
        guard verifying, let firmware = reported else { return }
        verifying = false
        sawRestart = false
        reported = nil
        let wanted = installing.flatMap { file -> String? in
            file.version.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression).map { String(file.version[$0]) }
        }
        if let wanted, firmware == wanted || (firmware != installedBefore && FirmwareCatalog.isNewer(firmware, than: installedBefore)) {
            finish("Now on \(firmware)", problem: false)
        } else if firmware != installedBefore {
            finish("Now on \(firmware)", problem: wanted != nil)
        } else {
            // What firmware/README.md warns of for pendants that shipped on 3.0.20 or 3.0.21.
            finish("Kept \(firmware)", problem: true)
        }
        check(force: true)
    }

    /// The pendant went away (it restarts at the end of an update).
    func pendantLeft() {
        if verifying { sawRestart = true }
    }

    private func finish(_ message: String, problem: Bool) {
        result = message
        resultIsProblem = problem
        Log.write("firmware: \(message)")
        save()
        guard phase != .idle else { return }
        endUpload()
    }

    private func endUpload() {
        phase = .idle
        UIApplication.shared.isIdleTimerDisabled = false
        transport?.close()
        transport = nil
        manager = nil
        controller = nil
        relay?.link?.holdForUpdate(false)
    }

    #if DEBUG
    enum Sample {
        case upToDate, offered, updating, failed
    }

    func loadSample(_ sample: Sample, relay: Relay) {
        self.relay = relay
        let published = ISO8601DateFormatter().date(from: "2026-08-05T19:07:25Z")
        latest = FirmwareRelease(tag: "Omi_CV1_v3.0.21", version: "3.0.21", published: published,
                                 zip: URL(string: "https://example.invalid/Omi_CV1_OTA_v3.0.21.zip"), zipName: "Omi_CV1_OTA_v3.0.21.zip")
        checkedAt = Date().addingTimeInterval(-2 * 3600)
        custom = FirmwareFile(version: "3.0.24 tap to mute", name: "omi-cv1-tapmute-3.0.24.zip", bytes: 431_220, source: .mac,
                              path: "sample.zip")
        switch sample {
        case .upToDate:
            break
        case .offered:
            latest?.version = "3.0.24"
            latest?.tag = "Omi_CV1_v3.0.24"
        case .updating:
            phase = .uploading(0.42)
        case .failed:
            result = "Kept 3.0.21"
            resultIsProblem = true
        }
    }
    #endif
}

// MARK: - McuManager's callbacks (main queue)

extension FirmwareCenter: FirmwareUpgradeDelegate {
    nonisolated func upgradeDidStart(controller: FirmwareUpgradeController) {
        Task { @MainActor in self.controller = controller }
    }

    nonisolated func upgradeStateDidChange(from previousState: FirmwareUpgradeState, to newState: FirmwareUpgradeState) {
        Task { @MainActor in
            Log.write("firmware: \(previousState) → \(newState)")
            switch newState {
            case .validate, .test, .confirm, .reset, .success:
                if !self.verifying {
                    self.verifying = true
                    self.sawRestart = false
                    self.reported = nil
                }
                self.phase = .restarting
            default: break
            }
        }
    }

    nonisolated func upgradeDidComplete() {
        Task { @MainActor in
            Log.write("firmware: McuManager finished")
            self.verifying = true
            self.endUpload()
            if self.reported != nil { return self.verdict() }
            // Should the pendant never report back, say so rather than wait forever.
            try? await Task.sleep(for: .seconds(180))
            if self.verifying {
                self.verifying = false
                self.finish("Sent; not back yet", problem: true)
            }
        }
    }

    nonisolated func upgradeDidFail(inState state: FirmwareUpgradeState, with error: Error) {
        Task { @MainActor in
            if self.reported != nil {
                Log.write("firmware: McuManager stopped while \(state): \(error.localizedDescription)")
                self.endUpload()
                return self.verdict()
            }
            self.verifying = false
            self.finish("Failed while \(state)", problem: true)
            Log.write("firmware update failed in \(state): \(error.localizedDescription)")
        }
    }

    nonisolated func upgradeDidCancel(state: FirmwareUpgradeState) {
        Task { @MainActor in self.finish("Cancelled", problem: false) }
    }

    nonisolated func uploadProgressDidChange(bytesSent: Int, imageSize: Int, timestamp: Date) {
        Task { @MainActor in
            // One image after another (the app, then the radio core's): the
            // count starts again at each.
            if bytesSent < self.lastBytes { self.imageIndex += 1 }
            self.lastBytes = bytesSent
            let total = max(1, self.imageSizes.reduce(0, +))
            let before = self.imageSizes.prefix(self.imageIndex).reduce(0, +)
            if case .uploading = self.phase { self.phase = .uploading(min(1, Double(before + bytesSent) / Double(total))) }
        }
    }
}

extension FirmwareCenter: McuMgrLogDelegate {
    nonisolated func log(_ msg: String, ofCategory category: McuMgrLogCategory, atLevel level: McuMgrLogLevel) {
        Log.write("mcumgr: \(msg)")
    }

    nonisolated func minLogLevel() -> McuMgrLogLevel { .application }
}
