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

// 最近一次行程轨迹缩略图：真实轨迹点折线，本地无点时凭据拉 trail 并缓存
private struct TripTrackThumbnail: View {
    let trip: LocalTrip
    @State private var coords: [(lat: Double, lon: Double)] = []
    @State private var loaded = false
    var body: some View {
        ZStack {
            if coords.count >= 2 {
                Canvas { ctx, size in
                    let lats = coords.map(\.lat), lons = coords.map(\.lon)
                    let cosLat = cos((lats.reduce(0, +) / Double(lats.count)) * .pi / 180)
                    let xs = lons.map { $0 * cosLat }
                    let minX = xs.min() ?? 0, maxX = xs.max() ?? 1
                    let minY = lats.min() ?? 0, maxY = lats.max() ?? 1
                    let pad: CGFloat = 8
                    let sx = (size.width - pad * 2) / CGFloat(max(maxX - minX, 1e-9))
                    let sy = (size.height - pad * 2) / CGFloat(max(maxY - minY, 1e-9))
                    let s = min(sx, sy)
                    let ox = size.width - pad - CGFloat(maxX - minX) * s
                    let oy = (size.height - CGFloat(maxY - minY) * s) / 2
                    func pt(_ i: Int) -> CGPoint {
                        CGPoint(x: ox + CGFloat(xs[i] - minX) * s,
                                y: size.height - oy - CGFloat(lats[i] - minY) * s)
                    }
                    var path = Path()
                    path.move(to: pt(0))
                    for i in 1..<coords.count { path.addLine(to: pt(i)) }
                    ctx.stroke(path, with: .color(DT.accent),
                               style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    ctx.fill(Path(ellipseIn: CGRect(x: pt(0).x - 3, y: pt(0).y - 3, width: 6, height: 6)),
                             with: .color(.green))
                    let last = pt(coords.count - 1)
                    ctx.fill(Path(ellipseIn: CGRect(x: last.x - 3, y: last.y - 3, width: 6, height: 6)),
                             with: .color(.white))
                }
            } else {
                Text(loaded ? "暂无轨迹" : "加载中")
                    .font(.caption2).foregroundColor(DT.textAux)
            }
        }
        .frame(width: 88, height: 68)
        .task(id: trip.id) { await load() }
    }
    @MainActor
    private func load() async {
        let local = TripDatabase.shared.points(for: trip)
        if local.count >= 2 {
            coords = local.map { ($0.latitude, $0.longitude) }
        } else if trip.source == "legacy_trail",
                  let legacyID = trip.legacyID, !legacyID.hasPrefix("hash-"),
                  let cred = TrailCredentials.load() {
            if let pts = try? await TrailHistoryClient.shared.tripTrack(cred: cred, tripID: legacyID) {
                coords = pts.map { ($0.lat, $0.lon) }
                if coords.count >= 2 {
                    TripDatabase.shared.insertPoints(pts.enumerated().map { i, p in
                        LocalTripPoint(tripID: trip.id, latitude: p.lat, longitude: p.lon,
                                       altitude: nil, speedKmh: p.speed,
                                       timestamp: trip.startTime.addingTimeInterval(Double(i)))
                    })
                }
            }
        }
        loaded = true
    }
}

// MARK: - 01 首页
struct HomeView: View {
    @Binding var tab: Int
    @ObservedObject private var obd = TelemetryStore.shared
    @State private var showMine = false
    @State private var showPerformance = false
    @State private var showData = false
    @State private var showDiagnostics = false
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
                                    Circle().fill(obd.isDataValid ? DT.accent : DT.textAux)
                                        .frame(width: 9, height: 9)
                                    Text(obd.isDataValid ? "\(obd.connectedName ?? "OBD") · 实时数据正常" : obd.statusText)
                                        .font(.caption).bold()
                                        .foregroundColor(obd.isDataValid ? .black : DT.textSub)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(obd.isDataValid ? DT.accent : Color.white.opacity(0.08),
                                            in: Capsule())
                                Spacer()
                                Text(obd.gearDisplayText)
                                    .font(.system(size: 22, weight: .heavy, design: .rounded))
                                    .foregroundColor(DT.accent)
                            }
                            Image("CT5Side")
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity)
                                .frame(height: 118)
                                .padding(.horizontal, 6)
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
                        diagnosticsShortcut
                        performanceShortcut
                        dataShortcut
                    }

                    if let t = latestTrip {
                        NavigationLink { TripDetailView(trip: t) } label: { latestTripCard }
                            .buttonStyle(.plain)
                    } else {
                        Button { tab = 3 } label: { latestTripCard }.buttonStyle(.plain)
                    }
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
            .onAppear { latestTrip = TripMerger.merge(TripDatabase.shared.allTrips(limit: 50)).first }
            .sheet(isPresented: $showMine) {
                NavigationStack { MineView() }
            }
            .fullScreenCover(isPresented: $showData) {
                ZStack(alignment: .topTrailing) {
                    ApexBackground().ignoresSafeArea()
                    DataView().padding(.top, 44)
                    closeButton { showData = false }
                }
            }
            .fullScreenCover(isPresented: $showDiagnostics) {
                ZStack(alignment: .topTrailing) {
                    ApexBackground().ignoresSafeArea()
                    DiagnosticsView().padding(.top, 44)
                    closeButton { showDiagnostics = false }
                }
            }
            .fullScreenCover(isPresented: $showPerformance) {
                PerformanceView()
            }
        }
    }

    private func closeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 15, weight: .bold))
                .foregroundColor(.white).frame(width: 40, height: 40)
                .background(Color.white.opacity(0.12), in: Circle())
        }
        .padding(.top, 46).padding(.trailing, 18)
    }
    private var latestTripCard: some View {
        GlassCard(radius: 24) {
            HStack(spacing: 10) {
                Image(systemName: "mappin.circle.fill")
                    .font(.system(size: 32)).foregroundColor(DT.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("我的行程").font(.headline).foregroundColor(.white)
                    if let t = latestTrip {
                        Text(t.startLocation ?? t.startAddress ?? "--")
                            .font(.subheadline).foregroundColor(.white)
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down").font(.caption2)
                            Text(t.endLocation ?? t.endAddress ?? "--")
                                .lineLimit(1)
                        }
                        .font(.subheadline).foregroundColor(DT.textSub)
                    }
                    Text(latestTripText).font(.caption).foregroundColor(DT.textAux)
                }
                Spacer(minLength: 4)
                if let t = latestTrip {
                    TripTrackThumbnail(trip: t)
                }
                Image(systemName: "chevron.right").foregroundColor(DT.textAux)
            }
        }
    }
    private var latestTripText: String {
        guard let t = latestTrip else { return "暂无行程" }
        let km = t.distanceKm.map { String(format: "%.1f km", $0) } ?? "-- km"
        return "\(km) · \(zhDate(t.startTime))"
    }
    private var dataShortcut: some View {
        Button { showData = true } label: {
            GlassCard(radius: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("详细数据").font(.subheadline).bold().foregroundColor(.white)
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Text("全部参数").font(.caption2).foregroundColor(DT.textSub)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }.buttonStyle(PressScaleStyle())
    }
    private var performanceShortcut: some View {
        Button { showPerformance = true } label: {
            GlassCard(radius: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("0-100测速").font(.subheadline).bold().foregroundColor(.white)
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Text("加速计时").font(.caption2).foregroundColor(DT.textSub)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }.buttonStyle(PressScaleStyle())
    }
    private var diagnosticsShortcut: some View {
        Button {
            showDiagnostics = true
        } label: {
            GlassCard(radius: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("故障诊断").font(.subheadline).bold().foregroundColor(.white)
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Text(obd.dtcChecked ? "\(obd.storedDTCs.count) 个当前码" : "未扫描")
                        .font(.caption2).foregroundColor(DT.textSub)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }.buttonStyle(PressScaleStyle())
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

// MARK: - 03 数据见 DataView.swift（v9 扁平可视化）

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
                                if obd.isSessionReady { OBDManager.shared.readDTCs() }
                            }
                            .font(.caption).bold().foregroundColor(.black)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(obd.isSessionReady ? DT.accent : DT.textAux, in: Capsule())
                            .disabled(!obd.isSessionReady)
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
