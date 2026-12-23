import Foundation
import CoreBluetooth
import MiOSFlasherCore

struct DiscoveredDevice: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int

    var modelName: String? { VehicleModelCatalog.displayName(serial: name) }
    var looksLikeNinebot: Bool { VehicleModelCatalog.looksLikeNinebotName(name) }
    var displayLabel: String {
        var label = name.isEmpty ? "(无名称)" : name
        if let model = modelName { label += " [\(model)]" }
        return label + "  \(rssi) dBm"
    }
}

/// BLE link + Ninebot Encryption2 session with the dashboard.
///
/// All state lives on a private serial queue; delegate callbacks are delivered
/// there by CoreBluetooth and every public method hops onto it.
final class VehicleSession: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let serviceNordic = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let txNordic = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let rxNordic = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    static let serviceNinebot = CBUUID(string: "6E400001-0000-0000-006E-696E65626F74")
    static let txNinebot = CBUUID(string: "6E400002-0000-0000-006E-696E65626F74")
    static let rxNinebot = CBUUID(string: "6E400003-0000-0000-006E-696E65626F74")

    /// 认证/配对帧的目标板地址。
    ///
    /// 安卓原版把这三帧写死成 `5A A5 <len> 3E 04 <cmd> 00 <payload>`：
    /// 源 = 0x3E（手机），目标 = 0x04（车机认证端点），cmd 字段放 0x5B/0x5C/0x5D，
    /// index 字段恒为 0。应答里 `frame[3] == 4 && frame[5] == 0x5B/0x5C/0x5D` 与之对应。
    /// 之前这里误把参数传成 `dst: srcApp, cmd: 0x04, index: 0x5D`，发出去的帧是
    /// `5A A5 <len> 3E 3E 04 5D ...`（目标指向手机自己），车机直接忽略，
    /// 表现为配对和认证一律超时。
    static let authBoard: UInt8 = 0x04

    var onLog: ((String) -> Void)?
    var onDevices: (([DiscoveredDevice]) -> Void)?
    var onStatus: ((String) -> Void)?
    var onStateChange: ((String) -> Void)?
    var onIdentity: ((VehicleIdentity) -> Void)?
    var onAuthenticated: (() -> Void)?
    var onDisconnected: ((String) -> Void)?
    var onBluetoothState: ((CBManagerState) -> Void)?

    private let queue = DispatchQueue(label: "mios.vehicle.session")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var encryption: NinebotEncryption2?
    private var counter = 2
    private var highestReceived = -1
    private var rxBuffer = [UInt8]()
    private var deviceName = ""
    private var discoveryWatchdog: DispatchWorkItem?
    private var discoveryAttempts = 0
    private var maxWriteLength = 180
    private var scanWanted = false
    private var scanStopWork: DispatchWorkItem?
    private var deviceFlushWork: DispatchWorkItem?
    private var devices: [UUID: DiscoveredDevice] = [:]

    private struct PendingRequest {
        let predicate: ([UInt8]) -> Bool
        let initial: Bool
        let failSafeAuth: Bool
        let disconnectOnTimeout: Bool
        let interim: (([UInt8]) -> Void)?
        let continuation: CheckedContinuation<[UInt8], Error>
        var timeoutItem: DispatchWorkItem?
    }

    private var pending: PendingRequest?
    private var writeCompletion: ((Error?) -> Void)?
    private var readyContinuation: (() -> Void)?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var connectWatchdog: DispatchWorkItem?

    var isAuthenticated = false
    private(set) var identity: VehicleIdentity?

    // MARK: - Lifecycle

    func start() {
        queue.async {
            guard self.central == nil else { return }
            self.central = CBCentralManager(delegate: self, queue: self.queue, options: [CBCentralManagerOptionShowPowerAlertKey: true])
        }
    }

    func startScan() {
        queue.async {
            self.scanWanted = true
            self.deviceFlushWork?.cancel()
            self.deviceFlushWork = nil
            self.devices.removeAll()
            self.onDevices?([])
            self.beginScanIfPossible()
            self.scanStopWork?.cancel()
            let stop = DispatchWorkItem { [weak self] in self?.stopScan() }
            self.scanStopWork = stop
            self.queue.asyncAfter(deadline: .now() + 12, execute: stop)
        }
    }

    func stopScan() {
        queue.async {
            self.scanWanted = false
            self.central?.stopScan()
            self.deviceFlushWork?.cancel()
            self.deviceFlushWork = nil
            let sorted = self.devices.values.sorted { $0.rssi > $1.rssi }
            self.onDevices?(sorted)
            self.onLog?("BLE 扫描已停止，共发现 \(self.devices.count) 台设备")
        }
    }

    private func beginScanIfPossible() {
        guard let central = central, central.state == .poweredOn, scanWanted else { return }
        if central.isScanning { return }
        onStatus?("正在扫描附近九号车辆...")
        onLog?("开始 BLE 扫描...")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func disconnect() {
        queue.async {
            self.connectWatchdog?.cancel()
            self.connectWatchdog = nil
            if let continuation = self.connectContinuation {
                self.connectContinuation = nil
                continuation.resume(throwing: NinebotError.transport("已取消连接"))
            }
            self.failPending(NinebotError.transport("蓝牙连接已断开"))
            if let peripheral = self.peripheral {
                self.central?.cancelPeripheralConnection(peripheral)
            }
            self.resetLink()
            self.onDisconnected?("已断开车辆连接")
        }
    }

    private func resetLink() {
        peripheral = nil
        tx = nil
        rx = nil
        rxBuffer.removeAll()
        isAuthenticated = false
        identity = nil
        encryption = nil
        counter = 2
        highestReceived = -1
    }

    // MARK: - Connect

    /// Establishes the GATT link; the vehicle identity is delivered through
    /// `onIdentity` once the Encryption2 handshake finishes.
    func connect(_ device: DiscoveredDevice) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let central = self.central else {
                    continuation.resume(throwing: NinebotError.transport("蓝牙尚未初始化"))
                    return
                }
                guard central.state == .poweredOn else {
                    continuation.resume(throwing: NinebotError.transport("请先打开手机蓝牙"))
                    return
                }
                guard let peripheral = central.retrievePeripherals(withIdentifiers: [device.id]).first else {
                    continuation.resume(throwing: NinebotError.transport("设备已不可见，请重新扫描"))
                    return
                }
                self.scanWanted = false
                central.stopScan()
                self.connectContinuation = continuation
                self.deviceName = device.name
                self.rxBuffer.removeAll()
                self.counter = 2
                self.highestReceived = -1
                self.isAuthenticated = false
                self.peripheral = peripheral
                peripheral.delegate = self
                self.onStatus?("正在建立 BLE 连接...")
                self.onLog?("selected=\(device.name) id=\(device.id.uuidString.prefix(8))")
                // CoreBluetooth 的 connect 没有超时回调：设备休眠/离开范围时会一直挂着。
                self.connectWatchdog?.cancel()
                let watchdog = DispatchWorkItem { [weak self] in
                    guard let self = self,
                          self.connectContinuation != nil,
                          self.peripheral?.identifier == device.id else { return }
                    self.connectContinuation = nil
                    self.connectWatchdog = nil
                    if let peripheral = self.peripheral {
                        self.central?.cancelPeripheralConnection(peripheral)
                    }
                    self.resetLink()
                    self.onLog?("[ERR] GATT 连接超时（12 秒），已取消等待")
                    self.onDisconnected?("GATT 连接超时，请靠近仪表后重试")
                }
                self.connectWatchdog = watchdog
                self.queue.asyncAfter(deadline: .now() + 12, execute: watchdog)
                central.connect(peripheral, options: nil)
            }
        }
    }

    // MARK: - Handshake

    private func startHandshake() {
        guard !deviceName.isEmpty else {
            fail("蓝牙广播名称为空，无法派生 Encryption2 初始密钥")
            return
        }
        encryption = NinebotEncryption2(bluetoothName: deviceName)
        onStatus?("通道就绪，正在读取车辆 SN 与身份...")
        Task { [weak self] in
            guard let self = self else { return }
            do {
                let identity = try await self.precomm()
                self.queue.async {
                    self.identity = identity
                    self.onIdentity?(identity)
                    self.onLog?("识别车辆 SN=\(identity.serial) savedKey=\(identity.savedKeyOnVehicle)")
                }
            } catch {
                self.queue.async {
                    self.fail(error.localizedDescription)
                }
            }
        }
    }

    /// 0x5B 握手：最多 3 次。
    ///
    /// Android 只读 `frame[23..<37]` 且要求 14 位 `[A-Z0-9]`，否则直接抛
    /// 「车辆未返回有效的 14 字节 SN」。实测仪表的应答并不总是这个布局
    /// （SN 段可能缺失或整体错位），所以这里放宽谓词到 23 字节以上，
    /// 交给 `VehicleIdentity.make` 依次按 文档偏移 → 帧内扫描 → 蓝牙广播名 解析。
    func precomm() async throws -> VehicleIdentity {
        var lastError: Error = NinebotError.timeout("BLE 握手超时")
        for attempt in 1...3 {
            do {
                let frame = try await perform(timeout: 6, initial: true, failSafeAuth: true,
                                              predicate: { $0.count >= 23 && $0[3] == 4 && $0[5] == 91 },
                                              interim: nil) {
                    try self.sendInitial(Hex.decode("5AA5003E045B00"))
                }
                onLog?("[0x5B] 第 \(attempt) 次应答 \(frame.count) B: \(Hex.encode(frame))")
                let made = try VehicleIdentity.make(savedKeyOnVehicle: frame[6] != 0,
                                                    authParameter: Array(frame[7..<23]),
                                                    responseFrame: frame,
                                                    deviceName: self.deviceName)
                onLog?("SN=\(made.identity.serial) 来源=\(made.source) savedKey=\(made.identity.savedKeyOnVehicle)")
                return made.identity
            } catch {
                lastError = error
                onLog?("[WARN] 握手第 \(attempt)/3 次失败: \(error.localizedDescription)")
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
        }
        throw lastError
    }

    func login(identity: VehicleIdentity, key: [UInt8]) async throws {
        guard identity.savedKeyOnVehicle else {
            throw NinebotError.transport("车辆未保存 BLE 密钥，请先点击「临时配对」")
        }
        guard let encryption = encryption else { throw NinebotError.transport("加密通道未初始化") }
        onStatus?("正在使用本机已存密钥认证...")
        try encryption.establish(password16: key, auth16: identity.authParameter)
        counter = 2
        highestReceived = -1
        try await authenticate(identity: identity, isAutoLogin: true)
    }

    func pair(identity: VehicleIdentity) async throws -> [UInt8] {
        guard let encryption = encryption else { throw NinebotError.transport("加密通道未初始化") }
        var secret = NinebotEncryption2.randomBytes(32)
        counter = 2
        highestReceived = -1

        if identity.savedKeyOnVehicle {
            // 保留安卓原流程，用于重新配对已经存过密钥的车辆。
            try encryption.establish(password16: Array(secret[0..<16]), auth16: identity.authParameter)
            onStatus?("正在准备临时配对...")
            onLog?("[PAIR] 车辆已有密钥记录，按原流程发送 3 次 0x5D 预认证")
            for _ in 0..<3 {
                try sendEncryptedNoWait(try NinebotFrame.buildPlain(dst: VehicleSession.authBoard,
                                                                    cmd: 0x5D,
                                                                    index: 0x00,
                                                                    payload: identity.serialBytes))
                try await sleep(milliseconds: 510)
            }
        } else {
            // 新车还没有这个随机密钥，先用它做 0x5D 会产生无效 MAC；部分新固件
            // 会立刻断开 BLE。此时直接用蓝牙名派生的配对密钥发送 0x5C。
            onLog?("[PAIR] 车辆未保存密钥，跳过 0x5D 预认证，直接发送 0x5C 配对请求")
        }

        try encryption.establishPairing(auth16: identity.authParameter)
        highestReceived = -1
        let reply = try await perform(timeout: 60, initial: false, failSafeAuth: false, disconnectOnTimeout: true,
                                      predicate: { $0.count >= 7 && $0[3] == 4 && $0[5] == 92 && $0[6] != 0 },
                                      interim: { frame in
            self.onLog?("[PAIR] 收到中间帧 len=\(frame.count) status=\(frame[6])，仍在等车把按键确认")
            if frame[6] == 0 {
                self.onStatus?("请在实车车把按键上确认配对（60 秒内）...")
            }
        }) {
            let plain = try NinebotFrame.buildPlain(dst: VehicleSession.authBoard, cmd: 0x5C, index: 0x00, payload: secret)
            try self.sendEncryptedRequest(plain)
            self.onStatus?("已发送配对请求，请按一下车把按键确认...")
        }
        onLog?("[PAIR] 0x5C 应答 \(reply.count) B status=\(reply[6])")
        guard reply[6] == 1 else {
            throw NinebotError.rejected("车辆拒绝临时配对")
        }
        let key = Array(secret[0..<16])
        secret.removeAll()
        try encryption.establish(password16: key, auth16: identity.authParameter)
        highestReceived = -1
        try await authenticate(identity: identity, isAutoLogin: false)
        return key
    }

    private func authenticate(identity: VehicleIdentity, isAutoLogin: Bool) async throws {
        let frame = try await perform(timeout: isAutoLogin ? 3.5 : 6, initial: false,
                                      failSafeAuth: isAutoLogin,
                                      disconnectOnTimeout: !isAutoLogin,
                                      predicate: { $0.count >= 7 && $0[3] == 4 && $0[5] == 93 },
                                      interim: nil) {
            try self.sendEncryptedRequest(try NinebotFrame.buildPlain(dst: VehicleSession.authBoard,
                                                                      cmd: 0x5D,
                                                                      index: 0x00,
                                                                      payload: identity.serialBytes))
        }
        onLog?("[AUTH] 0x5D 应答 \(frame.count) B status=\(frame[6])")
        guard frame[6] == 1 else {
            let message = isAutoLogin ? "本机已存密钥已过期（MAC 不匹配）" : "车辆拒绝密钥认证"
            throw NinebotError.rejected(message)
        }
        isAuthenticated = true
        onAuthenticated?()
    }

    // MARK: - Register access

    func readRegister(board: UInt8, register: UInt8, length: Int, timeout: TimeInterval) async throws -> [UInt8] {
        guard isAuthenticated else { throw NinebotError.transport("车辆尚未完成认证") }
        let frame = try await perform(timeout: timeout, initial: false, failSafeAuth: false,
                                      predicate: { frame in
            frame.count >= 7 && frame[3] == board && frame[4] == NinebotFrame.srcApp
                && frame[5] == 4 && frame[6] == register
        }, interim: nil) {
            try self.sendEncryptedRequest(try NinebotFrame.buildPlain(dst: board,
                                                                      cmd: 1,
                                                                      index: register,
                                                                      payload: [UInt8(length & 0xFF)]))
        }
        return frame.count > 7 ? Array(frame[7...]) : []
    }

    func writeRegisterNoResponse(board: UInt8, register: UInt8, data: [UInt8]) async throws {
        guard isAuthenticated else { throw NinebotError.transport("车辆尚未完成认证") }
        try sendEncryptedNoWait(try NinebotFrame.buildPlain(dst: board, cmd: 3, index: register, payload: data))
    }

    func readTftWifiInfo() async throws -> TftWifiInfo {
        guard isAuthenticated else { throw NinebotError.transport("请先完成蓝牙连接与认证") }
        let ssid = NinebotText.trimNullAscii(try await readRegister(board: NinebotFrame.boardTft, register: 227, length: 16, timeout: 3.5))
        var password = ""
        if let raw = try? await readRegister(board: NinebotFrame.boardTft, register: 235, length: 8, timeout: 2.5) {
            password = NinebotText.trimNullAscii(raw)
        }
        var ip = "192.168.1.1"
        if let raw = try? await readRegister(board: NinebotFrame.boardTft, register: 239, length: 4, timeout: 3),
           let parsed = NinebotText.parseIPv4(raw), parsed != "0.0.0.0" {
            ip = parsed
        }
        var port = 16868
        if let raw = try? await readRegister(board: NinebotFrame.boardTft, register: 243, length: 4, timeout: 2.5), raw.count >= 4 {
            let value = Int(raw.u32le(at: 0))
            if value > 0 && value <= 65535 { port = value }
        }
        return TftWifiInfo(ssid: ssid, password: password, ip: ip, otaPort: port)
    }

    func probeVersions() async -> (tft: Int?, dis: Int?) {
        var tft: Int?
        var dis: Int?
        if let raw = try? await readRegister(board: NinebotFrame.boardTft, register: 1, length: 2, timeout: 2.5), raw.count >= 2 {
            tft = raw.u16le(at: 0)
        } else if let raw = try? await readRegister(board: NinebotFrame.boardTft, register: 26, length: 2, timeout: 1.8), raw.count >= 2 {
            tft = raw.u16le(at: 0)
        }
        if let raw = try? await readRegister(board: NinebotFrame.boardDis, register: 26, length: 2, timeout: 1.8), raw.count >= 2 {
            dis = raw.u16le(at: 0)
        }
        return (tft, dis)
    }

    // MARK: - Request plumbing

    private func perform(timeout: TimeInterval,
                         initial: Bool,
                         failSafeAuth: Bool,
                         disconnectOnTimeout: Bool = false,
                         predicate: @escaping ([UInt8]) -> Bool,
                         interim: (([UInt8]) -> Void)?,
                         send: @escaping () throws -> Void) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8], Error>) in
            queue.async {
                guard self.pending == nil else {
                    continuation.resume(throwing: NinebotError.transport("上一条 BLE 请求尚未结束"))
                    return
                }
                var request = PendingRequest(predicate: predicate,
                                             initial: initial,
                                             failSafeAuth: failSafeAuth,
                                             disconnectOnTimeout: disconnectOnTimeout,
                                             interim: interim,
                                             continuation: continuation)
                let work = DispatchWorkItem { [weak self] in
                    self?.timeoutPending()
                }
                request.timeoutItem = work
                self.pending = request
                self.queue.asyncAfter(deadline: .now() + timeout, execute: work)
                do {
                    try send()
                } catch {
                    self.failPending(error)
                }
            }
        }
    }

    private func timeoutPending() {
        guard let request = pending else { return }
        pending = nil
        request.continuation.resume(throwing: NinebotError.timeout("BLE 响应超时"))
        if request.disconnectOnTimeout {
            fail("车辆关键响应超时，已断开以保证状态一致")
        }
    }

    private func completePending(_ frame: [UInt8]) {
        guard let request = pending else { return }
        pending = nil
        request.timeoutItem?.cancel()
        request.continuation.resume(returning: frame)
    }

    private func failPending(_ error: Error) {
        guard let request = pending else { return }
        pending = nil
        request.timeoutItem?.cancel()
        request.continuation.resume(throwing: error)
    }

    private func nextCounter() throws -> Int {
        let value = counter
        counter += 1
        if value > 65535 { throw NinebotError.crypto("Encryption2 counter exhausted") }
        return value
    }

    private func sendInitial(_ plain: [UInt8]) throws {
        guard let encryption = encryption else { throw NinebotError.transport("加密通道未初始化") }
        onLog?("[TX] 初始帧 plain=\(Hex.encode(plain))")
        try sendWire(try encryption.encryptInitial(plain))
    }

    private func sendEncryptedRequest(_ plain: [UInt8]) throws {
        guard let encryption = encryption else { throw NinebotError.transport("加密通道未初始化") }
        let counterValue = try nextCounter()
        onLog?("[TX] counter=\(counterValue) plain=\(Hex.encode(plain))")
        try sendWire(try encryption.encryptFrame(counter: counterValue, plainFrame: plain))
    }

    private func sendEncryptedNoWait(_ plain: [UInt8]) throws {
        try sendEncryptedRequest(plain)
    }

    private func sendWire(_ wire: [UInt8]) throws {
        guard let peripheral = peripheral, let tx = tx else {
            throw NinebotError.transport("蓝牙通道未就绪")
        }
        // iOS 的 MTU 协商发生在 didConnect 之后，didConnect 里读到的往往还是默认 23。
        // 这里在真正写帧时实时读取，否则本可单包发完的帧会被切成多片，而车机不重组多片帧
        // （实测：maxWrite=20 时 27 字节的认证帧被切 2 片，车机一帧都不回）。
        let usesResponse = tx.properties.contains(.write)
        let live = peripheral.maximumWriteValueLength(for: usesResponse ? .withResponse : .withoutResponse)
        let chunkSize = Swift.max(20, live)
        if chunkSize != maxWriteLength {
            maxWriteLength = chunkSize
            onLog?("GATT 写长度更新为 \(chunkSize)（MTU 协商完成）")
        }
        var chunks = [[UInt8]]()
        var offset = 0
        while offset < wire.count {
            let end = Swift.min(wire.count, offset + chunkSize)
            chunks.append(Array(wire[offset..<end]))
            offset = end
        }
        if chunks.count > 1 {
            onLog?("[WARN] 帧 \(wire.count) B 被切成 \(chunks.count) 片（每片 \(chunkSize) B），车机可能不重组")
        }
        writeChunks(chunks, index: 0, peripheral: peripheral, tx: tx)
    }

    private func writeChunks(_ chunks: [[UInt8]], index: Int, peripheral: CBPeripheral, tx: CBCharacteristic,
                             attempt: Int = 0) {
        guard index < chunks.count else { return }
        let usesResponse = tx.properties.contains(.write)
        if !usesResponse && !peripheral.canSendWriteWithoutResponse {
            readyContinuation = { [weak self] in
                self?.writeChunks(chunks, index: index, peripheral: peripheral, tx: tx, attempt: attempt)
            }
            return
        }
        let chunk = chunks[index]
        if usesResponse {
            writeCompletion = { [weak self] error in
                guard let self = self else { return }
                if let error = error {
                    // 与安卓一致：写入失败重试几次再放弃。
                    if attempt < 3 {
                        self.onLog?("[WARN] GATT 写入失败（\(error.localizedDescription)），重试第 \(attempt + 1) 次")
                        self.queue.asyncAfter(deadline: .now() + 0.012) {
                            self.writeChunks(chunks, index: index, peripheral: peripheral, tx: tx, attempt: attempt + 1)
                        }
                    } else {
                        self.onLog?("[ERR] GATT 写入失败，已放弃: \(error.localizedDescription)")
                    }
                    return
                }
                self.writeChunks(chunks, index: index + 1, peripheral: peripheral, tx: tx)
            }
            peripheral.writeValue(Data(chunk), for: tx, type: .withResponse)
        } else {
            peripheral.writeValue(Data(chunk), for: tx, type: .withoutResponse)
            queue.asyncAfter(deadline: .now() + 0.006) { [weak self] in
                self?.writeChunks(chunks, index: index + 1, peripheral: peripheral, tx: tx)
            }
        }
    }

    private func handleNotification(_ value: [UInt8]) {
        guard !value.isEmpty else { return }
        rxBuffer.append(contentsOf: value)
        while let popped = NinebotFrame.popWireFrame(rxBuffer) {
            rxBuffer.removeFirst(popped.consumed)
            dispatch(popped.frame)
        }
    }

    private func dispatch(_ wire: [UInt8]) {
        guard let request = pending, let encryption = encryption else {
            onLog?("[WARN] 收到 BLE 通知但当前没有等待中的请求，已丢弃 (len=\(wire.count))")
            return
        }
        var plain: [UInt8]
        var frameCounter = -1
        do {
            if request.initial {
                plain = try encryption.decryptInitial(wire)
            } else {
                let decoded = try encryption.decryptFrame(wire)
                frameCounter = decoded.counter
                if !decoded.valid {
                    if request.failSafeAuth {
                        onLog?("[ERR] 帧 MAC 校验失败，按密钥过期处理 (len=\(wire.count))")
                        failPending(NinebotError.crypto("本机已存密钥已过期（MAC 不匹配）"))
                        return
                    }
                    onLog?("[WARN] 忽略一帧 MAC 不匹配的 BLE 通知 (len=\(wire.count))")
                    return
                }
                if decoded.counter <= highestReceived {
                    onLog?("[WARN] 丢弃计数未递增的帧 (counter=\(decoded.counter) <= 已收最大 \(highestReceived), len=\(wire.count))")
                    return
                }
                highestReceived = decoded.counter
                counter = Swift.max(counter, decoded.counter + 1)
                plain = decoded.plain
            }
        } catch {
            onLog?("[WARN] BLE 通知解密失败: \(error.localizedDescription)")
            return
        }
        guard plain.count >= 7, plain.count == Int(plain[2]) + 7 else {
            onLog?("[WARN] 忽略长度不一致的 BLE 通知帧 (len=\(plain.count))")
            return
        }
        if request.predicate(plain) {
            onLog?("[DBG] 命中应答 len=\(plain.count) src=\(plain[3]) cmd=\(plain[5]) status=\(plain[6]) counter=\(frameCounter)")
            completePending(plain)
        } else {
            onLog?("[DBG] 非目标帧 len=\(plain.count) src=\(plain[3]) cmd=\(plain[5]) status=\(plain[6])，继续等待")
            request.interim?(plain)
        }
    }

    private func fail(_ message: String) {
        onLog?("[ERR] \(message)")
        failPending(NinebotError.transport(message))
        if let peripheral = peripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        resetLink()
        onDisconnected?(message)
    }

    private func sleep(milliseconds: Int) async throws {
        try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
    }
}

