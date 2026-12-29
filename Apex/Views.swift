import SwiftUI

// APEX 六屏：首页 / 驾驶舱 / 数据 / 诊断 / 行程 / 我的
// 全部真实数据（TelemetryStore + 本地行程库），无值 --，不放增压/胎压/机油压力。

private struct ParamCell: View {
    let label: String
    var icon: String? = nil
    let value: String
    let unit: String
    var fraction: Double? = nil
    var color: Color = DT.accent
    var body: some View {
        GlassCard(radius: 24) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    if let icon { Image(systemName: icon).font(.system(size: 13, weight: .medium)).foregroundColor(color) }
                    Text(label).font(.system(size: 13, weight: .medium)).foregroundColor(DT.textSub)
                }
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(value).font(.system(size: 28, weight: .heavy, design: .rounded))
                        .foregroundColor(.white).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text(unit).font(.system(size: 12, weight: .medium)).foregroundColor(DT.textSub)
                }
                Capsule().fill(Color.white.opacity(0.10)).frame(height: 4)
                    .overlay(alignment: .leading) {
                        if let f = fraction {
                            GeometryReader { geo in
                                Capsule().fill(color)
                                    .frame(width: geo.size.width * min(max(f, 0), 1), height: 4)
                            }
                        }
                    }
            }
        }
    }
}

// MARK: - 01 首页
struct HomeView: View {
    @Binding var tab: Int
    @ObservedObject private var obd = TelemetryStore.shared
    @State private var showMine = false
    @State private var latestTrip: LocalTrip?
    @AppStorage("apex.vehicleName") private var vehicleName = "凯迪拉克 CT5"
    @AppStorage("apex.vehiclePlate") private var vehiclePlate = ""

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("APEX").font(.system(size: 30, weight: .heavy, design: .rounded))
                                .tracking(3).foregroundColor(.white)
                            Text(vehicleName).font(.subheadline).foregroundColor(DT.textSub)
                        }
                        Spacer()
                        Button { showMine = true } label: {
                            Image(systemName: "gearshape").font(.title3).foregroundColor(.white)
                                .frame(width: 42, height: 42)
                                .background(.ultraThinMaterial, in: Circle())
                        }.buttonStyle(PressScaleStyle())
                    }

                    GlassCard {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                HStack(spacing: 6) {
                                    Circle().fill(obd.isConnected ? DT.accent : DT.textAux)
                                        .frame(width: 9, height: 9)
                                    Text(obd.isConnected ? "\(obd.connectedName ?? "OBD") 已连接" : obd.statusText)
                                        .font(.caption).bold()
                                        .foregroundColor(obd.isConnected ? .black : DT.textSub)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(obd.isConnected ? DT.accent : Color.white.opacity(0.08),
                                            in: Capsule())
                                Spacer()
                                Text(obd.gearDisplayText)
                                    .font(.system(size: 22, weight: .heavy, design: .rounded))
                                    .foregroundColor(DT.accent)
                            }
                            Image(systemName: "car.side.fill")
                                .font(.system(size: 92))
                                .foregroundStyle(LinearGradient(
                                    colors: [.white.opacity(0.92), .white.opacity(0.30)],
                                    startPoint: .top, endPoint: .bottom))
                                .frame(maxWidth: .infinity)
                            HStack {
                                Text(vehiclePlate.isEmpty ? "未填车牌" : vehiclePlate)
                                    .font(.caption).foregroundColor(DT.textSub)
                                Spacer()
                                Text("总里程 -- km").font(.caption).foregroundColor(DT.textSub)
                            }
                        }
                    }

                    HStack(spacing: DT.cardSpacing) {
                        ParamCell(label: "车速", value: fmt(obd.speedKmh), unit: "km/h",
                                  fraction: obd.speedKmh.map { Double($0) / 240 })
                        ParamCell(label: "转速", value: fmt(obd.rpm), unit: "rpm",
                                  fraction: obd.rpm.map { Double($0) / 8000 }, color: DT.cyan)
                    }

                    GlassCard(radius: 24) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("剩余油量").font(.caption).foregroundColor(DT.textSub)
                            Text(obd.fuelPercent.map { String(format: "%.0f%%", $0) } ?? "--%")
                                .font(.system(size: 32, weight: .bold, design: .rounded))
                                .foregroundColor(.white).monospacedDigit()
                            Capsule().fill(Color.white.opacity(0.10)).frame(height: 6)
                                .overlay(alignment: .leading) {
                                    if let f = obd.fuelPercent {
                                        GeometryReader { geo in
                                            Capsule().fill(DT.accent)
                                                .frame(width: geo.size.width * min(max(f / 100, 0), 1), height: 6)
                                        }
                                    }
                                }
                        }
                    }

                    HStack(spacing: DT.cardSpacing) {
                        shortcut("驾驶舱", "竞速仪表", 1)
                        shortcut("故障诊断", obd.dtcChecked ? "\(obd.storedDTCs.count) 个当前码" : "未扫描", 3)
                        shortcut("实时数据", "标准 PID", 2)
                        shortcut("行程记录", latestTrip == nil ? "暂无" : "最近一次", 4)
                    }

                    Button { tab = 4 } label: {
                        GlassCard(radius: 24) {
                            HStack(spacing: 14) {
                                Image(systemName: "mappin.circle.fill")
                                    .font(.system(size: 32)).foregroundColor(DT.accent)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("我的行程").font(.headline).foregroundColor(.white)
                                    Text(latestTripText).font(.subheadline).foregroundColor(DT.textSub)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundColor(DT.textAux)
                            }
                        }
                    }.buttonStyle(.plain)
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
            .onAppear { latestTrip = TripDatabase.shared.allTrips(limit: 1).first }
            .sheet(isPresented: $showMine) {
                NavigationStack { MineView() }
            }
        }
    }

    private var latestTripText: String {
        guard let t = latestTrip else { return "暂无行程" }
        let km = t.distanceKm.map { String(format: "%.1f km", $0) } ?? "-- km"
        return "\(km) · \(zhDate(t.startTime))"
    }
    private func shortcut(_ title: String, _ sub: String, _ target: Int) -> some View {
        Button { tab = target } label: {
            GlassCard(radius: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline).bold().foregroundColor(.white)
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Text(sub).font(.caption2).foregroundColor(DT.textSub)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }.buttonStyle(PressScaleStyle())
    }
}

