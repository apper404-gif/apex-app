import SwiftUI

// MARK: - ORBIT 管理界面（沿用 APEX 深黑/荧光/液态玻璃，红色仅警告）
struct OrbitHomeView: View {
    @ObservedObject private var store = OrbitStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    HStack(alignment: .top) {
                        PageHeader(title: "APEX ORBIT", subtitle: "圆屏智能终端 · 独立显示 + 手机管理")
                        Spacer()
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                                .frame(width: 42, height: 42).background(.ultraThinMaterial, in: Circle())
                        }.buttonStyle(PressScaleStyle())
                    }
                    if store.isMockActive {
                        Text("模拟模式：硬件未到货，以下为 Mock 数据")
                            .font(.caption).bold().foregroundColor(DT.warn)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(DT.warn.opacity(0.14), in: Capsule())
                    }
                    statusCard
                    navRow("设备连接", store.state.rawValue) { OrbitConnectView() }
                    navRow("圆屏显示设置", store.config.displayMode.rawValue) { OrbitDisplaySettingsView() }
                    navRow("换挡提醒", store.config.shiftAlertEnabled ? "\(store.config.shiftRPMThreshold) rpm" : "已关闭") { OrbitShiftSettingsView() }
                    navRow("电源与电池", batteryText) { OrbitPowerView() }
                    navRow("设备诊断", store.status.ad20Connected == true ? "AD20 已连接" : "AD20 未确认") { OrbitDiagnosticsView() }
                    navRow("固件升级", store.status.firmwareVersion ?? "UNKNOWN") { OrbitFirmwareView() }
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
        }
    }

    private var batteryText: String {
        store.status.batteryPercent.map { "\($0)%\(store.isMockActive ? "（模拟）" : "")" } ?? "UNKNOWN"
    }

    private var statusCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    Circle()
                        .strokeBorder(store.state == .connected ? DT.accent : DT.textAux, lineWidth: 3)
                        .frame(width: 64, height: 64)
                        .overlay(Image(systemName: "circle.circle").foregroundColor(.white))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.connectedDevice?.name ?? "ORBIT 未连接")
                            .foregroundColor(.white).bold()
                        Text(store.state == .connected ? "已连接" : "离线 · 不显示虚构数据")
                            .font(.caption).foregroundColor(store.state == .connected ? DT.accent : DT.textAux)
                    }
                    Spacer()
                    Text(batteryText).font(.title3).bold().foregroundColor(.white).monospacedDigit()
                }
                Divider().overlay(Color.white.opacity(0.08))
                infoRow("AD20 连接", store.status.ad20Connected.map { $0 ? "已连接" : "未连接" } ?? "--")
                infoRow("USB 供电", store.status.usbPowered.map { $0 ? "供电中" : "未连接" } ?? "--")
                infoRow("充电状态", store.status.charging.map { $0 ? "充电中" : "未充电" } ?? "--")
                infoRow("固件版本", store.status.firmwareVersion ?? "UNKNOWN")
                infoRow("最近同步", store.status.lastSyncAt.map { Self.timeText($0) } ?? "--")
            }
        }
    }

    private func navRow<D: View>(_ title: String, _ sub: String, @ViewBuilder dest: () -> D) -> some View {
        NavigationLink(destination: dest()) {
            GlassCard(radius: 24) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).foregroundColor(.white).bold()
                        Text(sub).font(.caption).foregroundColor(DT.accent)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundColor(DT.textAux)
                }
            }
        }.buttonStyle(.plain)
    }

    static func timeText(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: d)
    }
}

func infoRow(_ k: String, _ v: String) -> some View {
    HStack {
        Text(k).font(.caption).foregroundColor(DT.textSub)
        Spacer()
        Text(v).font(.caption).bold().foregroundColor(.white).monospacedDigit()
    }
}

