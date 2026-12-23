import Foundation

/// Very small read-only ZIP reader: enough to walk the central directory of the
/// firmware OTA container and pull individual entries out (stored or deflated).
public struct ZipArchive {
    public struct Entry {
        public let name: String
        public let method: Int
        public let compressedSize: Int
        public let uncompressedSize: Int
        public let crc32: UInt32
        public let localHeaderOffset: Int
    }

    public enum Failure: LocalizedError {
        case notAZip
        case badEntry(String)
        case unsupportedCompression(Int)
        case sizeMismatch(String)

        public var errorDescription: String? {
            switch self {
            case .notAZip: return "不是有效的 ZIP 归档"
            case .badEntry(let name): return "ZIP 条目损坏: \(name)"
            case .unsupportedCompression(let method): return "不支持的 ZIP 压缩方式: \(method)"
            case .sizeMismatch(let name): return "ZIP 条目解压尺寸不符: \(name)"
            }
        }
    }

    public let bytes: [UInt8]
    public let entries: [Entry]

    public init(_ bytes: [UInt8]) throws {
        self.bytes = bytes
        guard bytes.count > 22 else { throw Failure.notAZip }
        // Locate End Of Central Directory (max comment length 65535).
        var eocd = -1
        let lowest = Swift.max(0, bytes.count - 22 - 65535)
        var cursor = bytes.count - 22
        while cursor >= lowest {
            if bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B, bytes[cursor + 2] == 0x05, bytes[cursor + 3] == 0x06 {
                eocd = cursor
                break
            }
            cursor -= 1
        }
        guard eocd >= 0 else { throw Failure.notAZip }
        let entryCount = bytes.u16le(at: eocd + 10)
        let directoryOffset = Int(bytes.u32le(at: eocd + 16))
        guard directoryOffset > 0 && directoryOffset < bytes.count else { throw Failure.notAZip }

        var parsed = [Entry]()
        var position = directoryOffset
        for _ in 0..<entryCount {
            guard position + 46 <= bytes.count,
                  bytes[position] == 0x50, bytes[position + 1] == 0x4B,
                  bytes[position + 2] == 0x01, bytes[position + 3] == 0x02 else {
                throw Failure.notAZip
            }
            let method = bytes.u16le(at: position + 10)
            let crc = bytes.u32le(at: position + 16)
            let compressedSize = Int(bytes.u32le(at: position + 20))
            let uncompressedSize = Int(bytes.u32le(at: position + 24))
            let nameLength = bytes.u16le(at: position + 28)
            let extraLength = bytes.u16le(at: position + 30)
            let commentLength = bytes.u16le(at: position + 32)
            let localOffset = Int(bytes.u32le(at: position + 42))
            let nameBytes = bytes.slice((position + 46)..<(position + 46 + nameLength))
            let name = String(decoding: nameBytes, as: UTF8.self)
            let isDirectory = name.hasSuffix("/")
            if !isDirectory {
                parsed.append(Entry(name: name,
                                    method: method,
                                    compressedSize: compressedSize,
                                    uncompressedSize: uncompressedSize,
                                    crc32: crc,
                                    localHeaderOffset: localOffset))
            }
            position += 46 + nameLength + extraLength + commentLength
        }
        entries = parsed
    }

    public func entry(named name: String) -> Entry? {
        return entries.first { $0.name == name }
    }

    public func extract(_ entry: Entry) throws -> [UInt8] {
        let local = entry.localHeaderOffset
        guard local + 30 <= bytes.count,
              bytes[local] == 0x50, bytes[local + 1] == 0x4B,
              bytes[local + 2] == 0x03, bytes[local + 3] == 0x04 else {
            throw Failure.badEntry(entry.name)
        }
        let nameLength = bytes.u16le(at: local + 26)
        let extraLength = bytes.u16le(at: local + 28)
        let dataStart = local + 30 + nameLength + extraLength
        guard dataStart + entry.compressedSize <= bytes.count else {
            throw Failure.badEntry(entry.name)
        }
        let raw = bytes.slice(dataStart..<(dataStart + entry.compressedSize))
        let output: [UInt8]
        switch entry.method {
        case 0:
            output = raw
        case 8:
            output = try Inflate.decompress(raw, expectedSize: entry.uncompressedSize)
        default:
            throw Failure.unsupportedCompression(entry.method)
        }
        guard output.count == entry.uncompressedSize else {
            throw Failure.sizeMismatch(entry.name)
        }
        return output
    }
}