func zhDate(_ d: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "M月d日 HH:mm"
    return f.string(from: d)
}

// MARK: - 02 驾驶舱
struct CockpitView: View {
    @ObservedObject private var obd = TelemetryStore.shared
    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    PageHeader(title: "驾驶舱", subtitle: "竞速模式 · 实时遥测")
                    rpmGauge
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DT.cardSpacing), count: 3),
                              spacing: DT.cardSpacing) {
                        ParamCell(label: "冷却液", icon: "thermometer.medium", value: fmt(obd.coolantC), unit: "°C",
                                  fraction: obd.coolantC.map { Double($0) / 130 })
                        ParamCell(label: "机油温度", icon: "oilcan", value: fmt(obd.oilTempC), unit: "°C",
                                  fraction: obd.oilTempC.map { Double($0) / 150 }, color: DT.warn)
                        ParamCell(label: "变速箱", icon: "gearshape.2", value: fmt(obd.transTempC), unit: "°C",
                                  fraction: obd.transTempC.map { Double($0) / 130 }, color: DT.cyan)
                        ParamCell(label: "空气流量", icon: "wind", value: fmt(obd.mafGs), unit: "g/s",
                                  fraction: obd.mafGs.map { $0 / 150 })
                        ParamCell(label: "节气门", icon: "gauge.with.needle", value: fmt(obd.throttlePercent), unit: "%",
                                  fraction: obd.throttlePercent.map { Double($0) / 100 }, color: DT.cyan)
                        ParamCell(label: "电瓶电压", icon: "bolt", value: fmt(obd.voltage), unit: "V",
                                  fraction: obd.voltage.map { $0 / 16 })
                    }
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
        }
    }

    private var rpmGauge: some View {
        ZStack(alignment: .center) {
            Circle().trim(from: 0, to: 0.75)
                .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 16, lineCap: .round))
                .rotationEffect(.degrees(135))
                .frame(width: 300, height: 300)
            Circle().trim(from: 0.75 * 6500 / 8000, to: 0.75)
                .stroke(DT.error, style: StrokeStyle(lineWidth: 16, lineCap: .round))
                .rotationEffect(.degrees(135))
                .frame(width: 300, height: 300)
            if let rpm = obd.rpm {
                Circle().trim(from: 0, to: 0.75 * min(Double(rpm) / 8000, 1))
                    .stroke(DT.accent, style: StrokeStyle(lineWidth: 16, lineCap: .round))
                    .rotationEffect(.degrees(135))
                    .frame(width: 300, height: 300)
                    .animation(.easeOut(duration: 0.18), value: rpm)
            }
            VStack(alignment: .center, spacing: 2) {
                Text(obd.gearDisplayText)
                    .font(.system(size: 24, weight: .heavy, design: .rounded))
                    .foregroundColor(DT.accent)
                    .multilineTextAlignment(.center)
                Text(fmt(obd.speedKmh))
                    .font(.system(size: 84, weight: .heavy, design: .rounded))
                    .foregroundColor(.white).monospacedDigit()
                    .multilineTextAlignment(.center)
                Text("km/h · \(fmt(obd.rpm)) rpm")
                    .font(.subheadline).foregroundColor(DT.textSub).monospacedDigit()
                    .multilineTextAlignment(.center)
            }
            .frame(width: 300, height: 300, alignment: .center)
        }
        .frame(width: 320, height: 320, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 8)
    }
}