// MARK: - CoreBluetooth

extension VehicleSession {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onBluetoothState?(central.state)
        switch central.state {
        case .poweredOn:
            beginScanIfPossible()
        case .unauthorized:
            onLog?("[ERR] 蓝牙权限被拒绝，请在系统设置中允许本 App 使用蓝牙")
        case .poweredOff:
            onLog?("[ERR] 手机蓝牙未开启")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (localName?.isEmpty == false ? localName! : (peripheral.name ?? ""))
        let device = DiscoveredDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
        devices[peripheral.identifier] = device
        scheduleDeviceFlush()
    }

    /// 扫描时同一个设备每秒会有大量广播；每次广播都推一次 @Published 列表会把
    /// 主线程刷爆，表现就是刚连上/扫描时界面卡住。这里合并为最多 4 次/秒。
    private func scheduleDeviceFlush() {
        guard deviceFlushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.deviceFlushWork = nil
            let sorted = self.devices.values.sorted { $0.rssi > $1.rssi }
            self.onDevices?(sorted)
        }
        deviceFlushWork = work
        queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectWatchdog?.cancel()
        connectWatchdog = nil
        onStatus?("GATT 已连接，正在发现服务...")
        maxWriteLength = Swift.max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
        onLog?("GATT connected, maxWrite=\(maxWriteLength)")
        discoveryAttempts = 0
        peripheral.discoverServices(nil)
        armDiscoveryWatchdog(stage: "发现服务") { [weak peripheral] in
            peripheral?.discoverServices(nil)
        }
        connectContinuation?.resume()
        connectContinuation = nil
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let message = error?.localizedDescription ?? "未知错误"
        connectWatchdog?.cancel()
        connectWatchdog = nil
        if let continuation = connectContinuation {
            connectContinuation = nil
            continuation.resume(throwing: NinebotError.transport("GATT 连接失败: \(message)"))
        }
        fail("GATT 连接失败: \(message)")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let message = error?.localizedDescription ?? "正常断开"
        connectWatchdog?.cancel()
        connectWatchdog = nil
        if let continuation = connectContinuation {
            connectContinuation = nil
            continuation.resume(throwing: NinebotError.transport("连接中断: \(message)"))
        }
        onLog?("[BLE] 连接断开: \(message)")
        isAuthenticated = false
        identity = nil
        failPending(NinebotError.transport("车辆蓝牙已断开 (\(message))"))
        resetLink()
        peripheral.delegate = nil
        onDisconnected?("车辆蓝牙已断开 (\(message))")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            fail("服务发现失败: \(error.localizedDescription)")
            return
        }
        disarmDiscoveryWatchdog()
        guard let services = peripheral.services else {
            fail("未发现任何 GATT 服务")
            return
        }
        var target: CBService?
        var txUUID = VehicleSession.txNordic
        var rxUUID = VehicleSession.rxNordic
        if let nordic = services.first(where: { $0.uuid == VehicleSession.serviceNordic }) {
            target = nordic
        } else if let ninebot = services.first(where: { $0.uuid == VehicleSession.serviceNinebot }) {
            target = ninebot
            txUUID = VehicleSession.txNinebot
            rxUUID = VehicleSession.rxNinebot
        }
        guard let service = target else {
            fail("未发现 Ninebot BLE 服务，可能选错了蓝牙设备")
            return
        }
        tx = service.characteristics?.first { $0.uuid == txUUID }
        rx = service.characteristics?.first { $0.uuid == rxUUID }
        if tx == nil || rx == nil {
            peripheral.discoverCharacteristics([txUUID, rxUUID], for: service)
            armDiscoveryWatchdog(stage: "发现特征") { [weak peripheral] in
                peripheral?.discoverCharacteristics([txUUID, rxUUID], for: service)
            }
            return
        }
        enableNotifications(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            fail("特征发现失败: \(error.localizedDescription)")
            return
        }
        disarmDiscoveryWatchdog()
        var txUUID = VehicleSession.txNordic
        var rxUUID = VehicleSession.rxNordic
        if service.uuid == VehicleSession.serviceNinebot {
            txUUID = VehicleSession.txNinebot
            rxUUID = VehicleSession.rxNinebot
        }
        tx = service.characteristics?.first { $0.uuid == txUUID }
        rx = service.characteristics?.first { $0.uuid == rxUUID }
        guard tx != nil, rx != nil else {
            fail("Ninebot GATT 读写特征不完整")
            return
        }
        enableNotifications(peripheral)
    }

    /// CoreBluetooth 的服务/特征发现偶尔不回调（旧版因此报「发现服务 超时」）。
    /// 这里加 8s 看门狗并最多重试 3 次，任何一阶段成功都会重置计数。
    private func armDiscoveryWatchdog(stage: String, retry: @escaping () -> Void) {
        discoveryWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.discoveryAttempts < 3 else {
                self.fail("\(stage)超时（已重试 3 次），请靠近仪表后重试")
                return
            }
            self.discoveryAttempts += 1
            self.onLog?("[WARN] \(stage)超时，重试 \(self.discoveryAttempts)/3")
            retry()
        }
        discoveryWatchdog = work
        queue.asyncAfter(deadline: .now() + 8, execute: work)
    }

    private func disarmDiscoveryWatchdog() {
        discoveryWatchdog?.cancel()
        discoveryWatchdog = nil
        discoveryAttempts = 0
    }

    private func enableNotifications(_ peripheral: CBPeripheral) {
        guard let rx = rx else {
            fail("车辆通知特征不可用")
            return
        }
        onLog?("匹配 Ninebot GATT 服务，正在启用通知...")
        peripheral.setNotifyValue(true, for: rx)
        armDiscoveryWatchdog(stage: "启用通知") { [weak peripheral] in
            peripheral?.setNotifyValue(true, for: rx)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            fail("启用通知失败: \(error.localizedDescription)")
            return
        }
        guard characteristic.isNotifying else { return }
        disarmDiscoveryWatchdog()
        startHandshake()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            onLog?("[WARN] 通知读取失败: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }
        queue.async { self.handleNotification([UInt8](data)) }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let completion = writeCompletion
        writeCompletion = nil
        completion?(error)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        let continuation = readyContinuation
        readyContinuation = nil
        continuation?()
    }
}

extension MthClient.Op {
    var description: String {
        switch self {
        case .hello: return "HELLO"
        case .list: return "LIST"
        case .begin: return "BEGIN"
        case .data: return "DATA"
        case .commit: return "COMMIT"
        case .abort: return "ABORT"
        case .select: return "SELECT"
        case .delete: return "DELETE"
        }
    }
}
