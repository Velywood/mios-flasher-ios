import Foundation

public enum VehicleModelCatalog {
    private static let models: [String: [String]] = [
        "2PDE": ["MzMIX 2025"],
        "2PDA": ["MzMAX 2025", "MMAX2 110P"],
        "0WDA": ["MzMIX 2024"],
        "2PDD": ["Mz110"],
        "2VDA": ["MMAX110 Mk2"],
        "1RDA": ["MMAX2 110P"],
        "1RDF": ["MMAX2 110P EVA"],
        "N4DE": ["Dz110P"],
        "N4DI": ["Dz110P Mk2"],
        "1PDB": ["Kz110"],
        "0KDK": ["F2z110 MAX"],
        "0MDA": ["Cz90"],
        "26DA": ["Fz1 60"],
        "36DC": ["Fz3 30"],
        "36DB": ["Fz3 110"],
        "3QDB": ["Fz5 110"],
        "4LDA": ["M5 / Mz3 30"],
        "4LDB": ["M5 / Mz3 30 闪骑"],
        "2HDC": ["N3 70c"],
    ]

    public static func displayName(serial: String?) -> String? {
        guard let serial = serial else { return nil }
        let normalized = serial.trimmingCharacters(in: .whitespaces).uppercased()
        guard normalized.count >= 4 else { return nil }
        let prefix = String(normalized.prefix(4))
        guard let names = models[prefix], !names.isEmpty else { return nil }
        var seen = [String]()
        for name in names where !seen.contains(name) {
            seen.append(name)
        }
        return seen.joined(separator: " / ")
    }

    public static func looksLikeNinebotName(_ name: String?) -> Bool {
        guard let name = name, !name.isEmpty else { return false }
        let upper = name.trimmingCharacters(in: .whitespaces).uppercased()
        if upper.hasPrefix("NB") || upper.hasPrefix("NINEBOT") || upper.hasPrefix("SEGWAY") {
            return true
        }
        guard upper.count >= 4 else { return false }
        return models[String(upper.prefix(4))] != nil
    }
}

public enum NinebotVersion {
    /// 0x025F -> "2.5.15" (nibble packed major.minor.patch)
    public static func format(_ raw: Int) -> String {
        let major = (raw >> 8) & 0xF
        let minor = (raw >> 4) & 0xF
        let patch = raw & 0xF
        return "\(major).\(minor).\(patch)"
    }

    public static let tft215Raw = 607 // 0x025F
    public static let tft215Boot = "TFT 2.5.15"
}

public struct VehicleIdentity: Equatable {
    public let savedKeyOnVehicle: Bool
    public let authParameter: [UInt8]
    public let serialBytes: [UInt8]
    public let serial: String

    public var modelName: String? {
        return VehicleModelCatalog.displayName(serial: serial)
    }

    /// Builds the identity from a 0x5B handshake reply, tolerating dashboards
    /// whose SN segment is missing or shifted (see `NinebotText.resolveSerial`).
    public static func make(savedKeyOnVehicle: Bool,
                            authParameter: [UInt8],
                            responseFrame: [UInt8],
                            deviceName: String) throws -> (identity: VehicleIdentity, source: String) {
        guard let resolved = NinebotText.resolveSerial(responseFrame: responseFrame, deviceName: deviceName) else {
            throw NinebotError.validation("车辆未返回有效的 14 字节 SN，且蓝牙广播名也不是 SN")
        }
        let identity = try VehicleIdentity(savedKeyOnVehicle: savedKeyOnVehicle,
                                           authParameter: authParameter,
                                           serialBytes: resolved.bytes)
        return (identity, resolved.source)
    }

    public init(savedKeyOnVehicle: Bool, authParameter: [UInt8], serialBytes: [UInt8]) throws {
        self.savedKeyOnVehicle = savedKeyOnVehicle
        self.authParameter = authParameter
        self.serialBytes = serialBytes
        let raw = String(decoding: serialBytes, as: UTF8.self).replacingOccurrences(of: "\u{0}", with: "")
        self.serial = raw.trimmingCharacters(in: .whitespaces).uppercased()
        guard serial.count == 14, serial.range(of: "^[A-Z0-9]{14}$", options: .regularExpression) != nil else {
            throw NinebotError.validation("车辆未返回有效的 14 字节 SN: \(serial)")
        }
    }
}