// MARK: - 03 数据（可自定义：勾选/拖动排序，本地保存）
struct DataView: View {
    @ObservedObject private var obd = TelemetryStore.shared
    @AppStorage("dataOrder") private var orderRaw: String = ""
    @AppStorage("dataHidden") private var hiddenRaw: String = ""
    @State private var editing = false

    private struct Item: Identifiable {
        let id: String; let label: String; let icon: String; let unit: String
        let value: String; let fraction: Double?
    }
    private var catalog: [Item] { [
        Item(id: "rpm", label: "转速", icon: "speedometer", unit: "rpm", value: fmt(obd.rpm), fraction: obd.rpm.map { Double($0) / 8000 }),
        Item(id: "speed", label: "车速", icon: "gauge.with.needle", unit: "km/h", value: fmt(obd.speedKmh), fraction: obd.speedKmh.map { Double($0) / 240 }),
        Item(id: "gear", label: "挡位", icon: "gearshift.layout.sixspeed", unit: "", value: obd.gearDisplayText, fraction: nil),
        Item(id: "coolant", label: "冷却液", icon: "thermometer.medium", unit: "°C", value: fmt(obd.coolantC), fraction: obd.coolantC.map { Double($0) / 130 }),
        Item(id: "oil", label: "机油温度", icon: "oilcan", unit: "°C", value: fmt(obd.oilTempC), fraction: obd.oilTempC.map { Double($0) / 150 }),
        Item(id: "trans", label: "变速箱", icon: "gearshape.2", unit: "°C", value: fmt(obd.transTempC), fraction: obd.transTempC.map { Double($0) / 130 }),
        Item(id: "fuel", label: "油量", icon: "fuelpump", unit: "%", value: fmt(obd.fuelPercent, digits: 0), fraction: obd.fuelPercent.map { $0 / 100 }),
        Item(id: "voltage", label: "电瓶电压", icon: "bolt", unit: "V", value: fmt(obd.voltage), fraction: obd.voltage.map { $0 / 16 }),
        Item(id: "throttle", label: "节气门", icon: "gauge.with.needle", unit: "%", value: fmt(obd.throttlePercent), fraction: obd.throttlePercent.map { Double($0) / 100 }),
        Item(id: "load", label: "发动机负荷", icon: "engine.combustion", unit: "%", value: fmt(obd.engineLoadPercent), fraction: obd.engineLoadPercent.map { Double($0) / 100 }),
        Item(id: "pedalD", label: "油门踏板 D", icon: "pedal.accelerator", unit: "%", value: fmt(obd.pedalDPercent), fraction: obd.pedalDPercent.map { Double($0) / 100 }),
        Item(id: "pedalE", label: "油门踏板 E", icon: "pedal.accelerator", unit: "%", value: fmt(obd.pedalEPercent), fraction: obd.pedalEPercent.map { Double($0) / 100 }),
        Item(id: "maf", label: "空气流量", icon: "wind", unit: "g/s", value: fmt(obd.mafGs), fraction: obd.mafGs.map { $0 / 150 }),
        Item(id: "intakeTemp", label: "进气温度", icon: "thermometer.low", unit: "°C", value: fmt(obd.intakeTempC), fraction: obd.intakeTempC.map { (Double($0) + 20) / 100 }),
        Item(id: "ambient", label: "环境温度", icon: "cloud.sun", unit: "°C", value: fmt(obd.ambientTempC), fraction: obd.ambientTempC.map { (Double($0) + 20) / 70 }),
        Item(id: "intakePressure", label: "进气压力", icon: "barometer", unit: "kPa", value: fmt(obd.intakePressureKPa, digits: 0), fraction: obd.intakePressureKPa.map { $0 / 200 }),
        Item(id: "fuelRate", label: "燃油流量\(obd.fuelRateEstimated ? "（估算）" : "")", icon: "drop", unit: "L/h", value: fmt(obd.fuelRateLph), fraction: obd.fuelRateLph.map { $0 / 30 }),
    ] }
    private var ordered: [Item] {
        let ids = orderRaw.split(separator: ",").map(String.init)
        let map = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        var out = ids.compactMap { map[$0] }
        out += catalog.filter { !ids.contains($0.id) }
        return out
    }
    private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }
    private func saveHidden(_ set: Set<String>) { hiddenRaw = set.sorted().joined(separator: ",") }

    var body: some View {
        NavigationStack {
            Group {
                if editing { editList } else { grid }
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
        }
    }
    private var header: some View {
        HStack(alignment: .top) {
            PageHeader(title: "实时数据", subtitle: "OBD 标准 PID · 无数据显 --")
            Spacer()
            Button(editing ? "完成" : "自定义") { editing.toggle() }
                .font(.subheadline.bold()).foregroundColor(DT.accent)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
        }
    }
    private var grid: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: DT.cardSpacing) {
                header
                LazyVGrid(columns: [GridItem(.flexible(), spacing: DT.cardSpacing),
                                    GridItem(.flexible(), spacing: DT.cardSpacing)],
                          spacing: DT.cardSpacing) {
                    ForEach(ordered.filter { !hidden.contains($0.id) }) { item in
                        ParamCell(label: item.label, icon: item.icon, value: item.value,
                                  unit: item.unit, fraction: item.fraction)
                    }
                }
                Text("不支持的参数保持 --，不估算冒充实测。点右上「自定义」勾选与排序。")
                    .font(.caption2).foregroundColor(DT.textAux)
            }
            .padding(DT.pagePadding)
        }
    }
    private var editList: some View {
        VStack(alignment: .leading, spacing: DT.cardSpacing) {
            header.padding(.horizontal, DT.pagePadding).padding(.top, DT.pagePadding)
            List {
                ForEach(ordered) { item in
                    HStack {
                        Image(systemName: item.icon).foregroundColor(DT.accent).frame(width: 28)
                        Text(item.label).foregroundColor(.white)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { !hidden.contains(item.id) },
                            set: { on in var set = hidden; if on { set.remove(item.id) } else { set.insert(item.id) }; saveHidden(set) }
                        )).labelsHidden().tint(DT.accent)
                    }
                    .listRowBackground(Color.white.opacity(0.06))
                }
                .onMove { from, to in
                    var ids = ordered.map(\.id); ids.move(fromOffsets: from, toOffset: to)
                    orderRaw = ids.joined(separator: ",")
                }
            }
            .scrollContentBackground(.hidden)
            .environment(\.editMode, .constant(.active))
        }
    }
}

