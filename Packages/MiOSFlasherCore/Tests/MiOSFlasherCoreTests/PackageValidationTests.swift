import XCTest
import Foundation
@testable import MiOSFlasherCore

final class PackageValidationTests: XCTestCase {
    private func fixture(_ name: String, _ ext: String) throws -> [UInt8] {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let url = base.appendingPathComponent("\(name).\(ext)")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("第三方固件/主题夹具未随仓库分发：\(name).\(ext)")
        }
        return [UInt8](try Data(contentsOf: url))
    }

    func testInflateAndFirmwareValidation() throws {
        let firmware = try fixture("mios-tft", "bin")
        XCTAssertEqual(firmware.count, 4_165_222)
        let info = try FirmwareValidator.validate(firmware)
        XCTAssertEqual(info.partitions.count, 4)
        XCTAssertEqual(info.versionLabel, "2.5.15")
        XCTAssertEqual(Hex.encode(info.md5), "53102c07ae013d38e3bedd5ad5064bad")
        let apPart = info.partitions.first { $0.name == "nuttx_ap.bin" }
        XCTAssertEqual(apPart?.size, 2_425_088)
        let xipPart = info.partitions.first { $0.name == "nuttx_a7_psram_xip.bin" }
        XCTAssertEqual(xipPart?.size, 4_698_116)
    }

    func testFirmwareRejectsBadVersionHeader() throws {
        var firmware = try fixture("mios-tft", "bin")
        firmware[23] = 0x0E // fwVer 0x0002050E
        XCTAssertThrowsError(try FirmwareValidator.validate(firmware))
    }

    func testFirmwareRejectsCorruptedPartition() throws {
        var firmware = try fixture("mios-tft", "bin")
        firmware[firmware.count / 2] ^= 0xFF
        XCTAssertThrowsError(try FirmwareValidator.validate(firmware))
    }

    func testThemePackageValidation() throws {
        let theme = try fixture("eva_system01", "ntm")
        let package = try NtmPackage.validate(theme)
        XCTAssertEqual(package.slug, "eva_system01")
        XCTAssertEqual(package.title, "EVA 战术")
        XCTAssertEqual(package.totalBytes, 473_620)
        XCTAssertEqual(package.fullCrc32, 0x6ECD_D182)
        XCTAssertEqual(package.slugBytes20.prefix(12), Array("eva_system01".utf8).prefix(12)[...])
        XCTAssertEqual(package.slugBytes20.count, 20)
    }


    func testXiaomiOsThemePackageValidation() throws {
        let theme = try fixture("xiaomi_os", "ntm")
        let package = try NtmPackage.validate(theme)
        XCTAssertEqual(package.slug, "xiaomi_os")
        XCTAssertEqual(package.title, "小米 HyperOS")
        XCTAssertEqual(package.totalBytes, 833_952)
        XCTAssertEqual(package.fullCrc32, 0xD4B1_5546)
    }

    func testBMWId8ThemePackageValidation() throws {
        let theme = try fixture("bmw_id8", "ntm")
        let package = try NtmPackage.validate(theme)
        XCTAssertEqual(package.slug, "bmw_id8")
        XCTAssertEqual(package.title, "BMW iDrive 8")
        XCTAssertEqual(package.totalBytes, 961_528)
        XCTAssertEqual(package.fullCrc32, 0x098A_8788)
    }

    func testKTMThemePackageValidation() throws {
        let theme = try fixture("ktm_track_big", "ntm")
        let package = try NtmPackage.validate(theme)
        XCTAssertEqual(package.slug, "ktm_track_big")
        XCTAssertEqual(package.totalBytes, 495_280)
        XCTAssertEqual(package.fullCrc32, 0xDADD_07BA)
    }

    func testThemeRejectsTruncatedPayload() throws {
        var theme = try fixture("eva_system01", "ntm")
        theme.removeLast(16)
        XCTAssertThrowsError(try NtmPackage.validate(theme))
    }
}
