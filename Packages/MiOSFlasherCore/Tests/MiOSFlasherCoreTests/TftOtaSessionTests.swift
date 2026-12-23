import XCTest
@testable import MiOSFlasherCore

/// In-memory stand-in for the TFT Wi-Fi IAP endpoint (port 16868).
final class FakeTftLink: OtaLink {
    let label = "FAKE-TFT"
    var receiveQueue: [UInt8] = []
    private var writeQueue: [UInt8] = []

    var received: [NinebotFrame.IapFrame] = []
    var beginPayload: [UInt8] = []
    var writePackets: [Int] = []
    var writeAttempts = 0
    var crcValue = 0
    var resetSeen = false
    var batchAck = 1
    var resumeIndex = -1
    var rejectFirstWrite = false
    private var acked = 0

    func write(_ bytes: [UInt8]) throws { writeQueue.append(contentsOf: bytes) }

    func flush() throws {
        var buffer = writeQueue
        writeQueue = []
        while let popped = NinebotFrame.popIapFrame(buffer) {
            buffer.removeFirst(popped.consumed)
            handle(popped.frame)
        }
    }

    func read(timeout: TimeInterval) throws -> [UInt8]? {
        guard !receiveQueue.isEmpty else { return nil }
        let out = receiveQueue
        receiveQueue = []
        return out
    }

    func close() {}

    private func handle(_ frame: NinebotFrame.IapFrame) {
        received.append(frame)
        switch frame.cmd {
        case NinebotFrame.IapCmd.begin.rawValue:
            beginPayload = frame.payload
            var payload: [UInt8] = [0]
            payload.append(contentsOf: LE.u16(batchAck))
            payload.append(contentsOf: LE.u32(resumeIndex))
            payload.append(0)
            reply(cmd: NinebotFrame.IapCmd.ack.rawValue, index: 0, payload: payload)
        case NinebotFrame.IapCmd.write.rawValue:
            writeAttempts += 1
            if rejectFirstWrite {
                rejectFirstWrite = false
                reply(cmd: NinebotFrame.IapCmd.ack.rawValue, index: 5, payload: LE.u32(acked - 1))
                return
            }
            acked += 1
            writePackets.append(acked - 1)
            reply(cmd: NinebotFrame.IapCmd.ack.rawValue, index: 0, payload: LE.u32(acked - 1))
        case NinebotFrame.IapCmd.crc.rawValue:
            crcValue = Int(frame.payload.u32le(at: 0))
            reply(cmd: NinebotFrame.IapCmd.ack.rawValue, index: 0, payload: [])
        case NinebotFrame.IapCmd.reset.rawValue:
            resetSeen = true
        default:
            reply(cmd: NinebotFrame.IapCmd.ack.rawValue, index: 0, payload: [])
        }
    }

    private func reply(cmd: UInt8, index: UInt8, payload: [UInt8]) {
        if let frame = try? NinebotFrame.buildIap(dst: NinebotFrame.srcApp, cmd: cmd, index: index, payload: payload) {
            receiveQueue.append(contentsOf: frame)
        }
    }
}

final class TftOtaSessionTests: XCTestCase {
    private func smallFirmware(_ count: Int) -> [UInt8] {
        return (0..<count).map { UInt8(($0 &* 31) & 0xFF) }
    }

    func testUploadsAllPacketsInOrder() throws {
        let link = FakeTftLink()
        let firmware = smallFirmware(1_000)
        let info = FirmwareValidator.PackageInfo(firmwareVersion: 132_367,
                                                 totalBytes: firmware.count,
                                                 md5: MD5Hash.hash(firmware),
                                                 partitions: [],
                                                 versionLabel: "2.5.15")
        let session = TftOtaSession(link: link, firmware: firmware, packageInfo: info)
        var stages = [String]()
        var lastPercent = -1
        try session.run(stage: { stages.append($0) }, progress: { lastPercent = $0.percent })

        let totalPackets = (firmware.count + 127) / 128
        XCTAssertEqual(link.writePackets, Array(0..<totalPackets))
        XCTAssertEqual(lastPercent, 100)
        XCTAssertTrue(link.resetSeen)
        XCTAssertEqual(link.beginPayload.count, 20)
        XCTAssertEqual(Int(link.beginPayload.i32le(at: 0)), firmware.count)
        XCTAssertEqual(Array(link.beginPayload[4..<20]), info.md5)
        XCTAssertEqual(link.crcValue, NinebotFrame.iapCrc(firmware))
        XCTAssertEqual(link.received.first?.cmd, NinebotFrame.IapCmd.begin.rawValue)
        XCTAssertTrue(stages.contains { $0.contains("传输完成") })
    }

    func testResumeFromDashboardHint() throws {
        let link = FakeTftLink()
        link.resumeIndex = 3
        let firmware = smallFirmware(700)
        let info = FirmwareValidator.PackageInfo(firmwareVersion: 132_367,
                                                 totalBytes: firmware.count,
                                                 md5: MD5Hash.hash(firmware),
                                                 partitions: [],
                                                 versionLabel: "2.5.15")
        let session = TftOtaSession(link: link, firmware: firmware, packageInfo: info)
        try session.run(stage: { _ in }, progress: { _ in })
        let totalPackets = (firmware.count + 127) / 128
        XCTAssertEqual(link.writePackets.count, totalPackets - 4)
    }

    func testRetransmitRequestIsHonoured() throws {
        let link = FakeTftLink()
        link.rejectFirstWrite = true
        let firmware = smallFirmware(600)
        let info = FirmwareValidator.PackageInfo(firmwareVersion: 132_367,
                                                 totalBytes: firmware.count,
                                                 md5: MD5Hash.hash(firmware),
                                                 partitions: [],
                                                 versionLabel: "2.5.15")
        let session = TftOtaSession(link: link, firmware: firmware, packageInfo: info)
        try session.run(stage: { _ in }, progress: { _ in })
        XCTAssertTrue(link.resetSeen)
        let totalPackets = (firmware.count + 127) / 128
        XCTAssertEqual(link.writeAttempts, totalPackets + 1)
        XCTAssertEqual(link.writePackets.count, totalPackets)
    }

    func testBatchedAckPolicy() throws {
        let link = FakeTftLink()
        link.batchAck = 8
        let firmware = smallFirmware(2_000)
        let info = FirmwareValidator.PackageInfo(firmwareVersion: 132_367,
                                                 totalBytes: firmware.count,
                                                 md5: MD5Hash.hash(firmware),
                                                 partitions: [],
                                                 versionLabel: "2.5.15")
        let session = TftOtaSession(link: link, firmware: firmware, packageInfo: info)
        try session.run(stage: { _ in }, progress: { _ in })
        XCTAssertTrue(link.resetSeen)
        let writeAcks = link.received.filter { $0.cmd == NinebotFrame.IapCmd.write.rawValue }.count
        let totalPackets = (firmware.count + 127) / 128
        XCTAssertEqual(writeAcks, totalPackets)
    }
}
