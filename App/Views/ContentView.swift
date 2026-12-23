import SwiftUI
import UIKit
import MiOSFlasherCore

// MARK: - Shared chrome

struct CardContainer<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Palette.text)
                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(Palette.muted)
                }
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.stroke, lineWidth: 1))
    }
}

struct KeyValueRow: View {
    let key: String
    let value: String
    var valueColor: Color = Palette.text
    var copyable: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(key)
                .font(.system(size: 12))
                .foregroundColor(Palette.muted)
                .frame(width: 74, alignment: .leading)
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundColor(valueColor)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if copyable {
                Button {
                    UIPasteboard.general.string = value
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundColor(Palette.blue)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct Pill: View {
    let text: String
    var color: Color = Palette.blue

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
            .overlay(Capsule().stroke(color.opacity(0.4), lineWidth: 0.8))
    }
}

struct ActionButton: View {
    let title: String
    var icon: String? = nil
    var color: Color = Palette.blue
    var filled: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon = icon {
                    Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                }
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(filled ? Color.black.opacity(0.85) : color)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(filled ? color : color.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(color.opacity(filled ? 0 : 0.45), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}

// MARK: - App 沙盒本机文件列表（免选择器导入）

struct LocalFileList: View {
    @EnvironmentObject private var model: AppModel
    let ext: String
    let asTheme: Bool

    private var files: [LocalFile] {
        model.localFiles.filter { $0.ext == ext }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("本机文件 (.\(ext))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Palette.amber)
                Spacer()
                Button {
                    model.refreshLocalFiles()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.clockwise").font(.system(size: 10))
                        Text("刷新").font(.system(size: 10))
                    }
                    .foregroundColor(Palette.blue)
                }
                .buttonStyle(.plain)
            }

            if files.isEmpty {
                Text("暂无。把 .\(ext) 存到「文件 → 我的 iPhone → MIOS Flasher」后点「刷新」，可直接点列表导入，不走系统选择器。")
                    .font(.system(size: 10))
                    .foregroundColor(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(files) { file in
                    Button {
                        model.importLocalFile(file, asTheme: asTheme)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc")
                                .font(.system(size: 10))
                                .foregroundColor(Palette.muted)
                            Text(file.name)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Palette.text)
                                .lineLimit(1)
                            Spacer()
                            Text("\(file.size) B")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Palette.muted)
                        }
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.28)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Root

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showFirmwarePicker = false
    @State private var showThemePicker = false
    @State private var confirmFlash = false

    var body: some View {
        ZStack {
            Palette.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 14) {
                    HeaderCard()
                    ConnectionCard()
                    WifiCard()
                    OtaCard(showFirmwarePicker: $showFirmwarePicker, confirmFlash: $confirmFlash)
                    ThemeCard(showThemePicker: $showThemePicker)
                    LogCard()
                    Text("协议移植自 miosflasher_v1.6.5.apk (com.mios.flasher) · 仅用于自车仪表固件/主题维护")
                        .font(.system(size: 10))
                        .foregroundColor(Palette.muted)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 16)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { model.refreshLocalFiles() }
        .alert("导入结果",
               isPresented: Binding(get: { model.notice != nil },
                                    set: { if !$0 { model.notice = nil } })) {
            Button("好") { model.notice = nil }
        } message: {
            Text(model.notice ?? "")
        }
        .onOpenURL { url in
            switch url.pathExtension.lowercased() {
            case "ntm": model.pickThemeFile(url: url)
            case "bin": model.pickFirmwareFile(url: url)
            default: model.log("[ERR] 不支持的文件类型: \(url.lastPathComponent)")
            }
        }
        .confirmationDialog("确认开始刷机？刷写过程中请勿断开仪表电源。", isPresented: $confirmFlash, titleVisibility: .visible) {
            Button("开始刷机", role: .destructive) { model.startFlash() }
            Button("取消", role: .cancel) {}
        }
    }
}

// MARK: - Header

struct HeaderCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(Palette.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("MIOS Flasher · iOS")
                        .font(.system(size: 17, weight: .heavy))
                        .foregroundColor(Palette.text)
                    Text("九号 TFT 2.5.15「米系」固件 / 主题刷写器")
                        .font(.system(size: 11))
                        .foregroundColor(Palette.muted)
                }
                Spacer()
            }
            HStack(spacing: 6) {
                Pill(text: "v1.6.5 iOS", color: Palette.blue)
                Pill(text: model.buildLabel, color: Palette.muted)
                Pill(text: model.bluetoothReady ? "蓝牙已就绪" : "蓝牙未就绪",
                     color: model.bluetoothReady ? Palette.green : Palette.amber)
                if model.authenticated {
                    Pill(text: "已认证", color: Palette.green)
                }
                Spacer()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(LinearGradient(colors: [Color(red: 0.10, green: 0.16, blue: 0.28), Palette.card],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Palette.stroke, lineWidth: 1))
    }
}

// MARK: - Card 1: BLE

struct ConnectionCard: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmClearKeys = false

    private var filtered: [DiscoveredDevice] {
        model.showAllDevices ? model.devices : model.devices.filter { $0.looksLikeNinebot }
    }

    var body: some View {
        CardContainer(title: "① 连接车机 (BLE + Encryption2)", subtitle: "先连接蓝牙，用于读取 SN、版本与车机 Wi-Fi 参数") {
            HStack(spacing: 8) {
                ActionButton(title: model.scanning ? "停止扫描" : "扫描车辆",
                             icon: model.scanning ? "stop.circle" : "dot.radiowaves.left.and.right",
                             filled: true) {
                    model.toggleScan()
                }
                ActionButton(title: model.showAllDevices ? "仅显示九号" : "显示全部",
                             icon: "line.3.horizontal.decrease.circle") {
                    model.showAllDevices.toggle()
                }
            }

            HStack(spacing: 6) {
                Circle().fill(model.statusColor).frame(width: 7, height: 7)
                Text(model.statusText)
                    .font(.system(size: 12))
                    .foregroundColor(Palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !filtered.isEmpty {
                VStack(spacing: 6) {
                    ForEach(filtered.prefix(14)) { device in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(device.name.isEmpty ? "(无名称)" : device.name)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundColor(Palette.text)
                                Text(device.modelName ?? "未识别车型")
                                    .font(.system(size: 10))
                                    .foregroundColor(Palette.muted)
                            }
                            Spacer()
                            Text("\(device.rssi) dBm")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(device.rssi > -70 ? Palette.green : Palette.muted)
                            Button {
                                model.connect(device)
                            } label: {
                                Text("连接")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(Palette.blue)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 7).fill(Palette.blue.opacity(0.15)))
                            }
                            .buttonStyle(.plain)
                            .disabled(model.busy)
                        }
                        .padding(.vertical, 4)
                        Divider().background(Palette.stroke)
                    }
                }
            } else if model.scanning {
                Text("搜索中... 请确认仪表已上电并在手机蓝牙范围内")
                    .font(.system(size: 11))
                    .foregroundColor(Palette.muted)
            }

            if let identity = model.identity {
                Divider().background(Palette.stroke)
                KeyValueRow(key: "车辆 SN", value: identity.serial, copyable: true)
                KeyValueRow(key: "车型", value: identity.modelName ?? "未知")
                KeyValueRow(key: "车辆密钥", value: identity.savedKeyOnVehicle ? "已保存 (可自动登录)" : "未保存 (需临时配对)",
                            valueColor: identity.savedKeyOnVehicle ? Palette.green : Palette.amber)
            }

            Divider().background(Palette.stroke)
            KeyValueRow(key: "本机密钥",
                        value: model.savedKeyCount == 0 ? "钥匙串中暂无车辆密钥" : "钥匙串已保存 \(model.savedKeyCount) 把车辆密钥",
                        valueColor: model.savedKeyCount == 0 ? Palette.muted : Palette.green)

            HStack(spacing: 8) {
                ActionButton(title: model.busy && model.identity != nil ? "配对中..." : "临时配对",
                             icon: "hand.tap", color: Palette.amber, filled: true,
                             disabled: model.identity == nil || model.busy) { model.pair() }
                ActionButton(title: "断开", icon: "xmark.circle", color: Palette.muted,
                             disabled: model.identity == nil && !model.busy) { model.disconnect() }
            }

            ActionButton(title: "清除本机配对密钥", icon: "trash", color: Palette.red,
                         disabled: model.savedKeyCount == 0) { confirmClearKeys = true }

            Text(model.identity == nil
                 ? "「临时配对」需先扫描并连接车辆：握手读到车辆 SN 后才可用（配对要用到车辆返回的 authParameter）。"
                 : "配对需在 60 秒内按一下车把按键确认；成功后密钥写入本机钥匙串，下次连接自动登录。")
                .font(.system(size: 10))
                .foregroundColor(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)

            if model.authenticated {
                Divider().background(Palette.stroke)
                if let tft = model.tftVersionRaw {
                    KeyValueRow(key: "TFT 版本", value: "\(NinebotVersion.format(tft)) (0x\(AppModel.hex4(tft)))")
                }
                if let dis = model.disVersionRaw {
                    KeyValueRow(key: "DIS 版本", value: NinebotVersion.format(dis))
                }
                let banner = model.versionBanner
                Text(banner.text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(banner.color)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(banner.color.opacity(0.12)))
            }
        }
        .confirmationDialog("清除本机保存的全部配对密钥？清除后需要重新临时配对（按车把键）。",
                            isPresented: $confirmClearKeys, titleVisibility: .visible) {
            Button("清除 \(model.savedKeyCount) 把密钥", role: .destructive) { model.clearSavedKeys() }
            Button("取消", role: .cancel) {}
        }
    }
}

