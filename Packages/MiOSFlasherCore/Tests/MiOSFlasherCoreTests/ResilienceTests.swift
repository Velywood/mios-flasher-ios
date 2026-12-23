import XCTest
@testable import MiOSFlasherCore

/// Regression tests for the three field failures reported against the previous
/// iOS build: BLE frame reassembly / SN extraction, MTH1 header validation and
/// stale-packet tolerance.
final class ResilienceTests: XCTestCase {

    // MARK: - BLE 帧重组（问题 1：握手缺少 14 字节 SN）

    /// Wire frames carry a 6-byte trailer (MAC+counter, or the initial-frame
    /// checksum block), so a frame is `len + 13` bytes — not `len + 7`.
    /// Reading `len + 7` chops 12 bytes off the decrypted reply and silently
    /// truncates the SN while leaving savedKey/auth intact.
    func testWireFrameLengthIncludesSixByteTrailer() {
        let payloadLength = 30
        var wire: [UInt8] = [0x5A, 0xA5, UInt8(payloadLength)]
        wire.append(contentsOf: [UInt8](repeating: 0xAB, count: payloadLength + 4)) // body
        wire.append(contentsOf: [0, 0, 0x11, 0x22, 0, 0])                             // trailer
        XCTAssertEqual(wire.count, payloadLength + 13)

        let popped = NinebotFrame.popWireFrame(wire)
        XCTAssertEqual(popped?.frame.count, payloadLength + 13)
        XCTAssertEqual(popped?.consumed, payloadLength + 13)

        // One byte short must not be treated as a complete frame.
        XCTAssertNil(NinebotFrame.popWireFrame(Array(wire.dropLast())))
    }

