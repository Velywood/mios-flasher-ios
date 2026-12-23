import Foundation
import Darwin

/// Wi-Fi 接口状态读取。TCP/UDP 传输统一由 NWChannel 内的 BSD Socket 完成。
enum NetworkInfo {

    /// Wi-Fi（en0）当前的 IPv4 地址；没连 Wi-Fi 或 DHCP 没完成时为 nil。
    static func wifiIPv4Address() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let head = addrs else { return nil }
        defer { freeifaddrs(head) }
        var current: UnsafeMutablePointer<ifaddrs>? = head
        while let item = current {
            defer { current = item.pointee.ifa_next }
            let ifa = item.pointee
            guard let address = ifa.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let name = ifa.ifa_name, String(cString: name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            var socketAddress = address.pointee
            if getnameinfo(&socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size),
                           &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }

    /// 两个 IPv4 是否同 /24 网段（车机热点网段）。
    static func sameSubnet(_ a: String, _ b: String) -> Bool {
        let pa = a.split(separator: "."), pb = b.split(separator: ".")
        guard pa.count == 4, pb.count == 4 else { return false }
        return pa[0...2] == pb[0...2]
    }
}