// MARK: - Card 2: Wi-Fi

struct WifiCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        CardContainer(title: "② 车机 Wi-Fi 通道 (TCP 16868 / 16869)",
                      subtitle: "点「加入热点」尝试一键连上车机 Wi-Fi；系统不允许时自动复制密码并跳转设置") {
            ActionButton(title: model.wifiBusy ? "读取中..." : "通过蓝牙读取车机 Wi-Fi 参数",
                         icon: "wifi", filled: true, disabled: !model.authenticated || model.wifiBusy) {
                model.readWifiInfo()
            }

            if let info = model.wifiInfo {
                KeyValueRow(key: "车机 SSID", value: info.ssid.isEmpty ? "(空)" : info.ssid, copyable: true)
                KeyValueRow(key: "Wi-Fi 密码", value: info.password.isEmpty ? "(空)" : info.password, copyable: true)
                KeyValueRow(key: "IP / 端口", value: "\(info.ip):\(info.otaPort)", copyable: true)

                ActionButton(title: "加入热点", icon: "wifi.router.fill", color: Palette.green, filled: true,
                             disabled: model.wifiBusy) {
                    model.joinHotspot()
                }
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("目标 IP")
                        .font(.system(size: 10))
                        .foregroundColor(Palette.muted)
                    TextField("192.168.1.1", text: $model.tftIP)
                        .font(.system(size: 12, design: .monospaced))
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.35)))
                        .foregroundColor(Palette.text)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("端口")
                        .font(.system(size: 10))
                        .foregroundColor(Palette.muted)
                    TextField("16868", text: $model.tftPort)
                        .font(.system(size: 12, design: .monospaced))
                        .keyboardType(.numberPad)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.35)))
                        .foregroundColor(Palette.text)
                        .frame(width: 84)
                }
            }

            HStack(spacing: 8) {
                ActionButton(title: "测试连通", icon: "antenna.radiowaves.left.and.right",
                             disabled: model.wifiBusy) { model.testWifiChannel() }
                ActionButton(title: "复制 SSID", icon: "doc.on.doc", color: Palette.muted,
                             disabled: model.wifiInfo == nil) {
                    if let info = model.wifiInfo { UIPasteboard.general.string = info.ssid }
                }
                ActionButton(title: "权限设置", icon: "gearshape", color: Palette.muted,
                             disabled: false) { model.openAppSettings() }
            }

            HStack(spacing: 8) {
                ActionButton(title: "打开 Wi-Fi 设置", icon: "wifi", color: Palette.blue,
                             disabled: false) { model.openWifiSettings() }
                ActionButton(title: "复制密码", icon: "key.fill", color: Palette.muted,
                             disabled: model.wifiInfo == nil) {
                    if let info = model.wifiInfo { UIPasteboard.general.string = info.password }
                }
            }

            Text(model.wifiStatus)
                .font(.system(size: 11))
                .foregroundColor(Palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text("操作步骤").font(.system(size: 11, weight: .semibold)).foregroundColor(Palette.amber)
                Text("1. 上电仪表，等待热点出现（约 20 秒）")
                Text("2. 点「通过蓝牙读取车机 Wi-Fi 参数」拿到 SSID / 密码")
                Text("3. 点「加入热点」，系统弹窗选「加入」；App 会等待 Wi-Fi 关联并实测端口")
                Text("4. 若一直提示「没有 Wi-Fi 地址」：车机热点可能没在广播，到「设置 → 无线局域网」里看有没有该 SSID，没有就重新上电仪表")
                Text("5. 若已连接但端口不通：车机可能没开 OTA 服务，或「设置 → 本 App → 本地网络」被关（点「权限设置」检查）")
                Text("6. 点「测试连通」确认可达，之后即可刷固件或管理主题")
            }
            .font(.system(size: 10))
            .foregroundColor(Palette.muted)
        }
    }
}

