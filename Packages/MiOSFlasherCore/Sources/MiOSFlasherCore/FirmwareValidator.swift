import Foundation

/// Mirrors the Android `validateTftOtaPackage()` gate: nothing is ever sent to
/// the dashboard unless the package is a plaintext `D2X5` container holding the
/// complete BES2003 A/B four-partition set with matching internal MD5 files.
public enum FirmwareValidator {
    public static let maxPackageBytes = 7_340_032
    public static let tft215FirmwareVersion: Int32 = 132_367 // 0x0002050F

    public struct PartitionInfo {
        public let name: String
        public let size: Int
        public let md5: [UInt8]
    }

    public struct PackageInfo {
        public let firmwareVersion: Int32
        public let totalBytes: Int
        public let md5: [UInt8]
        public let partitions: [PartitionInfo]
        public let versionLabel: String
    }

    private struct PartSpec {
        let name: String
        let maxBytes: Int
    }

    private static let parts: [PartSpec] = [
        PartSpec(name: "nuttx_ota.bin", maxBytes: 524_288),
        PartSpec(name: "nuttx_ap.bin", maxBytes: 2_621_440),
        PartSpec(name: "nuttx_a7.bin", maxBytes: 262_144),
        PartSpec(name: "nuttx_a7_psram_xip.bin", maxBytes: 4_718_592),
    ]

    private static let d2x5Magic: [UInt8] = [17, 34, 51, 68, 85, 102, 119, 0x88]

