import Foundation

/// Port of the Android `NinebotEncryption2` link-layer cipher used by the
/// TFT dashboard (protocol id 62, board 35).
public final class NinebotEncryption2 {
    /// Constant baked into the Android APK; mixes the BLE local name into the
    /// fallback (pre-pairing) password.
    private static let apkConstant: [UInt8] = Hex.decode("97CFB802844143DE56002B3B34780A5D")

    private let fallbackPassword: [UInt8]
    private let initialMask: [UInt8]
    private var sessionKey: [UInt8]?
    private var authParameter: [UInt8]?

    public init(bluetoothName: String) {
        var first16 = [UInt8](repeating: 0, count: 16)
        let ascii = NinebotEncryption2.asciiBytes(bluetoothName)
        let copyCount = Swift.min(16, ascii.count)
        for i in 0..<copyCount { first16[i] = ascii[i] }
        if ascii.count > 16 {
            fallbackPassword = Array(ascii[(ascii.count - 16)..<ascii.count])
        } else {
            fallbackPassword = first16
        }
        var seed = first16
        seed.append(contentsOf: NinebotEncryption2.apkConstant)
        let digest = SHA1Hash.hash(seed)
        let key = Array(digest[0..<16])
        initialMask = AES128(key: key).encrypt(NinebotEncryption2.apkConstant)
    }

    public var hasSession: Bool { sessionKey != nil && authParameter != nil }

    public func establish(password16: [UInt8], auth16: [UInt8]) throws {
        guard password16.count == 16 else { throw NinebotError.crypto("password must be 16 bytes") }
        guard auth16.count == 16 else { throw NinebotError.crypto("auth parameter must be 16 bytes") }
        var seed = password16
        seed.append(contentsOf: auth16)
        sessionKey = Array(SHA1Hash.hash(seed)[0..<16])
        authParameter = auth16
    }

    public func establishPairing(auth16: [UInt8]) throws {
        try establish(password16: fallbackPassword, auth16: auth16)
    }

    public func encryptInitial(_ plainFrame: [UInt8]) throws -> [UInt8] {
        try requireFrame(plainFrame)
        guard plainFrame.count > 3 else { throw NinebotError.crypto("initial frame too short") }
        var sum = 0
        var body = [UInt8]()
        body.reserveCapacity(plainFrame.count - 3)
        for index in 3..<plainFrame.count {
            let value = Int(plainFrame[index])
            body.append(initialMask[(index - 3) & 15] ^ plainFrame[index])
            sum = (sum + value) & 0xFFFF
        }
        let complemented = (~sum) & 0xFFFF
        var out = Array(plainFrame[0..<3])
        out.append(contentsOf: body)
        out.append(contentsOf: [0, 0, UInt8(complemented & 0xFF), UInt8((complemented >> 8) & 0xFF), 0, 0])
        return out
    }

    public func decryptInitial(_ wire: [UInt8]) throws -> [UInt8] {
        guard wire.count >= 9 else { throw NinebotError.crypto("initial frame too short") }
        var plain = Array(wire[0..<(wire.count - 6)])
        var index = 3
        while index < plain.count {
            plain[index] ^= initialMask[(index - 3) & 15]
            index += 1
        }
        return plain
    }

    public func encryptFrame(counter: Int, plainFrame: [UInt8]) throws -> [UInt8] {
        try requireSession()
        try requireFrame(plainFrame)
        guard counter >= 1 && counter <= 65535 else { throw NinebotError.crypto("counter out of range") }
        let encryptedBody = try counterXor(counter: counter, body: Array(plainFrame[3..<plainFrame.count]))
        let tag = try mac(counter: counter, plainFrame: plainFrame)
        var out = Array(plainFrame[0..<3])
        out.append(contentsOf: encryptedBody)
        out.append(contentsOf: tag)
        out.append(UInt8((counter >> 8) & 0xFF))
        out.append(UInt8(counter & 0xFF))
        return out
    }

    public struct DecryptedFrame {
        public let counter: Int
        public let valid: Bool
        public let plain: [UInt8]
    }