struct OrbitSubPage<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: DT.cardSpacing) {
                PageHeader(title: title, subtitle: "APEX ORBIT")
                content
            }.padding(DT.pagePadding)
        }
        .background(ApexBackground())
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: 设备连接
struct OrbitConnectView: View {
    @ObservedObject private var store = OrbitStore.shared
    var body: some View {
        OrbitSubPage(title: "设备连接") {
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("模拟设备（硬件未到货）", isOn: $store.useMock)
                        .foregroundColor(.white).tint(DT.accent)
                    Toggle("自动重连", isOn: $store.autoReconnect)
                        .foregroundColor(.white).tint(DT.accent)
                    infoRow("当前状态", store.state.rawValue)
                    infoRow("最近连接", store.lastConnectedAt.map { OrbitHomeView.timeText($0) } ?? "--")
                    if let f = store.failureReason {
                        Text(f).font(.caption).foregroundColor(DT.error)
                    }
                    Text("身份验证：服务 UUID + 协议版本，不只凭广播名称。")
                        .font(.caption2).foregroundColor(DT.textAux)
                }
            }
            Button(store.state == .scanning ? "扫描中…" : "扫描 ORBIT") { store.startScan() }
                .font(.subheadline).bold().foregroundColor(.black)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(DT.accent, in: Capsule()).buttonStyle(PressScaleStyle())
            ForEach(store.devices) { d in
                GlassCard(radius: 24) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(d.name).foregroundColor(.white).bold()
                            Text("RSSI \(d.rssi.map(String.init) ?? "--") dBm\(d.isMock ? " · 模拟" : "")")
                                .font(.caption).foregroundColor(DT.textSub)
                        }
                        Spacer()
                        if store.connectedDevice?.id == d.id && store.state == .connected {
                            Button("断开") { store.disconnect() }
                                .font(.caption).bold().foregroundColor(DT.error)
                        } else {
                            Button("连接") { store.connect(d) }
                                .font(.caption).bold().foregroundColor(.black)
                                .padding(.horizontal, 16).padding(.vertical, 8)
                                .background(DT.accent, in: Capsule())
                        }
                    }
                }
            }
        }
    }
}

// MARK: 圆屏显示设置
struct OrbitDisplaySettingsView: View {
    @ObservedObject private var store = OrbitStore.shared
    @State private var draft = OrbitConfig()
    @State private var showParamEditor = false
    var body: some View {
        OrbitSubPage(title: "圆屏显示设置") {
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("显示模式").foregroundColor(.white).bold()
                    Picker("", selection: $draft.displayMode) {
                        ForEach(OrbitDisplayMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    sliderRow("屏幕亮度", value: Binding(get: { Double(draft.brightness) },
                                                       set: { draft.brightness = Int($0) }), range: 10...100, unit: "%")
                    sliderRow("自动息屏", value: Binding(get: { Double(draft.autoSleepSeconds) },
                                                       set: { draft.autoSleepSeconds = Int($0) }), range: 0...600, unit: "秒")
                    HStack {
                        Text("显示参数：\(draft.showParameters.joined(separator: " / "))")
                            .font(.caption).foregroundColor(DT.textSub)
                        Spacer()
                        Button("编辑") { showParamEditor = true }
                            .font(.caption).bold().foregroundColor(DT.accent)
                    }
                }
            }
            themePreview
            syncButton
        }
        .onAppear { draft = store.config }
        .sheet(isPresented: $showParamEditor) {
            OrbitParameterEditorView(initial: draft.showParameters) { selected in
                draft.showParameters = selected
                store.writeConfig(draft) // 保存即同步，等 ACK；失败由 Store 回滚并提示
            }
        }
    }
    private var themePreview: some View {
        GlassCard(radius: 24) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(DT.card2).frame(width: 110, height: 110)
                    Circle().strokeBorder(DT.accent, lineWidth: 3).frame(width: 110, height: 110)
                    VStack(spacing: 1) {
                        Text("D6").font(.system(size: 26, weight: .heavy, design: .rounded)).foregroundColor(DT.accent)
                        Text("3,240 rpm").font(.caption2).foregroundColor(.white).monospacedDigit()
                        Text("88 km/h").font(.caption2).foregroundColor(DT.textSub).monospacedDigit()
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("主题预览").foregroundColor(.white).bold()
                    Text("466×466 圆屏 · \(draft.displayMode.rawValue)\n预览数值仅为示意")
                        .font(.caption).foregroundColor(DT.textSub)
                }
            }
        }
    }
    private var syncButton: some View {
        VStack(spacing: 8) {
            Button("同步到 ORBIT") { store.writeConfig(draft) }
                .font(.subheadline).bold().foregroundColor(.black)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(DT.accent, in: Capsule()).buttonStyle(PressScaleStyle())
            Text("同步状态：\(store.syncState.rawValue)")
                .font(.caption).foregroundColor(DT.textSub)
        }
    }
}

func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        HStack {
            Text(title).font(.caption).foregroundColor(DT.textSub)
            Spacer()
            Text("\(Int(value.wrappedValue))\(unit)").font(.caption).bold()
                .foregroundColor(.white).monospacedDigit()
        }
        Slider(value: value, in: range).tint(DT.accent)
    }
}

