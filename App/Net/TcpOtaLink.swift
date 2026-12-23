import Foundation
import MiOSFlasherCore

/// `OtaLink` for the dashboard firmware service (TCP 16868).
final class TcpOtaLink: OtaLink {
    private let channel: NWChannel
    private var pending = Data()

    var label: String { channel.label }

    init(host: String, port: UInt16) {
        channel = NWChannel(host: host, port: port)
    }

    func open(timeout: TimeInterval = 4.5) throws {
        try channel.open(timeout: timeout)
    }

    func write(_ bytes: [UInt8]) throws {
        pending.append(contentsOf: bytes)
        // Keep the pipe busy during a 4 MB flash: one send per 32 KB is much
        // cheaper than one send per 137-byte frame.
        if pending.count >= 32768 {
            try flush()
        }
    }

    func flush() throws {
        guard !pending.isEmpty else { return }
        let payload = pending
        pending.removeAll(keepingCapacity: true)
        try channel.send(payload)
    }

    func read(timeout: TimeInterval) throws -> [UInt8]? {
        guard let data = try channel.readAvailable(timeout: timeout) else { return nil }
        return [UInt8](data)
    }

    func close() {
        channel.close()
    }
}
