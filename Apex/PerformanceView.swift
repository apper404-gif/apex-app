import SwiftUI

// MARK: - 0-100 km/h 加速测速（驾驶舱圆弧版，OBD 车速采样，本地记录）
struct PerformanceView: View {
    @ObservedObject private var obd = TelemetryStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private enum Phase: String { case idle, armed, running, finished, invalid }
    private struct Run: Codable, Identifiable {
        var id = UUID()
        var date: Date
        var total: Double
        var to60: Double?
        var distanceM: Double
        var maxRPM: Int?
    }
    private struct Sample { let date: Date; let speed: Double }

    @State private var phase: Phase = .idle
    @State private var samples: [Sample] = []
    @State private var startDate: Date?
    @State private var split60: Double?
    @State private var result: Run?
    @State private var message = "停车静止后点「准备测速」，起步自动计时，到 100 km/h 自动停止。"
    @State private var history: [Run] = []
    @State private var tick = Date()
    @State private var maxRPM: Int?

    private let historyKey = "apex.performance.0to100.history"
    /// 0-100 按 OBD 原始车速判定（老大定：不用 +3 校准后数据、不用 GPS）；
    /// 界面车速显示仍为 +3 校准值。
    private var speed: Double? { obd.speedKmh.map(Double.init) }
    private var elapsed: Double {
        if let result { return result.total }
        guard let startDate, phase == .running else { return 0 }
        return max(0, tick.timeIntervalSince(startDate))
    }
    private var best: Run? { history.min(by: { $0.total < $1.total }) }
    private var phaseText: String {
        switch phase {
        case .idle: return "待准备"
        case .armed: return "已准备 · 等待起步"
        case .running: return "计时中"
        case .finished: return "完成"
        case .invalid: return "本次无效"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    header
                    statusBar
                    gauge
                    Text(message)
                        .font(.system(size: 13)).foregroundColor(DT.textSub)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .multilineTextAlignment(.center)
                    stats
                    actionButton
                    historyStrip
                    historySection
                    Text("计时使用 OBD 原始车速采样（不用 GPS、不含 +3 显示校准），对 0 / 60 / 100 km/h 交点做线性插值；采样间隔约 0.3-0.9 秒会影响精度，成绩含采样质量误差。请在封闭场地测试。")
                        .font(.caption2).foregroundColor(DT.textAux)
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
            .onAppear { loadHistory(); noteSpeed() }
            .onChange(of: obd.speedKmh) { _, _ in noteSpeed() }
            .onChange(of: obd.isDataValid) { _, valid in
                if !valid, phase == .armed || phase == .running {
                    phase = .invalid
                    message = "OBD 数据中断，本次测速无效。重新连接后停车再测。"
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase != .active, phase == .armed || phase == .running {
                    phase = .invalid
                    message = "App 进入后台，本次测速无效。回前台停车后重新准备。"
                }
            }
            .onReceive(Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()) { now in
                tick = now
                // 准备等待期间持续刷新静止基线样本：起步插值只能用起步前
                // 最近一个静止样本，绝不能把等待时间算进成绩（R3.0 P0-2）。
                if phase == .armed, let speed, speed <= 1 {
                    samples = [Sample(date: now, speed: speed)]
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            PageHeader(title: "0-100 测速", subtitle: "竞速模式 · 自动起停")
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                    .frame(width: 42, height: 42)
                    .background(.ultraThinMaterial, in: Circle())
            }.buttonStyle(PressScaleStyle())
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle().fill(phase == .invalid ? DT.error : DT.accent).frame(width: 9, height: 9)
            Text(phaseText).font(.subheadline).bold().foregroundColor(.white)
            Spacer()
            Text("--").font(.subheadline).bold().foregroundColor(DT.accent).monospacedDigit()
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.ultraThinMaterial.opacity(0.55), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background(DT.card.opacity(0.45), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .stroke(Color.white.opacity(0.14), lineWidth: 1))
    }

    private var gauge: some View {
        ZStack {
            Circle().trim(from: 0, to: 0.75)
                .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 16, lineCap: .round))
                .rotationEffect(.degrees(135))
                .frame(width: 300, height: 300)
            if let speed {
                Circle().trim(from: 0, to: 0.75 * min(max(speed / 100, 0), 1))
                    .stroke(DT.accent, style: StrokeStyle(lineWidth: 16, lineCap: .round))
                    .rotationEffect(.degrees(135))
                    .frame(width: 300, height: 300)
                    .shadow(color: DT.accent.opacity(0.45), radius: 10)
                    .animation(.easeOut(duration: 0.18), value: speed)
            }
            ForEach([0, 20, 40, 60, 80, 100], id: \.self) { mark in
                Text("\(mark)")
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(DT.textSub)
                    .monospacedDigit()
                    .offset(scaleOffset(mark))
            }
            VStack(spacing: 4) {
                VStack(spacing: 0) {
                    Text(obd.gearDisplayText)
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                        .foregroundColor(DT.accent).lineLimit(1).minimumScaleFactor(0.7)
                    Text(gearCaption)
                        .font(.system(size: 9, weight: .heavy)).foregroundColor(DT.accent)
                }
                .padding(.horizontal, 14).padding(.vertical, 5)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(DT.accent.opacity(0.55), lineWidth: 1))
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.2f", elapsed))
                        .font(.system(size: 76, weight: .heavy, design: .rounded))
                        .foregroundColor(.white).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                    Text("s").font(.system(size: 22, weight: .bold)).foregroundColor(DT.textSub)
                }
                Text("车速 \(fmt(obd.calibratedSpeedKmh)) km/h · 转速 \(fmt(obd.rpm)) rpm")
                    .font(.subheadline).foregroundColor(DT.textSub).monospacedDigit()
            }
            .frame(width: 280, height: 300, alignment: .center)
        }
        .frame(width: 320, height: 320, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 4)
    }

    private func scaleOffset(_ mark: Int) -> CGSize {
        // 270° 圆弧：0 在左下，100 在右下；刻度放在弧线内侧。
        let angle = (135.0 + 270.0 * Double(mark) / 100.0) * Double.pi / 180.0
        let radius = 124.0
        return CGSize(width: CGFloat(cos(angle) * radius), height: CGFloat(sin(angle) * radius))
    }

    private var gearCaption: String {
        let gear = obd.gearDisplayText.uppercased()
        if gear.hasPrefix("P") { return "PARK" }
        if gear.hasPrefix("R") { return "REVERSE" }
        if gear.hasPrefix("N") { return "NEUTRAL" }
        if gear.hasPrefix("D") || gear.hasPrefix("M") { return "DRIVE" }
        return "NO DATA"
    }

    private var stats: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DT.cardSpacing), count: 3),
                  spacing: DT.cardSpacing) {
            statCard("0-60 km/h", split60.map { String(format: "%.2f", $0) } ?? "--", "s", fraction: split60.map { min($0 / 10, 1) })
            statCard("0-100 km/h", result.map { String(format: "%.2f", $0.total) } ?? "--", "s", fraction: result.map { min($0.total / 15, 1) })
            statCard("加速距离", result.map { String(format: "%.0f", $0.distanceM) } ?? "--", "m", fraction: result.map { min($0.distanceM / 300, 1) })
            statCard("历史最佳", best.map { String(format: "%.2f", $0.total) } ?? "--", "s",
                     fraction: best.map { min($0.total / 15, 1) }, valueColor: DT.accent)
            statCard("节气门", fmt(obd.throttlePercent), "%",
                     fraction: obd.throttlePercent.map { Double($0) / 100 }, icon: "gauge.with.needle", iconColor: DT.cyan)
            statCard("电瓶电压", fmt(obd.voltage), "V",
                     fraction: obd.voltage.map { $0 / 16 }, icon: "bolt.fill", iconColor: DT.accent)
        }
    }

    private func statCard(_ label: String, _ value: String, _ unit: String,
                          fraction: Double?, icon: String? = nil,
                          iconColor: Color = DT.accent, valueColor: Color = .white) -> some View {
        GlassCard(radius: 24) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 5) {
                    if let icon {
                        Image(systemName: icon).font(.caption).foregroundColor(iconColor)
                    }
                    Text(label).font(.caption).foregroundColor(DT.textSub)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(value)
                        .font(.system(size: 27, weight: .heavy, design: .rounded))
                        .foregroundColor(valueColor).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.65)
                    Text(unit).font(.caption).foregroundColor(DT.textSub)
                }
                Capsule().fill(Color.white.opacity(0.10)).frame(height: 4)
                    .overlay(alignment: .leading) {
                        if let fraction {
                            GeometryReader { geo in
                                Capsule().fill(DT.accent)
                                    .frame(width: geo.size.width * min(max(fraction, 0), 1), height: 4)
                            }
                        }
                    }
            }
        }
    }

    private var actionButton: some View {
        Button(action: primaryAction) {
            HStack(spacing: 8) {
                Text(actionTitle).font(.system(size: 18, weight: .heavy))
                if phase != .armed && phase != .running {
                    Image(systemName: "chevron.right").font(.system(size: 15, weight: .heavy))
                }
            }
            .foregroundColor(phase == .armed || phase == .running ? .white : .black)
            .frame(maxWidth: .infinity).padding(.vertical, 17)
            .background(phase == .armed || phase == .running ? Color.white.opacity(0.12) : DT.accent,
                        in: Capsule())
            .shadow(color: phase == .armed || phase == .running ? .clear : DT.accent.opacity(0.35), radius: 14)
        }.buttonStyle(PressScaleStyle())
    }

    private var actionTitle: String {
        switch phase {
        case .idle: return "准备测速"
        case .armed, .running: return "取消本次"
        case .finished, .invalid: return "再测一次"
        }
    }

    private var historyStrip: some View {
        HStack(spacing: 8) {
            Rectangle().fill(DT.accent).frame(width: 4, height: 22)
            if let best {
                Text("历史最佳 ").font(.headline).foregroundColor(.white)
                + Text(String(format: "%.2fs", best.total)).font(.headline).bold().foregroundColor(DT.accent)
                + Text(history.first.map { " · 上次 \(String(format: "%.2fs", $0.total))" } ?? "")
                    .font(.subheadline).foregroundColor(DT.textSub)
            } else {
                Text("暂无历史记录").font(.headline).foregroundColor(.white)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundColor(DT.textAux)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(.ultraThinMaterial.opacity(0.55), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background(DT.card.opacity(0.45), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .stroke(Color.white.opacity(0.14), lineWidth: 1))
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Rectangle().fill(DT.accent).frame(width: 4, height: 22)
                Text("历史记录").font(.system(size: 20, weight: .bold)).foregroundColor(.white)
                Spacer()
                if !history.isEmpty {
                    Button("清空") { history = []; saveHistory() }
                        .font(.system(size: 13, weight: .semibold)).foregroundColor(DT.textSub)
                }
            }
            if history.isEmpty {
                Text("暂无记录").font(.system(size: 14)).foregroundColor(DT.textAux)
            } else {
                ForEach(history.prefix(5)) { run in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "%.2f s", run.total))
                                .font(.system(size: 20, weight: .heavy, design: .rounded))
                                .foregroundColor(run.id == best?.id ? DT.accent : .white).monospacedDigit()
                            Text(run.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundColor(DT.textAux)
                        }
                        Spacer()
                        Text(run.to60.map { "0-60 \(String(format: "%.2f", $0))s" } ?? "0-60 --")
                            .font(.system(size: 13)).foregroundColor(DT.textSub).monospacedDigit()
                        Text(String(format: "%.0f m", run.distanceM))
                            .font(.system(size: 13)).foregroundColor(DT.textSub).monospacedDigit()
                    }
                    .padding(.vertical, 8)
                    Divider().overlay(Color.white.opacity(0.08))
                }
            }
        }
    }

    private func primaryAction() {
        switch phase {
        case .armed, .running:
            reset(message: "已取消。停车静止后可重新准备。")
        case .idle, .finished, .invalid:
            guard obd.isDataValid, let speed else {
                phase = .invalid
                message = "OBD 实时数据未就绪，先连接 AD20 并确认车速有数据。"
                return
            }
            guard speed <= 1 else {
                phase = .invalid
                message = "当前车速 \(Int(speed)) km/h，请完全停稳后再准备。"
                return
            }
            samples = [Sample(date: Date(), speed: speed)]
            startDate = nil; split60 = nil; result = nil; maxRPM = obd.rpm
            phase = .armed
            message = "已准备。起步后自动计时，不要操作手机。"
        }
    }

    private func reset(message: String) {
        phase = .idle; samples = []; startDate = nil; split60 = nil; result = nil; maxRPM = nil
        self.message = message
    }

    private func noteSpeed() {
        if phase == .armed || phase == .running, let rpm = obd.rpm {
            maxRPM = max(maxRPM ?? rpm, rpm)
        }
        guard phase == .armed || phase == .running, let speed else { return }
        let now = Date()
        let previous = samples.last
        samples.append(Sample(date: now, speed: speed))
        if samples.count > 600 { samples.removeFirst(samples.count - 600) }

        if phase == .armed {
            if speed >= 2, let previous {
                startDate = crossingDate(from: previous, to: Sample(date: now, speed: speed), target: 0)
                phase = .running
                message = "计时中…"
            }
            return
        }
        guard let startDate else { return }
        if split60 == nil, speed >= 60, let previous, previous.speed < 60 {
            let cross = crossingDate(from: previous, to: Sample(date: now, speed: speed), target: 60)
            split60 = cross.timeIntervalSince(startDate)
        }
        if speed >= 100, let previous, previous.speed < 100 {
            let finish = crossingDate(from: previous, to: Sample(date: now, speed: speed), target: 100)
            let run = Run(date: finish,
                          total: finish.timeIntervalSince(startDate),
                          to60: split60,
                          distanceM: integratedDistance(from: startDate, to: finish),
                          maxRPM: maxRPM)
            result = run
            history.insert(run, at: 0)
            history = Array(history.prefix(20))
            saveHistory()
            phase = .finished
            message = "完成：0-100 km/h \(String(format: "%.2f", run.total)) 秒。"
        } else if now.timeIntervalSince(startDate) > 30 {
            phase = .invalid
            message = "超过 30 秒未到 100 km/h，本次无效。"
        }
    }

    private func crossingDate(from a: Sample, to b: Sample, target: Double) -> Date {
        guard b.speed != a.speed else { return b.date }
        let fraction = min(max((target - a.speed) / (b.speed - a.speed), 0), 1)
        return a.date.addingTimeInterval(b.date.timeIntervalSince(a.date) * fraction)
    }

    private func integratedDistance(from start: Date, to finish: Date) -> Double {
        guard samples.count > 1 else { return 0 }
        var distance = 0.0
        for i in 1..<samples.count {
            let a = samples[i - 1], b = samples[i]
            let from = max(a.date, start), to = min(b.date, finish)
            guard to > from else { continue }
            distance += (a.speed + b.speed) / 2 / 3.6 * to.timeIntervalSince(from)
        }
        return distance
    }

    private func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              let decoded = try? JSONDecoder().decode([Run].self, from: data) else { return }
        history = decoded
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }
}
