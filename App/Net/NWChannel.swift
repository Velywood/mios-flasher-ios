import Foundation
import Darwin
import MiOSFlasherCore

/// 阻塞式 BSD Socket 通道（保留旧类名，避免上层刷机/RPC 代码改动）。
///
/// 车机热点下 Network.framework 的 requiredInterfaceType=.wifi 曾在 en0 已拿到
/// 192.168.1.3 时仍报 ENETUNREACH。可用参考 IPA 使用 getaddrinfo + socket +
/// 非阻塞 connect + poll + getsockopt(SO_ERROR)，这里与其保持一致，不绑定接口。
final class NWChannel {
    enum Failure: LocalizedError {
        case notReady(String)
        case closed
        case timeout(String)
        case underlying(String)

        var errorDescription: String? {
            switch self {
            case .notReady(let detail):
                return "无法连接 \(detail)。请确认已连接车机热点，并允许本 App 使用「本地网络」。"
            case .closed: return "连接已被车机关闭"
            case .timeout(let reason): return "等待车机应答超时 (\(reason))"
            case .underlying(let message): return "网络错误: \(message)"
            }
        }
    }

    let host: String
    let port: UInt16
    private let isDatagram: Bool
    private let stateLock = NSLock()
    private var socketFD: Int32 = -1
    private var buffer = Data()

    init(host: String, port: UInt16, useUDP: Bool = false) {
        self.host = host
        self.port = port
        self.isDatagram = useUDP
    }

    deinit { close() }

    var label: String { "\(isDatagram ? "UDP" : "TCP") \(port) [BSD]" }

    /// getaddrinfo → socket → O_NONBLOCK → connect → poll → SO_ERROR。
    func open(timeout: TimeInterval) throws {
        stateLock.lock()
        let alreadyOpen = socketFD >= 0
        stateLock.unlock()
        if alreadyOpen { return }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = isDatagram ? SOCK_DGRAM : SOCK_STREAM
        hints.ai_protocol = isDatagram ? IPPROTO_UDP : IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        let gai = getaddrinfo(host, String(port), &hints, &result)
        guard gai == 0, let first = result else {
            throw Failure.notReady("\(host):\(port) — BSD getaddrinfo: \(String(cString: gai_strerror(gai)))")
        }
        defer { freeaddrinfo(first) }

        let deadline = Date().addingTimeInterval(timeout)
        var lastError = "没有可用地址"
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            defer { current = info.pointee.ai_next }
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else {
                lastError = NWChannel.errnoDescription(errno)
                continue
            }

            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                lastError = NWChannel.errnoDescription(errno)
                Darwin.close(fd)
                continue
            }