    public func decryptFrame(_ wire: [UInt8]) throws -> DecryptedFrame {
        try requireSession()
        guard wire.count >= 9 else { throw NinebotError.crypto("frame too short") }
        let counter = (Int(wire[wire.count - 2]) << 8) | Int(wire[wire.count - 1])
        let body = try counterXor(counter: counter, body: Array(wire[3..<(wire.count - 6)]))
        var plain = Array(wire[0..<3])
        plain.append(contentsOf: body)
        let expected = try mac(counter: counter, plainFrame: plain)
        var valid = true
        for index in 0..<4 where expected[index] != wire[wire.count - 6 + index] {
            valid = false
        }
        return DecryptedFrame(counter: counter, valid: valid, plain: plain)
    }

    // MARK: - internals

    private func counterXor(counter: Int, body: [UInt8]) throws -> [UInt8] {
        let key = try requireKey()
        let cipher = AES128(key: key)
        let nonce = self.nonce(counter: counter)
        var result = [UInt8](repeating: 0, count: body.count)
        var blockIndex = 1
        var offset = 0
        while offset < body.count {
            var block = [UInt8](repeating: 0, count: 16)
            block[0] = 1
            for i in 0..<13 { block[1 + i] = nonce[i] }
            block[15] = UInt8(blockIndex & 0xFF)
            let mask = cipher.encrypt(block)
            let count = Swift.min(16, body.count - offset)
            for index in 0..<count {
                result[offset + index] = body[offset + index] ^ mask[index]
            }
            offset += 16
            blockIndex += 1
        }
        return result
    }

    private func mac(counter: Int, plainFrame: [UInt8]) throws -> [UInt8] {
        let key = try requireKey()
        let cipher = AES128(key: key)
        let nonce = self.nonce(counter: counter)
        var block = [UInt8](repeating: 0, count: 16)
        block[0] = 89
        for i in 0..<13 { block[1 + i] = nonce[i] }
        block[15] = UInt8((plainFrame.count - 3) & 0xFF)
        var state = cipher.encrypt(block)

        var header = [UInt8](repeating: 0, count: 16)
        for i in 0..<Swift.min(3, plainFrame.count) { header[i] = plainFrame[i] }
        state = cipher.encrypt(xor16(state, header))

        var offset = 3
        while offset < plainFrame.count {
            let length = Swift.min(16, plainFrame.count - offset)
            var bodyBlock = [UInt8](repeating: 0, count: 16)
            for i in 0..<length { bodyBlock[i] = plainFrame[offset + i] }
            state = cipher.encrypt(xor16(state, bodyBlock))
            offset += 16
        }

        block[0] = 1
        block[15] = 0
        let mask = cipher.encrypt(block)
        return [state[0] ^ mask[0], state[1] ^ mask[1], state[2] ^ mask[2], state[3] ^ mask[3]]
    }

    private func nonce(counter: Int) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 13)
        nonce[2] = UInt8((counter >> 8) & 0xFF)
        nonce[3] = UInt8(counter & 0xFF)
        if let auth = authParameter {
            for i in 0..<8 { nonce[4 + i] = auth[i] }
        }
        return nonce
    }

    private func requireKey() throws -> [UInt8] {
        guard let key = sessionKey else { throw NinebotError.crypto("session not established") }
        return key
    }

    private func requireSession() throws {
        guard sessionKey != nil && authParameter != nil else {
            throw NinebotError.crypto("session not established")
        }
    }

    private func requireFrame(_ frame: [UInt8]) throws {
        guard frame.count >= 3 && frame[0] == 0x5A && frame[1] == 0xA5 else {
            throw NinebotError.crypto("invalid plain frame")
        }
    }

    private func xor16(_ left: [UInt8], _ right: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { out[i] = left[i] ^ right[i] }
        return out
    }

    private static func asciiBytes(_ value: String) -> [UInt8] {
        var out = [UInt8]()
        for scalar in value.unicodeScalars {
            out.append(scalar.value <= 127 ? UInt8(scalar.value) : 0x3F)
        }
        return out
    }

    public static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        for index in 0..<count {
            bytes[index] = UInt8.random(in: 0...255)
        }
        return bytes
    }
}

public enum NinebotError: LocalizedError {
    case crypto(String)
    case transport(String)
    case timeout(String)
    case rejected(String)
    case validation(String)

    public var errorDescription: String? {
        switch self {
        case .crypto(let message): return "加密错误: \(message)"
        case .transport(let message): return "通信错误: \(message)"
        case .timeout(let message): return "超时: \(message)"
        case .rejected(let message): return "车机拒绝: \(message)"
        case .validation(let message): return "校验失败: \(message)"
        }
    }
}
