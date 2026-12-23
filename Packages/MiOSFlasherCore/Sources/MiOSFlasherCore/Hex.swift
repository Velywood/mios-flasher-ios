import Foundation

public enum Hex {
    public static func decode(_ string: String) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            if let byte = UInt8(string[index..<next], radix: 16) {
                out.append(byte)
            }
            index = next
        }
        return out
    }

    public static func encode(_ bytes: [UInt8], upperCase: Bool = false) -> String {
        let format = upperCase ? "%02X" : "%02x"
        var out = ""
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out += String(format: format, byte)
        }
        return out
    }

    public static func encode(_ data: Data, upperCase: Bool = false) -> String {
        return encode([UInt8](data), upperCase: upperCase)
    }
}

public extension Array where Element == UInt8 {
    var data: Data { Data(self) }

    func u16le(at offset: Int) -> Int {
        guard offset + 1 < count else { return 0 }
        return Int(self[offset]) | (Int(self[offset + 1]) << 8)
    }

    func i32le(at offset: Int) -> Int32 {
        guard offset + 3 < count else { return 0 }
        let value = UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
        return Int32(bitPattern: value)
    }

    func u32le(at offset: Int) -> UInt32 {
        return UInt32(bitPattern: i32le(at: offset))
    }

    func i32be(at offset: Int) -> Int32 {
        guard offset + 3 < count else { return 0 }
        let value = (UInt32(self[offset]) << 24)
            | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8)
            | UInt32(self[offset + 3])
        return Int32(bitPattern: value)
    }

    func slice(_ range: Range<Int>) -> [UInt8] {
        let lower = Swift.max(0, range.lowerBound)
        let upper = Swift.min(count, range.upperBound)
        guard lower < upper else { return [] }
        return Array(self[lower..<upper])
    }
}

public enum LE {
    public static func u32(_ value: Int) -> [UInt8] {
        let v = UInt32(truncatingIfNeeded: value)
        return [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    public static func u16(_ value: Int) -> [UInt8] {
        let v = UInt16(truncatingIfNeeded: value)
        return [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
    }
}