// MARK: - Card 3: OTA

struct OtaCard: View {
    @EnvironmentObject private var model: AppModel
    @Binding var showFirmwarePicker: Bool
    @Binding var confirmFlash: Bool

    private var choiceTitle: String {
        switch model.firmwareChoice {
        case .mios: return AppModel.miosAsset.resourceName
        case .stock: return AppModel.stockAsset.resourceName
        case .custom: return model.importedFirmwareName ?? "未选择文件"
        }
    }

    var body: some View {
        CardContainer(title: "③ 刷写 TFT 固件 (Wi-Fi OTA)",
                      subtitle: "D2X5 包校验 + IAP BEGIN/WRITE/CRC/RESET，128 B 分块，支持断点续传") {
            VStack(spacing: 6) {
                ForEach(model.availableFirmwareChoices) { choice in
                    Button {
                        model.firmwareChoice = choice
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: model.firmwareChoice == choice ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 13))
                                .foregroundColor(Palette.blue)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(choice.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(Palette.text)
                                Text(sizeHint(choice))
                                    .font(.system(size: 10))
                                    .foregroundColor(Palette.muted)
                            }
                            Spacer()
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 9)
                            .fill(model.firmwareChoice == choice ? Palette.blue.opacity(0.12) : Color.clear))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                ActionButton(title: "导入本地固件", icon: "folder") {
                    model.log("正在打开系统文件选择器…")
                    showFirmwarePicker = true
                }
                ActionButton(title: "校验固件包", icon: "checkmark.shield") { model.inspectFirmware() }
            }

