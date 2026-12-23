import Foundation

/// Minimal raw-DEFLATE (RFC 1951) decoder.
///
/// The TFT OTA package is a `D2X5` header followed by a ZIP archive whose
/// payload entries are deflated, so the firmware validator needs to inflate
/// them in order to verify the per-partition MD5 sums and the BES/A7 image
/// headers before anything is written to the dashboard.
public enum Inflate {
    public enum Failure: LocalizedError {
        case truncated
        case invalidCode
        case invalidDistance
        case invalidBlockType
        case invalidStoredLength

        public var errorDescription: String? {
            switch self {
            case .truncated: return "DEFLATE 数据被截断"
            case .invalidCode: return "DEFLATE 哈夫曼编码无效"
            case .invalidDistance: return "DEFLATE 回溯距离越界"
            case .invalidBlockType: return "DEFLATE 块类型无效"
            case .invalidStoredLength: return "DEFLATE 存储块长度校验失败"
            }
        }
    }

    struct BitReader {
        let data: [UInt8]
        var bytePosition = 0
        var bitPosition = 0

        mutating func bit() throws -> Int {
            guard bytePosition < data.count else { throw Failure.truncated }
            let value = (Int(data[bytePosition]) >> bitPosition) & 1
            bitPosition += 1
            if bitPosition == 8 {
                bitPosition = 0
                bytePosition += 1
            }
            return value
        }

        mutating func bits(_ count: Int) throws -> Int {
            var value = 0
            for index in 0..<count {
                value |= try bit() << index
            }
            return value
        }

        mutating func alignToByte() {
            if bitPosition != 0 {
                bitPosition = 0
                bytePosition += 1
            }
        }
    }

    struct Huffman {
        var counts: [Int]
        var symbols: [Int]

        static func build(_ lengths: [Int]) -> Huffman {
            var counts = [Int](repeating: 0, count: 16)
            for length in lengths where length > 0 {
                counts[length] += 1
            }
            var offsets = [Int](repeating: 0, count: 16)
            for length in 1..<15 {
                offsets[length + 1] = offsets[length] + counts[length]
            }
            var symbols = [Int](repeating: 0, count: lengths.count)
            for symbol in 0..<lengths.count where lengths[symbol] > 0 {
                let length = lengths[symbol]
                symbols[offsets[length]] = symbol
                offsets[length] += 1
            }
            return Huffman(counts: counts, symbols: symbols)
        }

        func decode(_ reader: inout BitReader) throws -> Int {
            var code = 0
            var first = 0
            var index = 0
            for length in 1...15 {
                code |= try reader.bit()
                let count = counts[length]
                if code - first < count {
                    let position = index + (code - first)
                    guard position < symbols.count else { throw Failure.invalidCode }
                    return symbols[position]
                }
                index += count
                first = (first + count) << 1
                code <<= 1
            }
            throw Failure.invalidCode
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
                                     35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
                                      3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
                                       257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
                                       8193, 12289, 16385, 24577]
    private static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
                                        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    public static func decompress(_ input: [UInt8], expectedSize: Int? = nil) throws -> [UInt8] {
        var reader = BitReader(data: input)
        var output = [UInt8]()
        if let expectedSize = expectedSize, expectedSize > 0 {
            output.reserveCapacity(expectedSize)
        }

        var finalBlock = false
        while !finalBlock {
            finalBlock = try reader.bit() == 1
            let blockType = try reader.bits(2)
            switch blockType {
            case 0:
                try copyStoredBlock(&reader, output: &output)
            case 1:
                let (literal, distance) = try fixedTables()
                try inflateBlock(&reader, output: &output, literalTree: literal, distanceTree: distance)
            case 2:
                let (literal, distance) = try dynamicTables(&reader)
                try inflateBlock(&reader, output: &output, literalTree: literal, distanceTree: distance)
            default:
                throw Failure.invalidBlockType
            }
        }
        return output
    }

