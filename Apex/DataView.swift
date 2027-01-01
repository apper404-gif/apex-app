import SwiftUI

// MARK: - 03 数据（v9：DriveOS 扁平可视化；自定义勾选/排序保留）
struct DataView: View {
    @ObservedObject private var obd = TelemetryStore.shared
    @AppStorage("dataOrder") private var orderRaw: String = ""
    @AppStorage("dataHidden") private var hiddenRaw: String = ""
    @State private var editing = false
    @State private var mode = 0 // 0 实时
    @State private var showDiagnostics = false
    @State private var rpmSamples: [(date: Date, value: Double)] = []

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
    private func visible(_ id: String) -> Bool { !hidden.contains(id) }

    var body: some View {
        NavigationStack {
            Group {
                if editing { editList } else { content }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationBarHidden(true)
            .onAppear { noteRPM() }
            .onChange(of: obd.rpm) { _, _ in noteRPM() }
        }
    }

    private func noteRPM() {
        guard let rpm = obd.rpm else { return }
        let now = Date()
        if let last = rpmSamples.last, now.timeIntervalSince(last.date) < 0.12 { return }
        rpmSamples.append((now, Double(rpm)))
        rpmSamples.removeAll { now.timeIntervalSince($0.date) > 30 }
        if rpmSamples.count > 240 { rpmSamples.removeFirst(rpmSamples.count - 240) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                Text("APE").font(.system(size: 28, weight: .heavy, design: .rounded)).foregroundColor(.white)
                Text("X").font(.system(size: 28, weight: .heavy, design: .rounded)).foregroundColor(DT.accent)
            }
            Spacer()
            HStack(spacing: 6) {
                Circle().fill(obd.isDataValid ? DT.accent : DT.textAux).frame(width: 8, height: 8)
                Text(obd.isDataValid ? "\(obd.connectedName ?? "AD20") 已连接" : obd.statusText)
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 12)).foregroundColor(DT.textSub)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Button { showDiagnostics = true } label: {
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 14, weight: .semibold))
                    .foregroundColor(DT.accent)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .sheet(isPresented: $showDiagnostics) { DiagnosticsView() }
            .onAppear {
                if UserDefaults.standard.bool(forKey: "apex.openDiagnostics") {
                    UserDefaults.standard.set(false, forKey: "apex.openDiagnostics")
                    showDiagnostics = true
                }
            }
            Button { editing = true } label: {
                HStack(spacing: 6) {
                    Text("自定义").font(.system(size: 14, weight: .semibold))
                    Image(systemName: "slider.horizontal.3").font(.system(size: 13))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var segmented: some View {
        HStack(spacing: 0) {
            segment("实时", 0)
            Button { showDiagnostics = true } label: {
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 14, weight: .semibold))
                    .foregroundColor(DT.accent)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .sheet(isPresented: $showDiagnostics) { DiagnosticsView() }
            .onAppear {
                if UserDefaults.standard.bool(forKey: "apex.openDiagnostics") {
                    UserDefaults.standard.set(false, forKey: "apex.openDiagnostics")
                    showDiagnostics = true
                }
            }
            Button { editing = true } label: {
                Text("自定义").font(.system(size: 17, weight: .semibold)).foregroundColor(DT.textSub)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
            }
        }
        .padding(4)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    private func segment(_ title: String, _ value: Int) -> some View {
        Button { mode = value } label: {
            Text(title).font(.system(size: 17, weight: .bold))
                .foregroundColor(mode == value ? .black : DT.textSub)
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(mode == value ? DT.accent : Color.clear,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    private var content: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                header
                segmented
                hero
                featuredGrid
                allData
                Text("不支持的参数保持 --，不估算冒充实测。点「自定义」勾选与排序。")
                    .font(.caption2).foregroundColor(DT.textAux)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 96)
        }
    }

    private var hero: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 6) {
                Text("转速").font(.system(size: 15, weight: .semibold)).foregroundColor(DT.textSub)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(fmt(obd.rpm)).font(.system(size: 58, weight: .heavy, design: .rounded))
                        .foregroundColor(.white).monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
                    Text("rpm").font(.system(size: 14, weight: .semibold)).foregroundColor(DT.textSub)
                }
                ledBar(fraction: obd.rpm.map { Double($0) / 8000 })
                HStack { Text("0"); Spacer(); Text("2k"); Spacer(); Text("4k"); Spacer(); Text("6k"); Spacer(); Text("8k") }
                    .font(.system(size: 11)).foregroundColor(DT.textAux).monospacedDigit()
            }
            .frame(maxWidth: .infinity)
            Divider().frame(height: 150).overlay(Color.white.opacity(0.12))
            VStack(spacing: 4) {
                Text(obd.gearDisplayText)
                    .font(.system(size: 76, weight: .heavy, design: .rounded))
                    .foregroundColor(DT.accent).lineLimit(1).minimumScaleFactor(0.45)
                Text("挡位").font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                Text(gearCaption)
                    .font(.system(size: 12, weight: .bold)).foregroundColor(DT.accent)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(DT.accent.opacity(0.55), lineWidth: 1))
            }
            .frame(width: 104)
            Divider().frame(height: 150).overlay(Color.white.opacity(0.12))
            VStack(spacing: 6) {
                Text("车速").font(.system(size: 15, weight: .semibold)).foregroundColor(DT.textSub)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(fmt(obd.speedKmh)).font(.system(size: 58, weight: .heavy, design: .rounded))
                        .foregroundColor(.white).monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
                    Text("km/h").font(.system(size: 14, weight: .semibold)).foregroundColor(DT.textSub)
                }
                ledBar(fraction: obd.speedKmh.map { Double($0) / 200 })
                HStack { Text("0"); Spacer(); Text("40"); Spacer(); Text("80"); Spacer(); Text("120"); Spacer(); Text("160"); Spacer(); Text("200") }
                    .font(.system(size: 11)).foregroundColor(DT.textAux).monospacedDigit()
                Text(speedCaption).font(.system(size: 12)).foregroundColor(DT.textAux)
            }
            .frame(maxWidth: .infinity)
        }
    }
    private var gearCaption: String {
        switch obd.gearDisplayText {
        case "P": return "PARK"
        case "R": return "REVERSE"
        case "N": return "NEUTRAL"
        case "--": return "无数据"
        default: return obd.gearDisplayText.hasPrefix("M") ? "MANUAL" : "DRIVE"
        }
    }
    private var speedCaption: String {
        guard let s = obd.speedKmh else { return "无数据" }
        return s == 0 ? "静止" : "行驶中"
    }
    private func ledBar(fraction: Double?) -> some View {
        HStack(spacing: 3) {
            ForEach(0..<12, id: \.self) { i in
                RoundedRectangle(cornerRadius: 3)
                    .fill((fraction ?? 0) * 12 > Double(i) ? DT.accent : Color.white.opacity(0.10))
                    .frame(height: 18)
            }
        }
    }

    private func trendCard(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "waveform.path.ecg").foregroundColor(DT.accent)
                Text("转速趋势").font(.system(size: 17, weight: .bold)).foregroundColor(.white)
                Spacer()
                Text("近30秒").font(.system(size: 13)).foregroundColor(DT.textSub)
            }
            if rpmSamples.count >= 2 {
                Canvas { ctx, size in
                    let values = rpmSamples.map(\.value)
                    let lo = max(0, (values.min() ?? 0) - 200)
                    let hi = max(lo + 300, (values.max() ?? 0) + 200)
                    func point(_ i: Int) -> CGPoint {
                        let x = size.width * CGFloat(i) / CGFloat(max(rpmSamples.count - 1, 1))
                        let y = size.height - CGFloat((values[i] - lo) / (hi - lo)) * size.height
                        return CGPoint(x: x, y: y)
                    }
                    var area = Path()
                    area.move(to: CGPoint(x: 0, y: size.height))
                    for i in values.indices { area.addLine(to: point(i)) }
                    area.addLine(to: CGPoint(x: size.width, y: size.height))
                    area.closeSubpath()
                    ctx.fill(area, with: .color(DT.accent.opacity(0.18)))
                    var line = Path()
                    line.move(to: point(0))
                    for i in 1..<values.count { line.addLine(to: point(i)) }
                    ctx.stroke(line, with: .color(DT.accent),
                               style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    let last = point(values.count - 1)
                    ctx.fill(Path(ellipseIn: CGRect(x: last.x - 5, y: last.y - 5, width: 10, height: 10)),
                             with: .color(DT.accent))
                }
                .frame(height: height)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05))
                    Text("--").font(.system(size: 28, weight: .heavy, design: .rounded)).foregroundColor(DT.textAux)
                }
                .frame(height: height)
            }
            HStack { Text("-30s"); Spacer(); Text("-15s"); Spacer(); Text("现在") }
                .font(.system(size: 12)).foregroundColor(DT.textAux)
        }
    }

    private var featuredGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            if visible("throttle") { ringCard(label: "节气门", icon: "gauge.with.needle", value: obd.throttlePercent, caption: "全开 100%") }
            if visible("load") { ringCard(label: "发动机负荷", icon: "gauge.with.needle", value: obd.engineLoadPercent, caption: "全负荷 100%") }
            if visible("oil") { oilCard }
            if visible("voltage") { voltageCard }
        }
    }
    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
    private func iconChip(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 20, weight: .medium)).foregroundColor(.white)
            .frame(width: 44, height: 44)
            .background(Color.white.opacity(0.09), in: Circle())
    }
    private func ringCard(label: String, icon: String, value: Int?, caption: String) -> some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    iconChip(icon)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label).font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            Text(fmt(value)).font(.system(size: 34, weight: .heavy, design: .rounded))
                                .foregroundColor(.white).monospacedDigit()
                            Text("%").font(.system(size: 16, weight: .semibold)).foregroundColor(DT.textSub)
                        }
                    }
                }
                ZStack {
                    Circle().trim(from: 0, to: 0.75)
                        .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 11, lineCap: .round))
                        .rotationEffect(.degrees(135))
                    if let value {
                        Circle().trim(from: 0, to: 0.75 * min(max(Double(value) / 100, 0), 1))
                            .stroke(DT.accent, style: StrokeStyle(lineWidth: 11, lineCap: .round))
                            .rotationEffect(.degrees(135))
                    }
                }
                .frame(width: 92, height: 92)
                .frame(maxWidth: .infinity)
                Text(caption).font(.system(size: 12)).foregroundColor(DT.textAux)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
    private var oilCard: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    iconChip("oilcan")
                    VStack(alignment: .leading, spacing: 1) {
                        Text("机油温度").font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            Text(fmt(obd.oilTempC)).font(.system(size: 34, weight: .heavy, design: .rounded))
                                .foregroundColor(.white).monospacedDigit()
                            Text("°C").font(.system(size: 16, weight: .semibold)).foregroundColor(DT.textSub)
                        }
                    }
                }
                HStack(alignment: .bottom, spacing: 10) {
                    ZStack(alignment: .bottom) {
                        Capsule().fill(Color.white.opacity(0.10)).frame(width: 18, height: 92)
                        if let t = obd.oilTempC {
                            Capsule().fill(DT.accent)
                                .frame(width: 18, height: max(10, 92 * min(max((Double(t) + 40) / 160, 0), 1)))
                        }
                        Circle().fill(DT.accent).frame(width: 28, height: 28).offset(y: 4)
                    }
                    VStack(alignment: .leading, spacing: 42) {
                        Text("120°C").font(.system(size: 12)).foregroundColor(DT.textAux)
                        Text("-40°C").font(.system(size: 12)).foregroundColor(DT.textAux)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
    private var voltageCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    iconChip("bolt")
                    VStack(alignment: .leading, spacing: 1) {
                        Text("电瓶电压").font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            Text(fmt(obd.voltage)).font(.system(size: 34, weight: .heavy, design: .rounded))
                                .foregroundColor(DT.accent).monospacedDigit()
                            Text("V").font(.system(size: 16, weight: .semibold)).foregroundColor(DT.textSub)
                        }
                    }
                }
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.25), lineWidth: 2)
                        .frame(height: 42)
                    if let v = obd.voltage {
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: 7).fill(DT.accent)
                                .frame(width: max(0, (geo.size.width - 8) * min(max((v - 11) / 4, 0), 1)), height: 34)
                                .offset(x: 4, y: 4)
                        }
                        .frame(height: 42)
                    }
                }
                HStack { Text("11V"); Spacer(); Text("12V"); Spacer(); Text("13V"); Spacer(); Text("14V"); Spacer(); Text("15V") }
                    .font(.system(size: 11)).foregroundColor(DT.textAux).monospacedDigit()
                Text(voltageCaption).font(.system(size: 12)).foregroundColor(DT.textAux)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
    private var voltageCaption: String {
        guard let v = obd.voltage else { return "无数据" }
        if v >= 13.2 { return "● 正常 · 充电中" }
        if v >= 12.0 { return "● 正常" }
        return "● 电压偏低"
    }

    private var featuredIDs: Set<String> { ["rpm", "speed", "gear", "throttle", "load", "oil", "voltage"] }
    private var allData: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Rectangle().fill(DT.accent).frame(width: 4, height: 22)
                Text("全部数据").font(.system(size: 22, weight: .bold)).foregroundColor(.white)
                Spacer()
                Button { showDiagnostics = true } label: {
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 14, weight: .semibold))
                    .foregroundColor(DT.accent)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .sheet(isPresented: $showDiagnostics) { DiagnosticsView() }
            .onAppear {
                if UserDefaults.standard.bool(forKey: "apex.openDiagnostics") {
                    UserDefaults.standard.set(false, forKey: "apex.openDiagnostics")
                    showDiagnostics = true
                }
            }
            Button { editing = true } label: {
                    HStack(spacing: 2) {
                        Text("更多").font(.system(size: 14))
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(DT.textSub)
                }
            }
            .padding(.bottom, 8)
            ForEach(ordered.filter { !hidden.contains($0.id) && !featuredIDs.contains($0.id) }) { item in
                dataRow(item)
                Divider().overlay(Color.white.opacity(0.10))
            }
        }
    }
    private func dataRow(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: item.icon).font(.system(size: 20, weight: .medium))
                    .foregroundColor(item.id == "fuel" ? .black : .white)
                    .frame(width: 46, height: 46)
                    .background(item.id == "fuel" ? DT.accent : Color.white.opacity(0.09), in: Circle())
                Text(item.label).font(.system(size: 19, weight: .semibold)).foregroundColor(.white)
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(item.value).font(.system(size: 38, weight: .heavy, design: .rounded))
                        .foregroundColor(.white).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                    Text(item.unit).font(.system(size: 15, weight: .semibold)).foregroundColor(DT.textSub)
                    if item.id == "fuel" { Text("剩余").font(.system(size: 14)).foregroundColor(DT.textSub) }
                }
            }
            if item.id == "fuel" {
                fuelTank
            } else if item.id == "maf" {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(0..<4, id: \.self) { i in
                        Capsule().fill(DT.accent)
                            .frame(width: max(24, 220 * (item.fraction ?? 0) * (1 - Double(i) * 0.16)), height: 4)
                    }
                }
                .padding(.leading, 58)
            } else {
                Capsule().fill(Color.white.opacity(0.10)).frame(height: 5)
                    .overlay(alignment: .leading) {
                        if let f = item.fraction {
                            GeometryReader { geo in
                                Capsule().fill(DT.accent)
                                    .frame(width: geo.size.width * min(max(f, 0), 1), height: 5)
                            }
                        }
                    }
                    .padding(.leading, 58)
            }
        }
        .padding(.vertical, 14)
    }
    private var fuelTank: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.10)).frame(height: 64)
            if let f = obd.fuelPercent {
                GeometryReader { geo in
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(DT.accent)
                        .frame(width: max(0, (geo.size.width - 10) * min(max(f / 100, 0), 1)), height: 34)
                        .offset(x: 5, y: 25)
                }
                .frame(height: 64)
            }
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("满"); Text("3/4"); Text("1/2"); Text("1/4"); Text("空")
                }
                .font(.system(size: 10)).foregroundColor(DT.textAux)
                Spacer()
                Image(systemName: "fuelpump.fill").font(.system(size: 34)).foregroundColor(.white)
                    .padding(10).background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
    }

    private var editHeader: some View {
        HStack(alignment: .top) {
            PageHeader(title: "实时数据", subtitle: "OBD 标准 PID · 无数据显 --")
            Spacer()
            Button("完成") { editing = false }
                .font(.subheadline.bold()).foregroundColor(DT.accent)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.white.opacity(0.08), in: Capsule())
        }
    }
    private var editList: some View {
        VStack(alignment: .leading, spacing: DT.cardSpacing) {
            editHeader.padding(.horizontal, DT.pagePadding).padding(.top, DT.pagePadding)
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