            LocalFileList(ext: "bin", asTheme: false)

            KeyValueRow(key: "当前包", value: choiceTitle)
            Text(model.flashStage)
                .font(.system(size: 11))
                .foregroundColor(Palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)

            if model.flashing || model.flashProgress > 0 {
                ProgressView(value: model.flashProgress)
                    .progressViewStyle(LinearProgressViewStyle(tint: Palette.green))
                Text(model.flashStats)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Palette.muted)
            }

            HStack(spacing: 8) {
                ActionButton(title: model.flashing ? "刷机中..." : "开始刷机",
                             icon: "arrow.down.circle", color: Palette.green, filled: true,
                             disabled: model.flashing || model.tftIP.isEmpty) {
                    confirmFlash = true
                }
                ActionButton(title: "取消", icon: "stop.circle", color: Palette.red,
                             disabled: !model.flashing) { model.cancelFlash() }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("注意").font(.system(size: 11, weight: .semibold)).foregroundColor(Palette.red)
                Text("· 仅 TFT 版本 2.5.15 (0x025F) 可刷；版本不符请先用官方 App 升级")
                Text("· 刷写中保持仪表供电，切勿断电或远离热点")
                Text("· 完成后仪表自动重启并校验 A/B 分区（30–60 秒）")
                Text("· 回滚请选择「原厂 2.5.15 回滚包」，流程完全一致")
                Text("· 本版支持 mios-tft v1.6.5：全屏主题管理列表页、TCS 档位显示修复、大主题切换内存竞争修复，向后兼容旧主题；建议刷入后导入置顶的小米 HyperOS 全量版主题")
            }
            .font(.system(size: 10))
            .foregroundColor(Palette.muted)
        }
        // 改用 UIKit 选择器（asCopy: true）：SwiftUI 的 .fileImporter 在本工程里出现
        // 「点文件没反应」，回调不回来；UIKit 走 delegate，且系统直接把文件拷进沙盒。
        .sheet(isPresented: $showFirmwarePicker) {
            DocumentPicker(
                onPick: { url in
                    showFirmwarePicker = false
                    model.pickFirmwareFile(url: url)
                },
                onCancel: {
                    showFirmwarePicker = false
                    model.log("已取消选择固件")
                }
            )
        }
    }

    private func sizeHint(_ choice: FirmwareChoice) -> String {
        switch choice {
        case .mios:
            return AppModel.hasBundledMios
                ? "\(AppModel.miosAsset.expectedSize) B · 内置资源，启动时校验 SHA-256"
                : "未内置 · 请选择本地 mios-tft.bin"
        case .stock:
            return AppModel.hasBundledStock
                ? "\(AppModel.stockAsset.expectedSize) B · FullAB 回滚包"
                : "未内置 · 请选择本地原厂回滚包"
        case .custom: return "从「文件」App 选择 mios-tft.bin 类 D2X5 包"
        }
    }
}