// MARK: 换挡提醒设置
struct OrbitShiftSettingsView: View {
    @ObservedObject private var store = OrbitStore.shared
    @State private var draft = OrbitConfig()
    var body: some View {
        OrbitSubPage(title: "换挡提醒") {
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("换挡提醒", isOn: $draft.shiftAlertEnabled)
                        .foregroundColor(.white).tint(DT.accent)
                    Picker("驾驶模式", selection: $draft.driveMode) {
                        ForEach(OrbitDriveMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    sliderRow("转速阈值", value: Binding(get: { Double(draft.shiftRPMThreshold) },
                                                       set: { draft.shiftRPMThreshold = Int($0 / 100) * 100 }),
                              range: 2000...8000, unit: " rpm")
                    Toggle("声音提醒", isOn: $draft.soundEnabled)
                        .foregroundColor(.white).tint(DT.accent)
                    sliderRow("提醒音量", value: Binding(get: { Double(draft.soundVolume) },
                                                       set: { draft.soundVolume = Int($0) }), range: 0...100, unit: "%")
                    Text("圆屏独立执行提醒，手机断开不影响。参数校验通过才发送。")
                        .font(.caption2).foregroundColor(DT.textAux)
                }
            }
            Button("同步到 ORBIT") { store.writeConfig(draft) }
                .font(.subheadline).bold().foregroundColor(.black)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(DT.accent, in: Capsule()).buttonStyle(PressScaleStyle())
            Text("同步状态：\(store.syncState.rawValue)")
                .font(.caption).foregroundColor(DT.textSub)
        }
        .onAppear { draft = store.config }
    }
}

// MARK: 电源与电池
struct OrbitPowerView: View {
    @ObservedObject private var store = OrbitStore.shared
    var body: some View {
        OrbitSubPage(title: "电源与电池") {
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    infoRow("电池电量", store.status.batteryPercent.map { "\($0)%" } ?? "UNKNOWN")
                    infoRow("USB 连接", store.status.usbPowered.map { $0 ? "已连接" : "未连接" } ?? "UNKNOWN")
                    infoRow("充电状态", store.status.charging.map { $0 ? "充电中" : "未充电" } ?? "UNKNOWN")
                    infoRow("工作状态", store.state.rawValue)
                    infoRow("休眠策略", "熄火停轮询 · 关屏 · 低功耗（待硬件实测）")
                    if let b = store.status.batteryPercent, b < 20 {
                        Text("低电量提示：电量低于 20%，请连接 USB 供电")
                            .font(.caption).bold().foregroundColor(DT.error)
                    }
                    if store.isMockActive {
                        Text("以上为模拟数据").font(.caption).foregroundColor(DT.warn)
                    }
                }
            }
        }
    }
}

// MARK: 设备诊断
struct OrbitDiagnosticsView: View {
    @ObservedObject private var store = OrbitStore.shared
    var body: some View {
        OrbitSubPage(title: "设备诊断") {
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    infoRow("AD20 连接", store.status.ad20Connected.map { $0 ? "已连接" : "未连接" } ?? "UNKNOWN")
                    infoRow("BLE 连接", store.state.rawValue)
                    infoRow("信号强度", store.connectedDevice?.rssi.map { "\($0) dBm" } ?? "--")
                    infoRow("数据接收", store.telemetry.dataReceiving.map { $0 ? "接收中" : "无数据" } ?? "UNKNOWN")
                    infoRow("丢包率", store.telemetry.packetLossPercent.map { String(format: "%.1f%%", $0) } ?? "UNKNOWN")
                    infoRow("数据延迟", store.telemetry.latencyMs.map { String(format: "%.0f ms", $0) } ?? "UNKNOWN")
                    infoRow("最近断连", store.telemetry.lastDisconnectAt.map { OrbitHomeView.timeText($0) } ?? "--")
                    if store.isMockActive {
                        Text("模拟模式：诊断数据为模拟").font(.caption).foregroundColor(DT.warn)
                    }
                }
            }
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("故障/事件日志").foregroundColor(.white).bold()
                    if store.logLines.isEmpty {
                        Text("暂无日志").font(.caption).foregroundColor(DT.textAux)
                    } else {
                        ForEach(Array(store.logLines.suffix(30).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 11, design: .monospaced))
                                .foregroundColor(DT.textSub).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}

// MARK: 固件升级（界面与状态机，不实施真实 OTA，不模拟成功）
struct OrbitFirmwareView: View {
    @ObservedObject private var store = OrbitStore.shared
    @StateObject private var fw = OrbitFirmwareManager()
    var body: some View {
        OrbitSubPage(title: "固件升级") {
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    infoRow("当前固件", store.status.firmwareVersion ?? "UNKNOWN")
                    infoRow("可用升级包", fw.availableVersion ?? "UNKNOWN（无真实升级包）")
                    infoRow("升级状态", fw.state.rawValue)
                    if fw.state == .transferring {
                        ProgressView(value: fw.progress).tint(DT.accent)
                    }
                    if let f = fw.failureReason {
                        Text(f).font(.caption).foregroundColor(DT.warn)
                    }
                    Text("断点恢复设计：分块传输带序号与校验，断连后按已确认偏移续传；当前阶段不实施真实 OTA。")
                        .font(.caption2).foregroundColor(DT.textAux)
                }
            }
            Button("检查升级") { fw.checkForUpdate() }
                .font(.subheadline).bold().foregroundColor(.black)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(DT.accent, in: Capsule()).buttonStyle(PressScaleStyle())
        }
    }
}