public struct TftWifiInfo: Equatable {
    public let ssid: String
    public let password: String
    public let ip: String
    public let otaPort: Int

    public init(ssid: String, password: String, ip: String, otaPort: Int) {
        self.ssid = ssid
        self.password = password
        self.ip = ip
        self.otaPort = otaPort
    }
}

public enum NinebotText {
    /// Normalises a candidate SN: drops NUL padding, trims, upper-cases and
    /// requires exactly 14 `[A-Z0-9]` characters (Android's `[A-Z0-9]{14}` rule).
    public static func normalizedSerial(_ raw: [UInt8]) -> String? {
        var text = ""
        for byte in raw where byte != 0 {
            text.append(Character(UnicodeScalar(byte)))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard trimmed.count == 14,
              trimmed.range(of: "^[A-Z0-9]{14}$", options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }

    /// Resolves the vehicle SN from the 0x5B handshake reply.
    ///
    /// The Android app reads it at `frame[23..<37]` and fails hard when it is
    /// not a valid 14-character SN. Real dashboards do not always honour that
    /// layout: some truncate the reply before the SN segment, and Ninebot BLE
    /// advertisements carry the SN as the device name (e.g. `23DAB2611J4580`).
    /// Resolution order: documented offset → scan the reply → advertised name.
    public static func resolveSerial(responseFrame: [UInt8], deviceName: String) -> (bytes: [UInt8], source: String)? {
        if responseFrame.count >= 37, let serial = normalizedSerial(Array(responseFrame[23..<37])) {
            return (Array(serial.utf8), "0x5B 应答")
        }
        if let serial = scannedSerial(responseFrame) {
            return (Array(serial.utf8), "0x5B 应答内扫描")
        }
        if let serial = normalizedSerial(Array(deviceName.utf8)) {
            return (Array(serial.utf8), "蓝牙广播名")
        }
        return nil
    }

    /// Scans from just before the documented SN offset so a ±2 byte shift
    /// caused by a trailer-length mismatch still resolves. The auth parameter
    /// (`frame[7..<23]`) is deliberately excluded: it is random data, but a
    /// scanner that starts inside it could mistake an ASCII-looking run for an SN.
    private static func scannedSerial(_ frame: [UInt8]) -> String? {
        guard frame.count >= 35 else { return nil }
        var run = [UInt8]()
        for index in 21..<frame.count {
            let byte = frame[index]
            let isAlphanumeric = (0x30...0x39).contains(byte)
                || (0x41...0x5A).contains(byte)
                || (0x61...0x7A).contains(byte)
            if isAlphanumeric {
                run.append(byte)
                if run.count > 14 { run.removeFirst() }
                if run.count == 14, let serial = normalizedSerial(run) {
                    return serial
                }
            } else {
                run.removeAll(keepingCapacity: true)
            }
        }
        return nil
    }

    public static func trimNullAscii(_ raw: [UInt8]) -> String {
        guard !raw.isEmpty else { return "" }
        var end = raw.count
        if let zero = raw.firstIndex(of: 0) { end = zero }
        let text = String(decoding: raw[0..<end], as: UTF8.self)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseIPv4(_ raw: [UInt8]) -> String? {
        guard raw.count >= 4 else { return nil }
        let b0 = Int(raw[0]), b1 = Int(raw[1]), b2 = Int(raw[2]), b3 = Int(raw[3])
        if b0 == 0 && b1 == 0 && b2 == 0 && b3 == 0 { return "0.0.0.0" }
        let forwardIsPrivate = (b0 == 192 && b1 == 168) || b0 == 10 || (b0 == 172 && b1 >= 16 && b1 <= 31)
        let reverseIsPrivate = (b3 == 192 && b2 == 168) || b3 == 10 || (b3 == 172 && b2 >= 16 && b2 <= 31)
        if forwardIsPrivate || !reverseIsPrivate {
            return "\(b0).\(b1).\(b2).\(b3)"
        }
        return "\(b3).\(b2).\(b1).\(b0)"
    }
}
