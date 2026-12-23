import XCTest
import Foundation
@testable import MiOSFlasherCore

/// In-memory stand-in for the dashboard theme service (MTH1, port 16869).
final class FakeRpcChannel: RpcChannel {
    let label: String
    var maxThemeBytes = 1_048_576
    var activeSlot = 3
    var installedSlot = -1
    var assignedSlot = 3
    var catalogSeq: UInt32 = 77
    var commitStatus: Int = 0
    var lastDataOffset = 0
    var lastDataLength = 0
    var uploadedBytes = [UInt8]()
    var calls: [UInt8] = []

    init(label: String = "TCP 16869") {
        self.label = label
    }

    /// Builds the fixed 24-byte MTH1 response header, then appends `body`.
    private func response(op: UInt8, slot: Int, status: Int, reqId: UInt32, offset: Int, length: Int, crc: UInt32, body: [UInt8]) -> [UInt8] {
        var out = LE.u32(Int(MthClient.magic))
        out.append(1)
        out.append(op | 0x80)
        out.append(UInt8(slot & 0xFF))
        out.append(UInt8(status & 0xFF))
        out.append(contentsOf: LE.u32(Int(reqId)))
        out.append(contentsOf: LE.u32(offset))
        out.append(contentsOf: LE.u32(length))
        out.append(contentsOf: LE.u32(Int(crc)))
        out.append(contentsOf: body)
        return out
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8] {
        let op = packet[5]
        calls.append(op)
        let reqId = packet.u32le(at: 8)
        let slot = Int(packet[6])
        let offset = Int(packet.i32le(at: 12))
        let length = Int(packet.i32le(at: 16))
        let payload = packet.count > 24 ? Array(packet[24...]) : []

        switch MthClient.Op(rawValue: op) {
        case .hello:
            return response(op: op, slot: 0, status: 0, reqId: reqId, offset: maxThemeBytes, length: 1, crc: 0, body: [])
        case .list:
            var slots = [UInt8](repeating: 0, count: 512)
            for index in 0..<8 {
                let base = index * 64
                let used = index == assignedSlot
                slots[base] = used ? 1 : 0
                if used {
                    let size = LE.u32(uploadedBytes.count)
                    for i in 0..<4 { slots[base + 4 + i] = size[i] }
                    let crc = LE.u32(Int(CRC32.checksum(uploadedBytes)))
                    for i in 0..<4 { slots[base + 8 + i] = crc[i] }
                    let slug = [UInt8]("eva_system01".utf8)
                    for i in 0..<slug.count { slots[base + 12 + i] = slug[i] }
                    let title = [UInt8]("EVA 战术蜂窝".utf8)
                    for i in 0..<title.count { slots[base + 32 + i] = title[i] }
                }
            }
            return response(op: op, slot: activeSlot, status: 0, reqId: reqId,
                            offset: 0, length: 512, crc: catalogSeq, body: slots)
        case .begin:
            return response(op: op, slot: assignedSlot, status: 0, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
        case .data:
            if dataStatus != 0 {
                return response(op: op, slot: assignedSlot, status: dataStatus, reqId: reqId, offset: offset, length: 0, crc: 0, body: [])
            }
            lastDataOffset = offset
            lastDataLength = length
            uploadedBytes.append(contentsOf: payload)
            return response(op: op, slot: assignedSlot, status: 0, reqId: reqId,
                            offset: offset + length, length: 0, crc: 0, body: [])
        case .commit:
            if commitStatus != 0 {
                return response(op: op, slot: assignedSlot, status: commitStatus, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
            }
            installedSlot = slot
            activeSlot = slot
            return response(op: op, slot: activeSlot, status: 0, reqId: reqId, offset: installedSlot, length: 0, crc: 0, body: [])
        case .select:
            activeSlot = slot
            return response(op: op, slot: slot, status: 0, reqId: reqId, offset: 0, length: 0, crc: catalogSeq, body: [])
        case .delete, .abort, .none:
            return response(op: op, slot: slot, status: 0, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
        }
    }

    var dataStatus = 0

    func close() {}
}

final class MthClientTests: XCTestCase {
    private func themeFixture() throws -> [UInt8] {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let url = base.appendingPathComponent("eva_system01.ntm")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("第三方主题夹具未随仓库分发：eva_system01.ntm")
        }
        return [UInt8](try Data(contentsOf: url))
    }

    func testUploadRoundTrip() throws {
        let channel = FakeRpcChannel()
        let client = MthClient(channel: channel)
        let data = try themeFixture()
        let package = try NtmPackage.validate(data)

        var lastProgress = 0
        let slot = try client.upload(package, data: data, autoActivate: true) { offset, total, _ in
            XCTAssertEqual(total, data.count)
            lastProgress = offset
        }
        XCTAssertEqual(slot, 3)
        XCTAssertEqual(lastProgress, data.count)
        XCTAssertEqual(channel.uploadedBytes, data)
        XCTAssertEqual(channel.installedSlot, 3)
        XCTAssertEqual(channel.calls.first, MthClient.Op.hello.rawValue)
        XCTAssertEqual(channel.calls.last, MthClient.Op.commit.rawValue)
    }

    func testUploadRejectsFatalStatus() throws {
        let channel = FakeRpcChannel()
        channel.commitStatus = MthStatus.moving.rawValue
        let client = MthClient(channel: channel)
        let data = try themeFixture()
        let package = try NtmPackage.validate(data)
        XCTAssertThrowsError(try client.upload(package, data: data, autoActivate: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("车速未归零"), error.localizedDescription)
        }
        XCTAssertTrue(channel.calls.contains(MthClient.Op.abort.rawValue))
    }

    func testCatalogParsing() throws {
        let channel = FakeRpcChannel()
        channel.uploadedBytes = [1, 2, 3, 4]
        let client = MthClient(channel: channel)
        let catalog = try client.catalog()
        XCTAssertEqual(catalog.activeSlot, 3)
        XCTAssertEqual(catalog.maxThemeBytes, 1_048_576)
        XCTAssertEqual(catalog.seq, 77)
        XCTAssertEqual(catalog.slots.count, 8)
        XCTAssertEqual(catalog.slots[3].slug, "eva_system01")
        XCTAssertEqual(catalog.slots[3].size, 4)
        XCTAssertTrue(catalog.slots[3].used)
        XCTAssertFalse(catalog.slots[0].used)
    }

    func testSelectAndDelete() throws {
        let channel = FakeRpcChannel()
        let client = MthClient(channel: channel)
        let result = try client.select(slot: 5, expectedSeq: 77, expectedCrc: 0x1234, enforceIdentity: true)
        XCTAssertEqual(result.activeSlot, 5)
        try client.delete(slot: 5, expectedSeq: 77, expectedCrc: 0x1234, enforceIdentity: true)
        XCTAssertEqual(Array(channel.calls.suffix(2)), [MthClient.Op.select.rawValue, MthClient.Op.delete.rawValue])
    }
}
