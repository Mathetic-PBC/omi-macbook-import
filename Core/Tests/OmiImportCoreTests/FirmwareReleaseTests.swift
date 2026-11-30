import XCTest
@testable import OmiImportCore

/// Which official firmware a pendant is offered, against the real releases
/// as GitHub had them on 2026-11-30 (trimmed to the fields read).
final class FirmwareReleaseTests: XCTestCase {
    func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/firmware"))
        return try Data(contentsOf: url)
    }

    func release(_ version: String) throws -> FirmwareRelease {
        try XCTUnwrap(FirmwareCatalog.release(from: try fixture("release-\(version)")))
    }

    func testTagsAreNewestFirstAndOnlyReleases() throws {
        let tags = FirmwareCatalog.tags(fromRefs: try fixture("cv1-refs"))
        XCTAssertEqual(tags.first, "Omi_CV1_v3.0.24")
        XCTAssertEqual(Array(tags.prefix(4)), ["Omi_CV1_v3.0.24", "Omi_CV1_v3.0.23", "Omi_CV1_v3.0.21", "Omi_CV1_v3.0.20"])
        XCTAssertFalse(tags.contains("Omi_CV1_v3.0.7_pre"))
        // 3.0.10 sorts above 3.0.9, not below.
        XCTAssertLessThan(tags.firstIndex(of: "Omi_CV1_v3.0.11")!, tags.firstIndex(of: "Omi_CV1_v3.0.9")!)
    }

    func testReleasesAreReadLikeOmisServerReadsThem() throws {
        let latest = try release("3.0.24")
        XCTAssertEqual(latest.version, "3.0.24")
        XCTAssertEqual(latest.zipName, "Omi_CV1_OTA_v3.0.24.zip")
        XCTAssertEqual(latest.keyValues["rollout_percent"], "0")
        XCTAssertEqual(latest.keyValues["minimum_firmware_required"], "3.0.6")
        XCTAssertEqual(latest.changelog.count, 6)
        XCTAssertEqual(try release("3.0.23").keyValues["blocked"], "true")
    }

    /// On 2026-11-30 Omi offered 3.0.24 to one account and had blocked
    /// 3.0.23, so a pendant on 3.0.21 was offered nothing: 3.0.21 is the
    /// newest a pendant like it can get.
    func testAPendantOn3021IsOfferedNothingNewer() throws {
        let releases = try ["3.0.24", "3.0.23", "3.0.21"].map(release)
        XCTAssertFalse(FirmwareCatalog.isOffered(releases[0], current: "3.0.21", serial: nil))
        XCTAssertFalse(FirmwareCatalog.isOffered(releases[0], current: "3.0.21", serial: "SERIAL-A")) // 0 % is nobody
        XCTAssertFalse(FirmwareCatalog.isOffered(releases[1], current: "3.0.21", serial: nil))
        XCTAssertFalse(FirmwareCatalog.isOffered(releases[2], current: "3.0.21", serial: nil)) // not newer
        let newestUsable = releases.first { FirmwareCatalog.isUsable($0, serial: nil) }
        XCTAssertEqual(newestUsable?.version, "3.0.21")
        // An older pendant is offered it.
        XCTAssertTrue(FirmwareCatalog.isOffered(releases[2], current: "3.0.20", serial: nil))
        // One below the minimum is not.
        XCTAssertFalse(FirmwareCatalog.isOffered(releases[2], current: "3.0.5", serial: nil))
        // Unknown firmware is never told it is behind.
        XCTAssertFalse(FirmwareCatalog.isOffered(releases[2], current: nil, serial: nil))
    }

    func testRolloutsGoByTheSerialsCohort() throws {
        var partial = try release("3.0.21")
        partial.keyValues["rollout_percent"] = "50"
        XCTAssertFalse(FirmwareCatalog.isEligible(partial, serial: nil)) // no serial, no partial roll-outs
        // Omi's bucket: SHA-256 of the hex SHA-256 of the serial, first 8 bytes, mod 100.
        let serials = (0..<200).map { "UNIT-\($0)" }
        let inside = serials.filter { FirmwareCatalog.isEligible(partial, serial: $0) }
        XCTAssertGreaterThan(inside.count, 60)
        XCTAssertLessThan(inside.count, 140)
        for serial in inside { XCTAssertLessThan(FirmwareCatalog.cohortBucket(FirmwareCatalog.cohortID(serial: serial)!), 50) }
        partial.keyValues["rollout_percent"] = "abc"
        XCTAssertFalse(FirmwareCatalog.isEligible(partial, serial: "UNIT-1"))
        partial.keyValues["rollout_percent"] = "100"
        partial.keyValues["channels"] = "beta"
        XCTAssertFalse(FirmwareCatalog.isEligible(partial, serial: "UNIT-1"))
        partial.keyValues["channels"] = nil
        partial.keyValues["allow_uid_sha256"] = "not-a-hash"
        XCTAssertFalse(FirmwareCatalog.isEligible(partial, serial: "UNIT-1"))
        partial.keyValues["allow_uid_sha256"] = String(repeating: "a", count: 64)
        XCTAssertTrue(FirmwareCatalog.isEligible(partial, serial: "UNIT-1"))
        partial.guardedBootloader = true
        XCTAssertFalse(FirmwareCatalog.isEligible(partial, serial: "UNIT-1"))
    }

    func testOlderBodiesWithCarriageReturnsRead() {
        let body = "notes\r\n<!-- KEY_VALUE_START\r\nrelease_firmware_version:3.0.19\r\nminimum_firmware_required:3.0.6\r\nchangelog: Removed BLE bond-key | bug fixes\r\nKEY_VALUE_END -->"
        let pairs = FirmwareCatalog.keyValues(body)
        XCTAssertEqual(pairs["release_firmware_version"], "3.0.19")
        XCTAssertEqual(pairs["minimum_firmware_required"], "3.0.6")
    }

    func testVersions() {
        XCTAssertEqual(FirmwareCatalog.version("v3.0.21"), [3, 0, 21])
        XCTAssertEqual(FirmwareCatalog.version("3.1"), [3, 1, 0])
        XCTAssertEqual(FirmwareCatalog.version("3.0.21\u{0}"), [3, 0, 21])
        XCTAssertNil(FirmwareCatalog.version("3.0.x"))
        XCTAssertNil(FirmwareCatalog.version(""))
        XCTAssertTrue(FirmwareCatalog.isNewer("3.0.24", than: "3.0.21"))
        XCTAssertTrue(FirmwareCatalog.isNewer("3.0.10", than: "3.0.9"))
        XCTAssertFalse(FirmwareCatalog.isNewer("3.0.21", than: "3.0.21"))
        XCTAssertFalse(FirmwareCatalog.isNewer(nil, than: "3.0.21"))
        XCTAssertEqual(FirmwareCatalog.displayModel("Omi CV 1"), "Omi CV1")
    }

    func testTheUpdateGates() {
        func gate(connected: Bool = true, battery: Int? = 80, unread: Int? = 0, copying: Bool = false,
                  updating: Bool = false, accept: Bool = false) -> UpdateGate? {
            UpdateGate.check(connected: connected, battery: battery, uncopiedRecords: unread, copying: copying,
                             updating: updating, acceptLoss: accept)
        }
        XCTAssertNil(gate())
        XCTAssertEqual(gate(connected: false), .notConnected)
        XCTAssertEqual(gate(battery: 49), .batteryLow(49))
        XCTAssertEqual(gate(battery: nil), .batteryLow(nil))
        XCTAssertNil(gate(battery: 50))
        XCTAssertEqual(gate(copying: true), .copying)
        XCTAssertEqual(gate(updating: true), .busy)
        // 21,600 records were measured at 1,967 s.
        guard case .uncopied(let seconds) = gate(unread: 21_600) else { return XCTFail() }
        XCTAssertEqual(seconds, 1_967, accuracy: 0.5)
        XCTAssertNil(gate(unread: 21_600, accept: true))
        // What 3.0.24 stores between two copies isn't worth asking about.
        XCTAssertNil(gate(unread: 300))
        // Battery comes before the question about losing audio.
        XCTAssertEqual(gate(battery: 20, unread: 100), .batteryLow(20))
    }

    func testImageHeaderVersion() {
        // The first 32 bytes of omi.signed.bin in Omi_CV1_OTA_v3.0.21.zip: signed 0.0.0.
        var header = Data([0x3d, 0xb8, 0xf3, 0x96, 0, 0, 0, 0, 0, 2, 0, 0, 0xf4, 0xc7, 3, 0] + [UInt8](repeating: 0, count: 16))
        XCTAssertEqual(ImageHeader.version(of: header), "0.0.0")
        header[20] = 3; header[21] = 0; header[22] = 24
        XCTAssertEqual(ImageHeader.version(of: header), "3.0.24")
        XCTAssertNil(ImageHeader.version(of: Data("PK\u{3}\u{4}".utf8)))
    }
}