// MARK: - 04 诊断
struct DiagnosticsView: View {
    @ObservedObject private var obd = TelemetryStore.shared
    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    PageHeader(title: "故障诊断", subtitle: "Mode 03 / 07 / 0A · PID 01")
                    GlassCard {
                        HStack(spacing: 14) {
                            Image(systemName: milIcon)
                                .font(.system(size: 40)).foregroundColor(milColor)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(milTitle).font(.headline).foregroundColor(.white)
                                Text("当前 \(countText(obd.storedDTCs, checked: obd.dtcChecked)) · 待定 \(countText(obd.pendingDTCs, checked: obd.pendingDTCChecked)) · 永久 \(countText(obd.permanentDTCs, checked: obd.permanentDTCChecked))")
                                    .font(.caption).foregroundColor(DT.textSub)
                            }
                            Spacer()
                            Button("重新扫描") {
                                if obd.isConnected { OBDManager.shared.readDTCs() }
                            }
                            .font(.caption).bold().foregroundColor(.black)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(obd.isConnected ? DT.accent : DT.textAux, in: Capsule())
                            .disabled(!obd.isConnected)
                        }
                    }
                    modeRow("当前故障码 Mode 03", obd.storedDTCs, obd.dtcChecked, DT.accent)
                    modeRow("待定故障码 Mode 07", obd.pendingDTCs, obd.pendingDTCChecked, DT.accent)
                    modeRow("永久故障码 Mode 0A", obd.permanentDTCs, obd.permanentDTCChecked, DT.warn)
                    GlassCard(radius: 24) {
                        HStack {
                            Circle().fill(DT.cyan).frame(width: 10, height: 10)
                            Text("排放监测就绪").foregroundColor(.white).bold()
                            Spacer()
                            Text(readinessText).foregroundColor(DT.cyan).bold().monospacedDigit()
                        }
                    }
                    ForEach(allCodes, id: \.self) { code in dtcCard(code) }
                    Text("冻结帧：\(obd.freezeFrameStatus)")
                        .font(.caption2).foregroundColor(DT.textAux)
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
        }
    }
    private var allCodes: [String] {
        Array(Set(obd.storedDTCs + obd.pendingDTCs + obd.permanentDTCs)).sorted()
    }
    private var milIcon: String {
        guard let s = obd.diagnosticStatus else { return "questionmark.circle" }
        return s.milOn ? "exclamationmark.triangle.fill" : "checkmark.circle"
    }
    private var milColor: Color {
        guard let s = obd.diagnosticStatus else { return DT.textAux }
        return s.milOn ? DT.error : DT.accent
    }
    private var milTitle: String {
        guard let s = obd.diagnosticStatus else { return "故障灯状态未读取" }
        return s.milOn ? "故障灯已点亮" : "故障灯未点亮"
    }
    private var readinessText: String {
        guard let s = obd.diagnosticStatus else { return "--" }
        let sup = s.monitors.filter { $0.supported }
        let done = sup.filter { $0.complete == true }.count
        return "\(done) / \(sup.count)"
    }
    private func countText(_ codes: [String], checked: Bool) -> String {
        checked ? "\(codes.count)" : "未确认"
    }
    private func modeRow(_ title: String, _ codes: [String], _ checked: Bool, _ color: Color) -> some View {
        GlassCard(radius: 24) {
            HStack {
                Circle().fill(color).frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundColor(.white).bold()
                    Text(checked ? "已确认" : "未确认（读取失败不等于无故障）")
                        .font(.caption2).foregroundColor(DT.textSub)
                }
                Spacer()
                Text(checked ? (codes.isEmpty ? "无" : "\(codes.count) 个") : "--")
                    .foregroundColor(color).bold()
            }
        }
    }
    private func dtcCard(_ code: String) -> some View {
        let info = DTCLibrary.info(for: code)
        return GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                Text(info.code).font(.title3).bold().foregroundColor(DT.warn)
                Text(info.nameCN).foregroundColor(.white).bold()
                Text(info.description).font(.caption).foregroundColor(DT.textSub)
                Text("可能原因：\(info.possibleCauses)").font(.caption).foregroundColor(DT.textSub)
                Text("建议检查：\(info.checkDirection)").font(.caption).foregroundColor(DT.textSub)
                Text(info.source).font(.caption2).foregroundColor(DT.textAux)
            }
        }
    }
}