            let rc = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if rc == 0 {
                adopt(fd)
                return
            }
            let connectError = errno
            if connectError == EINPROGRESS || connectError == EWOULDBLOCK {
                do {
                    try wait(fd: fd, events: Int16(POLLOUT), deadline: deadline)
                    var socketError: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
                        throw Failure.underlying("getsockopt: \(NWChannel.errnoDescription(errno))")
                    }
                    if socketError == 0 {
                        adopt(fd)
                        return
                    }
                    lastError = NWChannel.errnoDescription(socketError)
                } catch {
                    lastError = error.localizedDescription
                }
            } else {
                lastError = NWChannel.errnoDescription(connectError)
            }
            Darwin.close(fd)
            if Date() >= deadline { break }
        }
        throw Failure.notReady("\(host):\(port) — BSD Socket: \(lastError)")
    }

    private func adopt(_ fd: Int32) {
        stateLock.lock()
        socketFD = fd
        stateLock.unlock()
    }

    private func descriptor() throws -> Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard socketFD >= 0 else { throw Failure.closed }
        return socketFD
    }

    func send(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let fd = try descriptor()
        let bytes = [UInt8](data)
        let deadline = Date().addingTimeInterval(10)
        var offset = 0
        while offset < bytes.count {
            let sent: Int = bytes.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
            }
            if sent > 0 {
                offset += sent
                if isDatagram && offset != bytes.count {
                    throw Failure.underlying("UDP 数据包只发送了 \(offset)/\(bytes.count) 字节")
                }
                continue
            }
            if sent == 0 { throw Failure.closed }
            let code = errno
            if code == EINTR { continue }
            if code == EAGAIN || code == EWOULDBLOCK {
                try wait(fd: fd, events: Int16(POLLOUT), deadline: deadline)
                continue
            }
            throw Failure.underlying("send: \(NWChannel.errnoDescription(code))")
        }
    }

    /// TCP 返回当前已到的字节；UDP 返回一个完整数据报。超时返回 nil。
    func readAvailable(timeout: TimeInterval) throws -> Data? {
        if !buffer.isEmpty {
            let out = buffer
            buffer.removeAll(keepingCapacity: true)
            return out
        }
        return try receiveSome(deadline: Date().addingTimeInterval(timeout))
    }

    func readExactly(_ count: Int, timeout: TimeInterval) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while buffer.count < count {
            guard let part = try receiveSome(deadline: deadline) else { break }
            buffer.append(part)
        }
        if buffer.count >= count {
            let out = buffer.prefix(count)
            buffer.removeFirst(count)
            return Data(out)
        }
        throw Failure.timeout("需要 \(count) 字节，只收到 \(buffer.count) 字节")
    }

    private func receiveSome(deadline: Date) throws -> Data? {
        let fd = try descriptor()
        while true {
            var bytes = [UInt8](repeating: 0, count: 65536)
            let received: Int = bytes.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, raw.count, 0)
            }
            if received > 0 { return Data(bytes.prefix(received)) }
            if received == 0 {
                if isDatagram { return Data() }
                throw Failure.closed
            }
            let code = errno
            if code == EINTR { continue }
            if code == EAGAIN || code == EWOULDBLOCK {
                if Date() >= deadline { return nil }
                do {
                    try wait(fd: fd, events: Int16(POLLIN), deadline: deadline)
                } catch let Failure.timeout(reason) {
                    _ = reason
                    return nil
                }
                continue
            }
            throw Failure.underlying("recv: \(NWChannel.errnoDescription(code))")
        }
    }

    private func wait(fd: Int32, events: Int16, deadline: Date) throws {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw Failure.timeout("BSD Socket 等待超时") }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let milliseconds = Int32(min(remaining * 1000, Double(Int32.max)).rounded(.up))
            let rc = poll(&descriptor, 1, milliseconds)
            if rc > 0 {
                if descriptor.revents & Int16(POLLNVAL) != 0 { throw Failure.closed }
                if descriptor.revents & (events | Int16(POLLERR | POLLHUP)) != 0 { return }
                continue
            }
            if rc == 0 { throw Failure.timeout("BSD Socket 等待超时") }
            if errno == EINTR { continue }
            throw Failure.underlying("poll: \(NWChannel.errnoDescription(errno))")
        }
    }

    static func errnoDescription(_ code: Int32) -> String {
        let text = String(cString: strerror(code))
        switch code {
        case EHOSTUNREACH: return "EHOSTUNREACH(\(code)) 无路由到主机"
        case ENETUNREACH: return "ENETUNREACH(\(code)) 网络不可达"
        case ENETDOWN: return "ENETDOWN(\(code)) 网络接口不可用"
        case ECONNREFUSED: return "ECONNREFUSED(\(code)) 车机拒绝连接（端口未监听）"
        case ETIMEDOUT: return "ETIMEDOUT(\(code)) 车机未应答"
        case EPERM: return "EPERM(\(code)) 系统策略拒绝（检查本地网络权限）"
        default: return "\(text) (errno=\(code))"
        }
    }

    func close() {
        stateLock.lock()
        let fd = socketFD
        socketFD = -1
        stateLock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }
}