// MARK: 显示参数多选编辑（选择/排序/保存取消/校验/ACK/失败处理）
struct OrbitParameterEditorView: View {
    @ObservedObject private var store = OrbitStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected: [String]
    let onSave: ([String]) -> Void

    init(initial: [String], onSave: @escaping ([String]) -> Void) {
        _selected = State(initialValue: initial)
        self.onSave = onSave
    }

    private var validationText: String? {
        if selected.isEmpty { return "至少选择 1 个参数" }
        if selected.count > 6 { return "最多选择 6 个参数" }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    PageHeader(title: "显示参数", subtitle: "多选与排序 · 保存后同步到 ORBIT")
                    GlassCard(radius: 24) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("已选顺序（圆屏按此顺序显示）").foregroundColor(.white).bold()
                            if selected.isEmpty {
                                Text("未选择").font(.caption).foregroundColor(DT.error)
                            }
                            ForEach(Array(selected.enumerated()), id: \.element) { idx, name in
                                HStack {
                                    Text("\(idx + 1). \(name)").foregroundColor(.white)
                                    Spacer()
                                    Button { move(idx, -1) } label: {
                                        Image(systemName: "chevron.up").foregroundColor(DT.accent)
                                    }.disabled(idx == 0)
                                    Button { move(idx, 1) } label: {
                                        Image(systemName: "chevron.down").foregroundColor(DT.accent)
                                    }.disabled(idx == selected.count - 1)
                                    Button { selected.remove(at: idx) } label: {
                                        Image(systemName: "minus.circle.fill").foregroundColor(DT.error)
                                    }
                                }
                            }
                        }
                    }
                    GlassCard(radius: 24) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("可选参数").foregroundColor(.white).bold()
                            ForEach(OrbitParameterCatalog.all, id: \.self) { name in
                                Button {
                                    if let i = selected.firstIndex(of: name) {
                                        selected.remove(at: i)
                                    } else if selected.count < 6 {
                                        selected.append(name)
                                    }
                                } label: {
                                    HStack {
                                        Image(systemName: selected.contains(name)
                                              ? "checkmark.circle.fill" : "circle")
                                            .foregroundColor(selected.contains(name) ? DT.accent : DT.textAux)
                                        Text(name).foregroundColor(.white)
                                        Spacer()
                                    }
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    if let v = validationText {
                        Text(v).font(.caption).bold().foregroundColor(DT.error)
                    }
                    Text("同步状态：\(store.syncState.rawValue)")
                        .font(.caption).foregroundColor(DT.textSub)
                    if store.syncState == .failed || store.syncState == .timeout {
                        Text(store.failureReason ?? "同步失败，配置已回滚，可修改后重试保存")
                            .font(.caption).foregroundColor(DT.error)
                    }
                    HStack(spacing: 12) {
                        Button("取消") { dismiss() }
                            .font(.subheadline).foregroundColor(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                            .background(Color.white.opacity(0.12), in: Capsule())
                        Button("保存并同步") {
                            guard validationText == nil else { return }
                            onSave(selected)
                        }
                        .font(.subheadline).bold().foregroundColor(.black)
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(validationText == nil ? DT.accent : DT.textAux, in: Capsule())
                        .disabled(validationText != nil)
                    }
                    if store.syncState == .synced {
                        Button("完成") { dismiss() }
                            .font(.subheadline).bold().foregroundColor(DT.accent)
                            .frame(maxWidth: .infinity)
                    }
                }.padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
        }
    }

    private func move(_ idx: Int, _ delta: Int) {
        let target = idx + delta
        guard selected.indices.contains(idx), selected.indices.contains(target) else { return }
        selected.swapAt(idx, target)
    }
}