    public static func validate(_ data: [UInt8]) throws -> PackageInfo {
        guard data.count >= 256 else {
            throw NinebotError.validation("固件文件过小")
        }
        guard data.count <= maxPackageBytes else {
            throw NinebotError.validation("固件超过 AP 7.0 MiB 上限 (\(data.count) B)")
        }
        guard data[0] == 0x44, data[1] == 0x32, data[2] == 0x58, data[3] == 0x35 else {
            throw NinebotError.validation("拒绝刷入非 D2X5 格式固件（缺少 D2X5 128 字节头部）")
        }
        for index in 0..<d2x5Magic.count where data[4 + index] != d2x5Magic[index] {
            throw NinebotError.validation("拒绝刷入加密或损坏的 D2X5 头（必须是明文 D2X5 头）")
        }
        let headerLength = Int(data.i32be(at: 16))
        let firmwareVersion = data.i32be(at: 20)
        guard headerLength == 128, data.count > 132,
              data[128] == 0x50, data[129] == 0x4B, data[130] == 0x03, data[131] == 0x04 else {
            throw NinebotError.validation("D2X5 128 字节头之后不是有效的 ZIP 归档")
        }
        guard firmwareVersion == tft215FirmwareVersion else {
            throw NinebotError.validation(String(format: "拒绝刷入非 2.5.15 固件头 (D2X5 fwVer=0x%08X != 0x0002050F)", firmwareVersion))
        }

        let archive = try ZipArchive(Array(data[128..<data.count]))
        var limits = [String: Int]()
        for part in parts {
            limits[part.name] = part.maxBytes
            limits[part.name + ".md5"] = 16
        }

        var contents = [String: [UInt8]]()
        for entry in archive.entries {
            guard let limit = limits[entry.name] else {
                throw NinebotError.validation("固件包包含额外文件: \(entry.name)")
            }
            guard contents[entry.name] == nil else {
                throw NinebotError.validation("固件包包含重复文件: \(entry.name)")
            }
            guard entry.uncompressedSize <= limit else {
                throw NinebotError.validation("\(entry.name) 解压尺寸越界 (\(entry.uncompressedSize) B > \(limit) B)")
            }
            contents[entry.name] = try archive.extract(entry)
        }

        var partitions = [PartitionInfo]()
        for part in parts {
            guard let binary = contents[part.name], let digest = contents[part.name + ".md5"] else {
                throw NinebotError.validation("拒绝刷入不完整包：BES2003 A/B 切槽必须包含完整 4 分区及 .md5，缺少 \(part.name)")
            }
            guard binary.count >= 1024, binary.count <= part.maxBytes else {
                throw NinebotError.validation("\(part.name) 大小越界 (\(binary.count) B，Flash 分区上限 \(part.maxBytes) B)")
            }
            guard digest.count == 16 else {
                throw NinebotError.validation("\(part.name).md5 必须是 16 字节原始二进制摘要")
            }
            let actual = MD5Hash.hash(binary)
            guard actual == digest else {
                throw NinebotError.validation("\(part.name) 内部 MD5 校验不匹配，固件包已损坏！")
            }
            partitions.append(PartitionInfo(name: part.name, size: binary.count, md5: digest))
        }

        let ota = contents["nuttx_ota.bin"]!
        guard ota[0] == 28, ota[1] == 236, ota[2] == 87, ota[3] == 190, hasBesFooterMagic(ota) else {
            throw NinebotError.validation("nuttx_ota.bin 启动头或 BES 尾部魔数无效")
        }
        let ap = contents["nuttx_ap.bin"]!
        guard hasBesFooterMagic(ap) else {
            throw NinebotError.validation("nuttx_ap.bin BES 尾部魔数 (0xBE57341D) 无效")
        }
        let a7 = contents["nuttx_a7.bin"]!
        let a7HeaderLength = Int(a7.i32be(at: 0))
        guard a7HeaderLength + 4 == a7.count, a7HeaderLength % 4 == 0 else {
            throw NinebotError.validation("nuttx_a7.bin 长度头或 4 字节对齐无效 (\(a7HeaderLength)+4 != \(a7.count))")
        }
        let xip = contents["nuttx_a7_psram_xip.bin"]!
        guard xip.count >= 4_460_548 else {
            throw NinebotError.validation("A7 XIP 镜像不完整")
        }
        let xipHeaderLength = Int(xip.i32be(at: 0))
        guard xipHeaderLength + 4 == xip.count, xipHeaderLength % 4 == 0 else {
            throw NinebotError.validation("nuttx_a7_psram_xip.bin 长度头或 GPDMA 4 字节对齐无效")
        }
        let imageEndVA = 873_463_808 + xipHeaderLength
        let mmuRxEndVA = Int(xip.i32le(at: 1_393_436))
        let psramHeapStartVA = Int(xip.i32le(at: 87_200))
        guard mmuRxEndVA % 4096 == 0, mmuRxEndVA >= 877_924_352, mmuRxEndVA <= imageEndVA else {
            throw NinebotError.validation(String(format: "拒绝刷入：A7 MMU RX 边界异常 (0x%08X)", mmuRxEndVA))
        }
        guard psramHeapStartVA >= imageEndVA, psramHeapStartVA < 879_755_264 else {
            throw NinebotError.validation(String(format: "拒绝刷入：A7 PSRAM 堆起点 (0x%08X) 与代码/BSS 区间冲突", psramHeapStartVA))
        }
        let romfsOffset = 3_429_580
        guard romfsOffset + 512 <= xip.count else {
            throw NinebotError.validation("拒绝刷入：A7 内置 NSHInitVol ROMFS 越界")
        }
        let romfsMagic: [UInt8] = [45, 114, 111, 109, 49, 102, 115, 45] // "-rom1fs-"
        for index in 0..<romfsMagic.count where xip[romfsOffset + index] != romfsMagic[index] {
            throw NinebotError.validation("拒绝刷入：A7 内置 NSHInitVol (/etc) ROMFS 头部魔数损坏！")
        }
        var romfsSum: UInt32 = 0
        var wordIndex = 0
        while wordIndex < 512 {
            romfsSum = romfsSum &+ UInt32(bitPattern: xip.i32be(at: romfsOffset + wordIndex))
            wordIndex += 4
        }
        guard romfsSum == 0 else {
            throw NinebotError.validation(String(format: "拒绝刷入：A7 内置 NSHInitVol ROMFS 校验和损坏 (0x%08X)", romfsSum))
        }

        return PackageInfo(firmwareVersion: firmwareVersion,
                           totalBytes: data.count,
                           md5: MD5Hash.hash(data),
                           partitions: partitions,
                           versionLabel: dashVersion(firmwareVersion))
    }

    /// D2X5 stores the dashboard version as three bytes: major.minor.patch.
    private static func dashVersion(_ raw: Int32) -> String {
        let value = UInt32(bitPattern: raw)
        return "\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }

    private static func hasBesFooterMagic(_ image: [UInt8]) -> Bool {        let count = image.count
        guard count >= 16 else { return false }
        return image[count - 8] == 29 && image[count - 7] == 52 && image[count - 6] == 87 && image[count - 5] == 190
    }
}
