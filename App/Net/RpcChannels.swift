import Foundation
import MiOSFlasherCore

/// MTH1 over TCP 16869: 4-byte little-endian length prefix + packet.
///
/// Android's `tcpExchangeWithReqId` validates exactly one frame and throws on
/// any mismatch, which is what produced the old build's
/// 「MTH1 包头 应答异常」: one stale/stray frame in the stream killed the whole
/// operation. Here a non-matching frame is drained and reading continues
/// until the deadline, so the healthy response behind it is still found.
final class TcpRpcChannel: RpcChannel {
    private let channel: NWChannel

    /// Frames that did not match the pending request (diagnostics only).
    private(set) var discardedFrames = 0

    var label: String { "TCP \(channel.port)" }

    /// Android's `MAX_TCP_FRAME`: every real response is 24 B header + ≤536 B payload.
    private static let minFrame = 24
    private static let maxFrame = 1200

    init(host: String, port: UInt16 = UInt16(MthClient.defaultPort)) {
        channel = NWChannel(host: host, port: port)
    }

    func open(timeout: TimeInterval = 2.5) throws {
        try channel.open(timeout: timeout)
    }

    private func send(_ packet: [UInt8]) throws {
        var framed = Data()
        let length = UInt32(packet.count)
        framed.append(UInt8(length & 0xFF))
        framed.append(UInt8((length >> 8) & 0xFF))
        framed.append(UInt8((length >> 16) & 0xFF))
        framed.append(UInt8((length >> 24) & 0xFF))
        framed.append(contentsOf: packet)
        try channel.send(framed)
    }

    private func readFrame(timeout: TimeInterval) throws -> [UInt8] {
        let header = try channel.readExactly(4, timeout: timeout)
        let responseLength = Int([UInt8](header).u32le(at: 0))
        guard responseLength >= TcpRpcChannel.minFrame, responseLength <= TcpRpcChannel.maxFrame else {
            throw NinebotError.transport("TCP 16869 返回帧长度异常: \(responseLength)")
        }
        return [UInt8](try channel.readExactly(responseLength, timeout: timeout))
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8] {
        try send(packet)
        return try readFrame(timeout: timeout)
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval, expectingOp: UInt8, reqId: UInt32) throws -> [UInt8] {
        try send(packet)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let remaining = max(0.05, deadline.timeIntervalSinceNow)
            let frame = try readFrame(timeout: remaining)
            if MthHeader.matches(frame, op: expectingOp, reqId: reqId) {
                return frame
            }
            discardedFrames += 1
        }
        throw NinebotError.transport("TCP 16869 在 \(String(format: "%.1f", timeout))s 内未收到匹配应答（已丢弃 \(discardedFrames) 个不匹配帧）")
    }

    func close() {
        channel.close()
    }
}

/// MTH1 over UDP 16869 — the dashboard's default theme transport
/// (`ThemeUploadClient.openSession(ctx, host, false)`), so it is tried first.
///
/// Mirrors Android's `udpExchangeWithReqId`: up to 5 attempts, each one
/// discarding every datagram whose magic/version/op/reqId does not match the
/// pending request and reading on until the per-attempt deadline
/// (750 ms, or 4000 ms for Flash operations).
final class UdpRpcChannel: RpcChannel {
    private let channel: NWChannel
    private let attempts: Int

    /// Datagrams that did not match the pending request (diagnostics only).
    private(set) var discardedFrames = 0

    var label: String { "UDP \(channel.port)" }

    private static let normalTimeout: TimeInterval = 0.75
    private static let flashTimeout: TimeInterval = 4.0

    init(host: String, port: UInt16 = UInt16(MthClient.defaultPort), attempts: Int = 5) {
        channel = NWChannel(host: host, port: port, useUDP: true)
        self.attempts = attempts
    }

    func open(timeout: TimeInterval = 2.0) throws {
        try channel.open(timeout: timeout)
    }

    private func perAttemptTimeout(_ op: UInt8) -> TimeInterval {
        MthHeader.isFlashOp(op) ? UdpRpcChannel.flashTimeout : UdpRpcChannel.normalTimeout
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8] {
        var lastError: Error = NWChannel.Failure.timeout("UDP 16869")
        for _ in 0..<attempts {
            do {
                try channel.send(Data(packet))
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    let remaining = max(0.05, deadline.timeIntervalSinceNow)
                    guard let response = try channel.readAvailable(timeout: remaining) else { break }
                    let bytes = [UInt8](response)
                    if bytes.count >= 24, bytes.u32le(at: 0) == MthClient.magic {
                        return bytes
                    }
                    discardedFrames += 1
                }
                lastError = NWChannel.Failure.timeout("UDP 16869")
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval, expectingOp: UInt8, reqId: UInt32) throws -> [UInt8] {
        let perAttempt = perAttemptTimeout(expectingOp)
        // 调用方预算至少覆盖一次完整尝试；探测时传入短预算可快速回退 TCP。
        let totalDeadline = Date().addingTimeInterval(max(timeout, perAttempt))
        var lastError: Error = NWChannel.Failure.timeout("UDP 16869")
        for _ in 0..<attempts {
            guard Date() < totalDeadline else { break }
            do {
                try channel.send(Data(packet))
                let attemptDeadline = min(totalDeadline, Date().addingTimeInterval(perAttempt))
                while Date() < attemptDeadline {
                    let remaining = max(0.05, attemptDeadline.timeIntervalSinceNow)
                    guard let response = try channel.readAvailable(timeout: remaining) else { break }
                    let bytes = [UInt8](response)
                    if MthHeader.matches(bytes, op: expectingOp, reqId: reqId) {
                        return bytes
                    }
                    discardedFrames += 1
                }
                lastError = NWChannel.Failure.timeout("UDP 16869")
            } catch {
                lastError = error
            }
        }
        throw NinebotError.transport("UDP 16869 未收到匹配应答（\(attempts) 次尝试，已丢弃 \(discardedFrames) 个不匹配包）: \(lastError.localizedDescription)")
    }

    func close() {
        channel.close()
    }
}
