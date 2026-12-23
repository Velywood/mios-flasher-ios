import Foundation

public enum NinebotFrame {
    public static let srcApp: UInt8 = 62
    public static let boardDis: UInt8 = 1
    public static let boardTft: UInt8 = 35

    /// 16-bit one's complement sum used by the Wi-Fi (TCP/UDP) framing.
    public static func checksum16(_ buffer: [UInt8], start: Int, end: Int) -> Int {
        var sum = 0
        var index = start
        while index < end {
            sum += Int(buffer[index])
            index += 1
        }
        return (~sum) & 0xFFFF
    }

    /// BLE plain frame: `5A A5 len src dst cmd index payload` (no checksum, the
    /// Encryption2 MAC covers integrity).
    public static func buildPlain(dst: UInt8, cmd: UInt8, index: UInt8, payload: [UInt8]) throws -> [UInt8] {
        guard payload.count <= 255 else {
            throw NinebotError.validation("BLE 单包负载超过 255 字节")
        }
        var frame: [UInt8] = [0x5A, 0xA5, UInt8(payload.count), srcApp, dst, cmd, index]
        frame.append(contentsOf: payload)
        return frame
    }

    /// Wi-Fi IAP frame: `5A A5 len src dst cmd index payload ckLo ckHi`.
    public static func buildIap(dst: UInt8, cmd: UInt8, index: UInt8, payload: [UInt8]) throws -> [UInt8] {
        guard payload.count <= 128 else {
            throw NinebotError.validation("Wi-Fi OTA 单包负载超过 128 字节上限: \(payload.count)")
        }
        var frame: [UInt8] = [0x5A, 0xA5, UInt8(payload.count), srcApp, dst, cmd, index]
        frame.append(contentsOf: payload)
        let checksum = checksum16(frame, start: 2, end: frame.count)
        frame.append(UInt8(checksum & 0xFF))
        frame.append(UInt8((checksum >> 8) & 0xFF))
        return frame
    }

    public struct IapFrame {
        public let src: UInt8
        public let dst: UInt8
        public let cmd: UInt8
        public let index: UInt8
        public let payload: [UInt8]
    }

    /// Scans a receive buffer for one complete, checksum-valid IAP frame.
    /// Returns the frame plus how many bytes of the buffer it consumed.
    public static func popIapFrame(_ buffer: [UInt8]) -> (frame: IapFrame, consumed: Int)? {
        var position = 0
        let count = buffer.count
        while position + 2 < count {
            if buffer[position] == 0x5A && buffer[position + 1] == 0xA5 {
                let payloadLength = Int(buffer[position + 2])
                let total = payloadLength + 9
                if payloadLength <= 240 && position + total <= count {
                    let expected = checksum16(buffer, start: position + 2, end: position + 7 + payloadLength)
                    let actual = Int(buffer[position + 7 + payloadLength]) | (Int(buffer[position + 8 + payloadLength]) << 8)
                    if expected == actual {
                        let frame = IapFrame(src: buffer[position + 3],
                                             dst: buffer[position + 4],
                                             cmd: buffer[position + 5],
                                             index: buffer[position + 6],
                                             payload: buffer.slice((position + 7)..<(position + 7 + payloadLength)))
                        return (frame, position + total)
                    }
                }
            }
            position += 1
        }
        return nil
    }

    /// Scans a raw BLE notification buffer for one complete wire frame
    /// (`5A A5 len ...`, total length = len + 13).
    public static func popWireFrame(_ buffer: [UInt8]) -> (frame: [UInt8], consumed: Int)? {
        var position = 0
        let count = buffer.count
        while position + 3 <= count {
            if buffer[position] == 0x5A && buffer[position + 1] == 0xA5 {
                let payloadLength = Int(buffer[position + 2])
                let wireLength = payloadLength + 13
                if position + wireLength <= count {
                    return (buffer.slice(position..<(position + wireLength)), position + wireLength)
                }
                return nil
            }
            position += 1
        }
        return nil
    }

    public enum IapCmd: UInt8 {
        case begin = 7
        case write = 8
        case crc = 9
        case reset = 10
        case ack = 11
    }

    public static func statusHint(_ status: UInt8) -> String {
        switch status {
        case 1: return " (固件体积超限或参数错误)"
        case 4: return " (OTA 未处于就绪状态，请重试)"
        case 5: return " (包序不连续)"
        case 6: return " (CRC 校验失败)"
        case 7: return " (固件 D2X5 头部格式校验未通过)"
        case 8: return " (整包 MD5 校验失败，车机已自动删除临时包，原系统未受影响)"
        case 9: return " (车速必须为 0 且车机处于静止状态)"
        case 11: return " (设备拒绝进入 OTA 模式)"
        default: return ""
        }
    }

    /// IAP transfer checksum: one's complement of the byte sum.
    public static func iapCrc(_ data: [UInt8]) -> Int {
        var sum = 0
        for byte in data {
            sum = (sum &+ Int(byte)) & 0xFFFF_FFFF
        }
        return (~sum) & 0xFFFF_FFFF
    }
}
