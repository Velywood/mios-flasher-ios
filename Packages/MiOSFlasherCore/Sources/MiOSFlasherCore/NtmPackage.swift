import Foundation

/// `.ntm` external theme container (`NTM1`, ABI 1, 854x480 canvas).
public struct NtmPackage {
    public static let magic: UInt32 = 0x314D_544E   // "NTM1"
    public static let maxBytes = 1_048_576
    public static let headerSize = 128
    public static let abiVersion = 1
    public static let canvasWidth = 854
    public static let canvasHeight = 480

    public let slugBytes20: [UInt8]
    public let slug: String
    public let title: String
    public let totalBytes: Int
    public let flags: Int32
    public let fullCrc32: UInt32

    public var displayLabel: String { "\(title) (\(slug))" }

    public static func validate(_ data: [UInt8]) throws -> NtmPackage {
        guard data.count >= headerSize else {
            throw NinebotError.validation("文件过小，不是有效 .ntm 主题包")
        }
        guard data.count <= maxBytes else {
            throw NinebotError.validation("主题包超过 1024 KB (1 MB) 上限")
        }
        guard data.u32le(at: 0) == magic else {
            throw NinebotError.validation("魔数不匹配 (非 NTM1 主题包)")
        }
        let headerSizeField = data.u16le(at: 4)
        let abi = data.u16le(at: 6)
        let declaredBytes = Int(data.u32le(at: 8))
        let payloadCrc = data.u32le(at: 12)
        let headerCrc = data.u32le(at: 16)
        let canvasW = data.u16le(at: 20)
        let canvasH = data.u16le(at: 22)
        let flags = data.i32le(at: 24)

        guard headerSizeField == headerSize, abi == abiVersion else {
            throw NinebotError.validation("不支持的 NTM 版本: abi=\(abi)")
        }
        guard declaredBytes == data.count else {
            throw NinebotError.validation("文件长度不匹配 (\(data.count) vs \(declaredBytes))")
        }
        guard canvasW == NtmPackage.canvasWidth, canvasH == NtmPackage.canvasHeight else {
            throw NinebotError.validation("分辨率不匹配 (\(canvasW)x\(canvasH)，需要 854x480)")
        }
        var headerForCrc = Array(data[0..<headerSize])
        for index in 16..<20 { headerForCrc[index] = 0 }
        guard CRC32.checksum(headerForCrc) == headerCrc else {
            throw NinebotError.validation("主题包头 CRC32 校验失败")
        }
        guard CRC32.checksum(data, offset: headerSize, length: data.count - headerSize) == payloadCrc else {
            throw NinebotError.validation("主题包数据载荷 CRC32 校验失败")
        }

        let slugRaw = Array(data[28..<48])
        guard let slug = boundedCString(slugRaw, requireNonEmpty: true) else {
            throw NinebotError.validation("主题 slug 缺失 NUL 结束符或为空")
        }
        let titleText = boundedCString(Array(data[48..<80]), requireNonEmpty: false)
        let title = (titleText == nil || titleText!.isEmpty) ? slug : titleText!

        var slug20 = [UInt8](repeating: 0, count: 20)
        let slugUtf8 = [UInt8](slug.utf8)
        for index in 0..<Swift.min(19, slugUtf8.count) {
            slug20[index] = slugUtf8[index]
        }

        return NtmPackage(slugBytes20: slug20,
                          slug: slug,
                          title: title,
                          totalBytes: data.count,
                          flags: flags,
                          fullCrc32: CRC32.checksum(data))
    }

    private static func boundedCString(_ bytes: [UInt8], requireNonEmpty: Bool) -> String? {
        guard let end = bytes.firstIndex(of: 0) else { return nil }
        let text = String(decoding: bytes[0..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if requireNonEmpty && text.isEmpty { return nil }
        return text
    }
}