    private static func copyStoredBlock(_ reader: inout BitReader, output: inout [UInt8]) throws {
        reader.alignToByte()
        guard reader.bytePosition + 4 <= reader.data.count else { throw Failure.truncated }
        let length = Int(reader.data[reader.bytePosition]) | (Int(reader.data[reader.bytePosition + 1]) << 8)
        let inverse = Int(reader.data[reader.bytePosition + 2]) | (Int(reader.data[reader.bytePosition + 3]) << 8)
        guard (length ^ 0xFFFF) == inverse else { throw Failure.invalidStoredLength }
        reader.bytePosition += 4
        guard reader.bytePosition + length <= reader.data.count else { throw Failure.truncated }
        output.append(contentsOf: reader.data[reader.bytePosition..<(reader.bytePosition + length)])
        reader.bytePosition += length
    }

    private static func inflateBlock(_ reader: inout BitReader,
                                     output: inout [UInt8],
                                     literalTree: Huffman,
                                     distanceTree: Huffman) throws {
        while true {
            let symbol = try literalTree.decode(&reader)
            if symbol < 256 {
                output.append(UInt8(symbol))
                continue
            }
            if symbol == 256 { return }
            let lengthIndex = symbol - 257
            guard lengthIndex < lengthBase.count else { throw Failure.invalidCode }
            var length = lengthBase[lengthIndex]
            let extraLengthBits = lengthExtra[lengthIndex]
            if extraLengthBits > 0 {
                length += try reader.bits(extraLengthBits)
            }
            let distanceSymbol = try distanceTree.decode(&reader)
            guard distanceSymbol < distanceBase.count else { throw Failure.invalidDistance }
            var distance = distanceBase[distanceSymbol]
            let extraDistanceBits = distanceExtra[distanceSymbol]
            if extraDistanceBits > 0 {
                distance += try reader.bits(extraDistanceBits)
            }
            guard distance > 0 && distance <= output.count else { throw Failure.invalidDistance }
            let start = output.count - distance
            for index in 0..<length {
                output.append(output[start + index])
            }
        }
    }

    private static func fixedTables() throws -> (Huffman, Huffman) {
        var literalLengths = [Int](repeating: 0, count: 288)
        for symbol in 0...143 { literalLengths[symbol] = 8 }
        for symbol in 144...255 { literalLengths[symbol] = 9 }
        for symbol in 256...279 { literalLengths[symbol] = 7 }
        for symbol in 280...287 { literalLengths[symbol] = 8 }
        let distanceLengths = [Int](repeating: 5, count: 32)
        return (Huffman.build(literalLengths), Huffman.build(distanceLengths))
    }

    private static func dynamicTables(_ reader: inout BitReader) throws -> (Huffman, Huffman) {
        let literalCount = try reader.bits(5) + 257
        let distanceCount = try reader.bits(5) + 1
        let codeLengthCount = try reader.bits(4) + 4

        var codeLengthLengths = [Int](repeating: 0, count: 19)
        for index in 0..<codeLengthCount {
            codeLengthLengths[codeLengthOrder[index]] = try reader.bits(3)
        }
        let codeLengthTree = Huffman.build(codeLengthLengths)

        let total = literalCount + distanceCount
        guard total <= 320 else { throw Failure.invalidCode }
        var lengths = [Int](repeating: 0, count: total)
        var index = 0
        while index < total {
            let symbol = try codeLengthTree.decode(&reader)
            if symbol < 16 {
                lengths[index] = symbol
                index += 1
            } else if symbol == 16 {
                guard index > 0 else { throw Failure.invalidCode }
                let repeatCount = try reader.bits(2) + 3
                let value = lengths[index - 1]
                for _ in 0..<repeatCount where index < total {
                    lengths[index] = value
                    index += 1
                }
            } else if symbol == 17 {
                let repeatCount = try reader.bits(3) + 3
                index += Swift.min(repeatCount, total - index)
            } else {
                let repeatCount = try reader.bits(7) + 11
                index += Swift.min(repeatCount, total - index)
            }
        }

        let literalLengths = Array(lengths[0..<literalCount])
        let distanceLengths = Array(lengths[literalCount..<total])
        return (Huffman.build(literalLengths), Huffman.build(distanceLengths))
    }
}