    func testWireFrameReassemblyAcrossNotifications() {
        var wire: [UInt8] = [0x5A, 0xA5, 20]
        wire.append(contentsOf: [UInt8](repeating: 0x5C, count: 24))
        wire.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x07])

        var buffer = Array(wire.prefix(15))
        XCTAssertNil(NinebotFrame.popWireFrame(buffer), "半帧不应被弹出")
        buffer.append(contentsOf: wire.dropFirst(15))
        let popped = NinebotFrame.popWireFrame(buffer)
        XCTAssertEqual(popped?.frame, wire)
    }

    func testWireFrameSkipsLeadingGarbage() {
        var wire: [UInt8] = [0x5A, 0xA5, 2]
        wire.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        wire.append(contentsOf: [0, 0, 0, 0, 0, 0])
        let buffer: [UInt8] = [0x00, 0xFF, 0x5A] + wire
        let popped = NinebotFrame.popWireFrame(buffer)
        XCTAssertEqual(popped?.frame, wire)
        XCTAssertEqual(popped?.consumed, buffer.count)
    }

    // MARK: - SN 解析（问题 1）

    func testSerialFromDocumentedOffset() {
        var frame = [UInt8](repeating: 0x00, count: 37)
        frame[3] = 4
        frame[5] = 0x5B
        frame[6] = 1
        for (index, byte) in Array("23DAB2611J4580".utf8).enumerated() {
            frame[23 + index] = byte
        }
        let resolved = NinebotText.resolveSerial(responseFrame: frame, deviceName: "Ninebot")
        XCTAssertEqual(resolved?.source, "0x5B 应答")
        XCTAssertEqual(String(decoding: resolved!.bytes, as: UTF8.self), "23DAB2611J4580")
    }

    /// Truncated reply (no SN segment at all) must fall back to the advertised
    /// name instead of failing the handshake.
    func testSerialFallsBackToAdvertisedName() {
        var frame = [UInt8](repeating: 0x00, count: 23)
        frame[3] = 4
        frame[5] = 0x5B
        frame[6] = 0
        for (index, byte) in [UInt8](repeating: 0x7F, count: 16).enumerated() {
            frame[7 + index] = byte
        }
        let resolved = NinebotText.resolveSerial(responseFrame: frame, deviceName: "23dab2611j4580")
        XCTAssertEqual(resolved?.source, "蓝牙广播名")
        XCTAssertEqual(String(decoding: resolved!.bytes, as: UTF8.self), "23DAB2611J4580")
    }

    /// A reply whose SN sits two bytes later than documented (tail-length
    /// mismatch) is still recovered by scanning.
    func testSerialRecoveredWhenShifted() {
        var frame = [UInt8](repeating: 0x00, count: 41)
        frame[3] = 4
        frame[5] = 0x5B
        for (index, byte) in [UInt8](repeating: 0x9A, count: 16).enumerated() {
            frame[7 + index] = byte
        }
        for (index, byte) in Array("23DAB2611J4580".utf8).enumerated() {
            frame[25 + index] = byte
        }
        let resolved = NinebotText.resolveSerial(responseFrame: frame, deviceName: "Ninebot")
        XCTAssertEqual(resolved?.source, "0x5B 应答内扫描")
        XCTAssertEqual(String(decoding: resolved!.bytes, as: UTF8.self), "23DAB2611J4580")
    }

    func testSerialUnresolvableReturnsNil() {
        let frame = [UInt8](repeating: 0x00, count: 23)
        XCTAssertNil(NinebotText.resolveSerial(responseFrame: frame, deviceName: "Ninebot M"))
    }

    func testIdentityFactoryUsesFallback() throws {
        var frame = [UInt8](repeating: 0x00, count: 23)
        frame[3] = 4
        frame[5] = 0x5B
        let auth = [UInt8](repeating: 0x9A, count: 16)   // 真实 authParameter 是随机字节
        for index in 0..<16 { frame[7 + index] = auth[index] }
        let made = try VehicleIdentity.make(savedKeyOnVehicle: false,
                                           authParameter: auth,
                                           responseFrame: frame,
                                           deviceName: "23DAB2611J4580")
        XCTAssertEqual(made.identity.serial, "23DAB2611J4580")
        XCTAssertEqual(made.source, "蓝牙广播名")
        XCTAssertEqual(made.identity.serialBytes.count, 14)
    }

    // MARK: - MTH1 包头（问题 2 / 3）

    private func header(op: UInt8, reqId: UInt32, status: UInt8 = 0, magic: UInt32 = MthClient.magic, version: UInt8 = 1) -> [UInt8] {
        var out = LE.u32(Int(magic))
        out.append(version)
        out.append(op)
        out.append(0)
        out.append(status)
        out.append(contentsOf: LE.u32(Int(reqId)))
        out.append(contentsOf: LE.u32(0))
        out.append(contentsOf: LE.u32(0))
        out.append(contentsOf: LE.u32(0))
        return out
    }

    func testHeaderMatching() {
        let good = header(op: MthClient.Op.list.rawValue | 0x80, reqId: 4242)
        XCTAssertTrue(MthHeader.matches(good, op: MthClient.Op.list.rawValue, reqId: 4242))
        XCTAssertFalse(MthHeader.matches(good, op: MthClient.Op.data.rawValue, reqId: 4242), "op 必须带 0x80 才匹配")
        XCTAssertFalse(MthHeader.matches(good, op: MthClient.Op.list.rawValue, reqId: 4243), "reqId 必须回显")
        XCTAssertFalse(MthHeader.matches(header(op: 0x82, reqId: 1, magic: 0x11223344), op: 2, reqId: 1), "magic 必须匹配")
        XCTAssertFalse(MthHeader.matches(header(op: 0x82, reqId: 1, version: 2), op: 2, reqId: 1), "ver 必须为 1")
        XCTAssertFalse(MthHeader.matches(Array(good.prefix(23)), op: 2, reqId: 4242), "短包不匹配")
    }

    func testFlashOpDetection() {
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.commit.rawValue))
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.select.rawValue))
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.delete.rawValue))
        XCTAssertFalse(MthHeader.isFlashOp(MthClient.Op.data.rawValue))
        XCTAssertFalse(MthHeader.isFlashOp(MthClient.Op.list.rawValue))
    }

    /// 通道在截止时间内必须丢弃不匹配包继续读，而不是把上一个请求的残留应答
    /// 当成本次应答（这正是旧版「MTH1 包头 应答异常」的成因）。
    func testRpcSkipsStalePackets() throws {
        let channel = StalePacketChannel()
        let client = MthClient(channel: channel)
        let hello = try client.hello()
        XCTAssertEqual(hello.abiVersion, 1)
        XCTAssertEqual(channel.exchanges, 1, "只应发送一次请求")
        XCTAssertEqual(channel.reads, 2, "应先读到残留包，再读到本次应答")
    }

    /// v1.6.5 起固件新增 status=8 (ENOSPC) 与 status=9 (ENOMEM)，
    /// 与 2/3/6/7 同属致命上传策略错误，必须中止而非盲目重试。
    func testMthStatus165AddsNoSpaceAndNoMem() {
        XCTAssertEqual(MthStatus(rawValue: 8), .noSpace)
        XCTAssertEqual(MthStatus(rawValue: 9), .noMem)
        XCTAssertTrue(MthStatus.noSpace.isFatal)
        XCTAssertTrue(MthStatus.noMem.isFatal)
        XCTAssertFalse(MthStatus.noSpace.message.isEmpty)
        XCTAssertFalse(MthStatus.noMem.message.isEmpty)
        XCTAssertFalse(MthStatus(rawValue: 4)!.isFatal, "status=4 仍保持可重试")
    }
}

/// 模拟车机在流中插入一个「上一个请求的应答」。
private final class StalePacketChannel: RpcChannel {
    let label = "UDP 16869"
    private(set) var exchanges = 0
    private(set) var reads = 0

    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8] {
        try exchange(packet, timeout: timeout, expectingOp: packet[5], reqId: packet.u32le(at: 8))
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval, expectingOp: UInt8, reqId: UInt32) throws -> [UInt8] {
        exchanges += 1
        reads = 0
        // 第一个包：magic/ver 正确，但 op 与 reqId 属于上一个请求
        var stale = LE.u32(Int(MthClient.magic))
        stale.append(1)
        stale.append(MthClient.Op.data.rawValue | 0x80)
        stale.append(0)
        stale.append(0)
        stale.append(contentsOf: LE.u32(Int(reqId &- 1)))
        stale.append(contentsOf: LE.u32(0))
        stale.append(contentsOf: LE.u32(0))
        stale.append(contentsOf: LE.u32(0))
        reads += 1
        if MthHeader.matches(stale, op: expectingOp, reqId: reqId) {
            return stale
        }
        var fresh = LE.u32(Int(MthClient.magic))
        fresh.append(1)
        fresh.append(expectingOp | 0x80)
        fresh.append(0)
        fresh.append(0)
        fresh.append(contentsOf: LE.u32(Int(reqId)))
        fresh.append(contentsOf: LE.u32(1_048_576))   // HELLO: maxThemeBytes
        fresh.append(contentsOf: LE.u32(1))           // HELLO: abiVersion
        fresh.append(contentsOf: LE.u32(0))
        reads += 1
        return fresh
    }

    func close() {}
}
