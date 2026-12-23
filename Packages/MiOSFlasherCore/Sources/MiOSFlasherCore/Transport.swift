import Foundation

/// Byte-stream link used by the TFT Wi-Fi firmware OTA (TCP 16868).
/// Implementations may buffer internally: `flush()` must push everything out.
public protocol OtaLink: AnyObject {
    var label: String { get }
    func write(_ bytes: [UInt8]) throws
    func flush() throws
    /// Returns whatever bytes arrived, or `nil` when the timeout elapsed with
    /// no data. Returning an empty array is treated like `nil`.
    func read(timeout: TimeInterval) throws -> [UInt8]?
    func close()
}

/// Request/response channel used by the theme service (MTH1 over TCP or UDP
/// port 16869). Each `exchange` sends one complete MTH1 packet and returns one
/// validated response packet of at least 24 bytes.
public protocol RpcChannel: AnyObject {
    var label: String { get }
    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8]
    /// Sends `packet` and returns the first response whose MTH1 header matches
    /// `expectingOp | 0x80` **and** `reqId`. Packets that do not match are
    /// discarded and reading continues until `timeout` elapses — the Android
    /// UDP receive loop does exactly this, and it is what keeps a stale or
    /// injected dashboard packet from failing an otherwise healthy exchange.
    func exchange(_ packet: [UInt8], timeout: TimeInterval, expectingOp: UInt8, reqId: UInt32) throws -> [UInt8]
    func close()
}

public extension RpcChannel {
    /// Transports that cannot filter (in-memory fakes) fall back to a plain exchange.
    func exchange(_ packet: [UInt8], timeout: TimeInterval, expectingOp: UInt8, reqId: UInt32) throws -> [UInt8] {
        try exchange(packet, timeout: timeout)
    }
}

/// MTH1 response header helpers shared by every transport.
public enum MthHeader {
    public static func matches(_ response: [UInt8], op: UInt8, reqId: UInt32) -> Bool {
        guard response.count >= 24 else { return false }
        return response.u32le(at: 0) == MthClient.magic
            && response[4] == 1
            && response[5] == (op | 0x80)
            && response.u32le(at: 8) == reqId
    }

    /// COMMIT / SELECT / DELETE touch Flash and may take seconds.
    public static func isFlashOp(_ op: UInt8) -> Bool {
        let base = op & 0x7F
        return base == MthClient.Op.commit.rawValue
            || base == MthClient.Op.select.rawValue
            || base == MthClient.Op.delete.rawValue
    }
}

/// Thrown when the link dies during COMMIT: the dashboard may already have
/// written the slot, so the client must not blindly ABORT it.
public struct MthIndeterminateCommitError: LocalizedError {
    public let slot: Int
    public init(slot: Int) { self.slot = slot }
    public var errorDescription: String? {
        "提交阶段链路断开，无法确认槽位 #\(slot) 是否已写入 Flash，请重连后刷新目录核对"
    }
}

public enum MthStatus: Int {
    case ok = 0
    case badRequest = 1
    case moving = 2
    case full = 3
    case io = 4
    case crc = 5
    case badNtm = 6
    case busyOta = 7
    case noSpace = 8
    case noMem = 9

    var isFatal: Bool {
        switch self {
        case .moving, .full, .badNtm, .busyOta, .noSpace, .noMem: return true
        default: return false
        }
    }

    var message: String {
        switch self {
        case .ok: return "成功"
        case .moving: return "车速未归零 (>0.5 km/h)，行车安全锁已拦截主题写入"
        case .full: return "/data/mios 主题槽位已满 (最多 8 个)，请先删除旧主题"
        case .io: return "车机 /data 分区读写失败"
        case .crc: return "传输 CRC32 校验失败"
        case .badNtm: return "车机拒绝了该主题包 (NTM1 格式或指令越界校验未通过)"
        case .busyOta: return "车机正在升级固件，暂不可上传主题"
        case .noSpace: return "车机 /data 分区剩余空间不足 (ENOSPC)，请删除旧主题或清理残留后重试"
        case .noMem: return "车机运行内存不足 (status=9)，请退出设置/音乐等卡片返回主仪表，或重启车机后再试"
        case .badRequest: return "车机返回请求错误 (status=1)"
        }
    }
}

public struct MthStatusError: LocalizedError {
    public let status: Int
    public let responseSlot: Int
    public let responseOffset: Int

    public init(status: Int, responseSlot: Int, responseOffset: Int) {
        self.status = status
        self.responseSlot = responseSlot
        self.responseOffset = responseOffset
    }

    public var mthStatus: MthStatus { MthStatus(rawValue: status) ?? .badRequest }

    public var errorDescription: String? {
        return mthStatus.message + " (status=\(status), slot=\(responseSlot), offset=\(responseOffset))"
    }
}