// MARK: - Card 4: Themes

struct ThemeCard: View {
    @EnvironmentObject private var model: AppModel
    @Binding var showThemePicker: Bool
    @State private var pendingDelete: MthClient.SlotInfo?

    var body: some View {
        CardContainer(title: "④ 主题管理 (MTH1 / NTM1)",
                      subtitle: "TCP 或 UDP 16869，8 槽位，单包上限 1 MB") {
            HStack(spacing: 8) {
                ActionButton(title: model.themeBusy ? "通信中..." : "刷新目录",
                             icon: "arrow.clockwise", filled: true, disabled: model.themeBusy) {
                    model.refreshCatalog()
                }
                ActionButton(title: "导入 .ntm", icon: "square.and.arrow.down") {
                    model.log("正在打开系统文件选择器…")
                    showThemePicker = true
                }
            }

            LocalFileList(ext: "ntm", asTheme: true)

            if let catalog = model.catalog {
                HStack(spacing: 6) {
                    Pill(text: catalog.activeSlot == MthClient.builtinSlot ? "激活: 内置" : "激活: #\(catalog.activeSlot)",
                         color: Palette.green)
                    Pill(text: "seq \(catalog.seq)", color: Palette.blue)
                    Pill(text: "上限 \(catalog.maxThemeBytes / 1024) KB", color: Palette.muted)
                }
                VStack(spacing: 6) {
                    ForEach(catalog.slots) { slot in
                        HStack(spacing: 8) {
                            Text("#\(slot.slot == MthClient.builtinSlot ? "内置" : String(slot.slot))")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(Palette.muted)
                                .frame(width: 42, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(slot.used ? slot.title : "(空槽位)")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(slot.used ? Palette.text : Palette.muted)
                                Text(slot.used ? "\(slot.slug) · \(slot.size) B" : "未写入")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(Palette.muted)
                            }
                            Spacer()
                            if slot.used && slot.slot != MthClient.builtinSlot {
                                Button {
                                    model.selectSlot(slot.slot)
                                } label: {
                                    Text(catalog.activeSlot == slot.slot ? "已激活" : "切换")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(catalog.activeSlot == slot.slot ? Palette.green : Palette.blue)
                                }
                                .buttonStyle(.plain)
                                .disabled(model.themeBusy)
                                Button {
                                    pendingDelete = slot
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundColor(Palette.red)
                                }
                                .buttonStyle(.plain)
                                .disabled(model.themeBusy)
                            }
                        }
                        .padding(.vertical, 3)
                        Divider().background(Palette.stroke)
                    }
                }
            } else {
                Text("尚未读取目录。请先在卡片 ② 建立 Wi-Fi 通道。")
                    .font(.system(size: 11))
                    .foregroundColor(Palette.muted)
            }

            VStack(spacing: 8) {
                ForEach(AppModel.availableBuiltinThemes) { theme in
                    ActionButton(title: "上传内置 \(theme.title)", icon: "paintpalette",
                                 color: theme == .bmw ? Palette.blue : (theme == .ktm ? Palette.green : Palette.amber),
                                 filled: true, disabled: model.themeBusy) {
                        model.uploadTheme(builtinTheme: theme)
                    }
                }
                if AppModel.availableBuiltinThemes.isEmpty {
                    ActionButton(title: "内置主题未提供", icon: "paintpalette", color: Palette.muted,
                                 filled: true, disabled: true) {}
                }
                ActionButton(title: model.importedThemeName == nil ? "上传本地主题 (未选择)" : "上传本地主题: \(model.importedThemeName!)",
                             icon: "square.and.arrow.up", disabled: model.themeBusy || model.importedThemeData == nil) {
                    model.uploadTheme()
                }
            }

            Text("· v1.6.5 四套主题全部升级（小米 HyperOS / EVA 战术 / BMW iDrive 8 / KTM 赛道），上传新版不会自动覆盖旧槽位，请先切回内置或删除旧槽位")
                .font(.system(size: 10))
                .foregroundColor(Palette.muted)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(model.themeStage)
                .font(.system(size: 11))
                .foregroundColor(Palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)

            if model.themeProgress > 0 {
                ProgressView(value: model.themeProgress)
                    .progressViewStyle(LinearProgressViewStyle(tint: Palette.amber))
            }
        }
        .confirmationDialog("删除槽位 #\(pendingDelete?.slot ?? 0) 的主题？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let slot = pendingDelete { model.deleteSlot(slot.slot) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        }
        .sheet(isPresented: $showThemePicker) {
            DocumentPicker(
                onPick: { url in
                    showThemePicker = false
                    model.pickThemeFile(url: url)
                },
                onCancel: {
                    showThemePicker = false
                    model.log("已取消选择主题")
                }
            )
        }
    }

}

// MARK: - Card 5: log

struct LogCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        CardContainer(title: "⑤ 运行日志", subtitle: "共 \(model.logs.count) 条") {
            HStack(spacing: 8) {
                ActionButton(title: "复制全部", icon: "doc.on.doc", color: Palette.muted) {
                    UIPasteboard.general.string = model.logs.joined(separator: "\n")
                }
                ActionButton(title: "清空", icon: "trash", color: Palette.muted) { model.clearLog() }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.logs.enumerated()), id: \.offset) { item in
                        Text(item.element)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(item.element.contains("[ERR]") ? Palette.red : Palette.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(height: 180)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.35)))
        }
    }
}
