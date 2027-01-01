import SwiftUI
import UIKit

// MARK: - 05 行程（按 DriveOS 行程页截图重构）
// 本周/本月/今年切换驱动四卡、趋势、历史列表；安吉星刷新/凭据在「我的」设置里，
// 行程页右上刷新按钮只触发刷新。凭据只存 Keychain，行程只存本地 SQLite。
struct TripView: View {
    enum Scope: String, CaseIterable {
        case week = "本周", month = "本月", year = "今年"
    }
    enum TrendMetric: String, CaseIterable {
        case distance = "里程", duration = "时长", count = "趟数"
    }
    @ObservedObject private var migration = TripMigrationService.shared
    // 观察实测耗油样本：OBD 积分样本到达后四卡油耗自动刷新（与详情页同一数据源）
    @ObservedObject private var obdFuelUse = OBDFuelUseStore.shared
    @State private var trips: [LocalTrip] = []
    @State private var scope: Scope = .week
    @State private var trendMetric: TrendMetric = .distance
    @State private var showTrailLogin = false
    @State private var trailStatus = ""
    @AppStorage("apex.trailLastSuccessAt") private var lastSuccessAt: Double = 0

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    header
                    if migration.migrating {
                        Text("刷新中，正在拉取安吉星行程…")
                            .font(.caption).foregroundColor(DT.textSub)
                    } else if !trailStatus.isEmpty {
                        Text(trailStatus).font(.caption).foregroundColor(DT.textSub)
                    } else if lastSuccessAt > 0 {
                        Text("上次更新 \(zhDate(Date(timeIntervalSince1970: lastSuccessAt)))")
                            .font(.caption).foregroundColor(DT.textAux)
                    }
                    scopePicker
                    totalStats
                    trendCard
                    historySection
                    scoreCard
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
            .onAppear {
                reload()
                // 进页面自动刷：距上次成功超10分钟就拉安吉星，不用手动点
                if Date().timeIntervalSince1970 - lastSuccessAt > 600 {
                    Task { await refreshTrail(auto: true) }
                }
            }
            .refreshable {
                await refreshTrail()
            }
            .sheet(isPresented: $showTrailLogin) {
                TrailLoginView { reload() }
            }
        }
    }

    // MARK: 头部：标题+副标题+右上刷新
    private var header: some View {
        HStack(alignment: .top) {
            PageHeader(title: "行程", subtitle: "记录每一次出发与抵达")
            Spacer()
            Button {
                Task { await refreshTrail() }
            } label: {
                Group {
                    if migration.migrating {
                        ProgressView().tint(DT.accent)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundColor(DT.accent)
                    }
                }
                .frame(width: 52, height: 52)
                .background(DT.accent.opacity(0.16), in: Circle())
                .contentShape(Circle())
            }
            .buttonStyle(PressScaleStyle())
            .disabled(migration.migrating)
        }
    }

    /// 刷新机制（老大定）：熄火转速归零延迟60秒自动刷（TripAutoRefresh）；
    /// 手动按钮/下拉保留。成功记更新时间，失败显示原因并保留旧数据。
    @MainActor
    private func refreshTrail(auto: Bool = false) async {
        guard !migration.migrating else { return }
        guard TrailCredentials.load() != nil else {
            if auto { return } // 自动刷新无凭据静默，不弹窗打扰
            trailStatus = "未填凭据，先在「我的」里填入安吉星凭据"
            showTrailLogin = true
            return
        }
        trailStatus = ""
        await migration.migrateIfNeeded(force: true)
        if let s = migration.statusText {
            if s.contains("迁移完成") {
                lastSuccessAt = Date().timeIntervalSince1970
                trailStatus = "已更新 \(zhDate(Date()))"
            } else {
                trailStatus = "刷新失败：\(s)（已保留本地行程）"
            }
        }
        reload()
    }

    private func reload() { trips = TripMerger.merge(TripDatabase.shared.allTrips(limit: 10000)) }

    // MARK: 范围（四卡/趋势/列表共用同一区间，周一为一周开始、上海时区，照 DriveOS）
    // 此前四卡用系统默认（周日开始）、趋势写死周一：周日行程进四卡却落不进趋势桶。
    private static var tripCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2 // 周一
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return cal
    }

    private var scopeInterval: DateInterval {
        let cal = Self.tripCalendar
        let now = Date()
        let unit: Calendar.Component = scope == .week ? .weekOfYear : scope == .month ? .month : .year
        if let interval = cal.dateInterval(of: unit, for: now) { return interval }
        return DateInterval(start: now, end: now)
    }

    private var scopedTrips: [LocalTrip] {
        let interval = scopeInterval
        return trips.filter { $0.startTime >= interval.start && $0.startTime < interval.end }
    }

    /// 单趟实测耗油（与详情页同一口径）：OBD 燃油流量/MAF 积分样本起终作差优先，
    /// 本地行程已有实测值兜底；都无为 nil，不估算。安吉星行程 fuelConsumptionL 恒为
    /// nil（接口无耗油字段），此前四卡只读该字段，所以永远 --。
    private func measuredFuelLiters(_ trip: LocalTrip) -> Double? {
        if let end = trip.endTime,
           let m = obdFuelUse.measured(start: trip.startTime, end: end) { return m.liters }
        return trip.fuelConsumptionL
    }

    /// 三档切换照截图：独立胶囊，选中荧光底黑字，默认本周
    private var scopePicker: some View {
        HStack(spacing: 10) {
            ForEach(Scope.allCases, id: \.self) { s in
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { scope = s }
                } label: {
                    Text(s.rawValue)
                        .font(.subheadline).bold()
                        .foregroundColor(scope == s ? .black : DT.textSub)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(scope == s ? DT.accent : Color.white.opacity(0.07), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: 四卡（跟随切换；油耗/耗油无实测显 --，不估算）
    private var totalStats: some View {
        let scoped = scopedTrips
        let totalKm = scoped.reduce(0) { $0 + ($1.distanceKm ?? 0) }
        let hasKm = scoped.contains { $0.distanceKm != nil }
        let totalSec = scoped.reduce(0) { $0 + ($1.durationSec ?? 0) }
        let hasDuration = scoped.contains { $0.durationSec != nil }
        // 油耗汇总接详情页实测耗油：只有有实测的行程参与，平均油耗只按其实测里程算
        let fuelTrips: [(trip: LocalTrip, liters: Double)] = scoped.compactMap { t in
            measuredFuelLiters(t).map { (t, $0) }
        }
        let totalFuel = fuelTrips.reduce(0) { $0 + $1.liters }
        let fuelKm = fuelTrips.reduce(0) { $0 + ($1.trip.distanceKm ?? 0) }
        let avgText = (!fuelTrips.isEmpty && fuelKm > 0)
            ? String(format: "%.1f", totalFuel / fuelKm * 100) : "--"
        let fuelText = fuelTrips.isEmpty ? "--" : String(format: "%.1f", totalFuel)
        return VStack(spacing: DT.cardSpacing) {
            HStack(spacing: DT.cardSpacing) {
                totalCard(icon: "road.lanes",
                          value: hasKm ? String(format: "%.0f", totalKm) : "--",
                          unit: "km", label: "总里程")
                totalCard(icon: "clock",
                          value: hasDuration ? durationText(totalSec) : "--",
                          unit: "", label: "行驶时长")
            }
            HStack(spacing: DT.cardSpacing) {
                totalCard(icon: "fuelpump.fill", value: avgText,
                          unit: "L/100km", label: "平均油耗")
                totalCard(icon: "drop.fill", value: fuelText,
                          unit: "L", label: "总耗油量")
            }
        }
    }

    private func totalCard(icon: String, value: String, unit: String, label: String) -> some View {
        GlassCard(radius: 28) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 34, weight: .medium))
                    .foregroundColor(DT.accent)
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(value).font(.system(size: 24, weight: .bold, design: .rounded))
                            .foregroundColor(.white).monospacedDigit().lineLimit(1)
                            .minimumScaleFactor(0.65)
                        if !unit.isEmpty {
                            Text(unit).font(.subheadline).foregroundColor(DT.textSub)
                        }
                    }
                    Text(label).font(.subheadline).foregroundColor(DT.textSub)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func durationText(_ sec: Double) -> String {
        let totalMin = Int(sec / 60)
        if totalMin < 60 { return "\(totalMin) 分钟" }
        return "\(totalMin / 60) 小时 \(totalMin % 60) 分"
    }

    // MARK: 行程趋势（真实聚合：本周按天周一至周日 / 本月按日 / 今年按月）
    private struct Bucket: Identifiable {
        let id: Int
        let label: String
        let value: Double
    }

    private var trendBuckets: [Bucket] {
        let cal = Self.tripCalendar // 与四卡/列表同一日历同一区间
        let now = Date()
        func metric(_ list: [LocalTrip]) -> Double {
            switch trendMetric {
            case .distance: return list.reduce(0) { $0 + ($1.distanceKm ?? 0) }
            case .duration: return list.reduce(0) { $0 + ($1.durationSec ?? 0) } / 3600
            case .count: return Double(list.count)
            }
        }
        switch scope {
        case .week:
            let start = scopeInterval.start
            let names = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
            return (0..<7).map { i in
                let day = cal.date(byAdding: .day, value: i, to: start) ?? start
                let list = scopedTrips.filter { cal.isDate($0.startTime, inSameDayAs: day) }
                return Bucket(id: i, label: names[i], value: metric(list))
            }
        case .month:
            let days = cal.range(of: .day, in: .month, for: now)?.count ?? 30
            return (1...days).map { d in
                let list = scopedTrips.filter { cal.component(.day, from: $0.startTime) == d }
                return Bucket(id: d, label: "\(d)", value: metric(list))
            }
        case .year:
            return (1...12).map { m in
                let list = scopedTrips.filter { cal.component(.month, from: $0.startTime) == m }
                return Bucket(id: m, label: "\(m)月", value: metric(list))
            }
        }
    }

    private var trendCard: some View {
        let buckets = trendBuckets
        let maxV = buckets.map(\.value).max() ?? 0
        return GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("行程趋势").font(.headline).foregroundColor(.white)
                    Spacer()
                    Menu {
                        ForEach(TrendMetric.allCases, id: \.self) { m in
                            Button(m.rawValue) { trendMetric = m }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(trendMetric.rawValue)
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                        .font(.subheadline).foregroundColor(DT.textSub)
                    }
                }
                if maxV <= 0 {
                    Text("暂无数据").font(.subheadline).foregroundColor(DT.textAux)
                        .frame(maxWidth: .infinity).padding(.vertical, 42)
                } else {
                    HStack(alignment: .bottom, spacing: scope == .month ? 2 : 8) {
                        ForEach(buckets) { b in
                            VStack(spacing: 6) {
                                if scope != .month {
                                    Text(b.value > 0 ? trendValueText(b.value) : "")
                                        .font(.caption2).foregroundColor(DT.textSub)
                                        .lineLimit(1).minimumScaleFactor(0.7)
                                }
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(b.value > 0 ? DT.accent : Color.white.opacity(0.08))
                                    .frame(height: max(4, 110 * b.value / maxV))
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .frame(height: scope == .month ? 116 : 140, alignment: .bottom)
                }
                HStack(spacing: scope == .month ? 2 : 8) {
                    ForEach(buckets) { b in
                        Text(scope == .month && b.id % 5 != 1 && b.id != buckets.count ? "" : b.label)
                            .font(.caption2).foregroundColor(DT.textAux)
                            .lineLimit(1).minimumScaleFactor(0.6)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private func trendValueText(_ v: Double) -> String {
        switch trendMetric {
        case .distance: return String(format: "%.0f", v)
        case .duration: return String(format: "%.1fh", v)
        case .count: return "\(Int(v))"
        }
    }

    // MARK: 历史行程（列表跟随所选范围，全部记录进全列表）
    private var historySection: some View {
        VStack(alignment: .leading, spacing: DT.cardSpacing) {
            HStack {
                Text("历史行程").font(.headline).foregroundColor(.white)
                Spacer()
                NavigationLink {
                    AllTripsView(trips: trips)
                } label: {
                    HStack(spacing: 3) {
                        Text("全部记录")
                        Image(systemName: "chevron.right").font(.caption2)
                    }
                    .font(.subheadline).foregroundColor(DT.textSub)
                }
            }
            if scopedTrips.isEmpty {
                GlassCard(radius: 24) {
                    Text("\(scope.rawValue)暂无行程").font(.subheadline).foregroundColor(DT.textSub)
                }
            } else {
                ForEach(scopedTrips.prefix(10)) { trip in
                    NavigationLink { TripDetailView(trip: trip) } label: { TripRowView(trip: trip) }
                        .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: 驾驶评分（DriveOS 公式；无可评分行程显 -- 空柱，不伪造）
    static func tripScore(_ t: LocalTrip) -> Int? {
        guard let a0 = t.harshAccel, let b0 = t.harshBrake,
              let km = t.distanceKm, km >= 1 else { return nil }
        let a = Double(max(a0, 0)) * 100 / km
        let b = Double(max(b0, 0)) * 100 / km
        return Int(max(0, 100 - min(40, a) - min(40, b * 1.25)).rounded())
    }

    private func monthAvgScore(_ date: Date) -> Int? {
        let cal = Calendar.current
        let scores = trips
            .filter { cal.isDate($0.startTime, equalTo: date, toGranularity: .month) }
            .compactMap { Self.tripScore($0) }
        guard !scores.isEmpty else { return nil }
        return Int((Double(scores.reduce(0, +)) / Double(scores.count)).rounded())
    }

    private var scoreCard: some View {
        let cal = Calendar.current
        let months: [(label: String, score: Int?)] = (0..<6).reversed().map { back in
            let d = cal.date(byAdding: .month, value: -back, to: Date()) ?? Date()
            return ("\(cal.component(.month, from: d))月", monthAvgScore(d))
        }
        let thisMonth = monthAvgScore(Date())
        return GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("驾驶评分").font(.headline).foregroundColor(.white)
                    Spacer()
                    Text("本月均分").font(.caption).foregroundColor(DT.textSub)
                    if let s = thisMonth {
                        Text("\(s)").font(.system(size: 26, weight: .bold, design: .rounded))
                            .foregroundColor(DT.ok).monospacedDigit()
                        Text(s >= 90 ? "优秀" : s >= 75 ? "良好" : s >= 60 ? "一般" : "待改进")
                            .font(.subheadline).bold().foregroundColor(DT.ok)
                    } else {
                        Text("--").font(.system(size: 26, weight: .bold, design: .rounded))
                            .foregroundColor(DT.textAux)
                    }
                }
                HStack(alignment: .bottom, spacing: 12) {
                    ForEach(Array(months.enumerated()), id: \.offset) { _, m in
                        VStack(spacing: 6) {
                            Text(m.score.map(String.init) ?? "--")
                                .font(.caption).bold()
                                .foregroundColor(m.score == nil ? DT.textAux : .white)
                                .monospacedDigit()
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(m.score == nil ? Color.white.opacity(0.06) : DT.ok)
                                .frame(height: m.score.map { max(10, 100 * Double($0) / 100) } ?? 100)
                            Text(m.label).font(.caption).foregroundColor(DT.textAux)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }
}

/// 行程行（行程页与全部记录共用）
struct TripRowView: View {
    let trip: LocalTrip
    var body: some View {
        GlassCard(radius: 24) {
            HStack(spacing: 12) {
                Image(systemName: "mappin.circle").font(.title3).foregroundColor(DT.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(trip.startLocation ?? "未知起点") → \(trip.endLocation ?? "未知终点")")
                        .font(.subheadline).bold().foregroundColor(.white).lineLimit(1)
                    Text("\(zhDate(trip.startTime)) · \(trip.sourceLabel)")
                        .font(.caption).foregroundColor(DT.textAux)
                }
                Spacer()
                Text(trip.distanceKm.map { String(format: "%.1f km", $0) } ?? "-- km")
                    .font(.subheadline).bold().foregroundColor(DT.accent).monospacedDigit()
            }
        }
    }
}

/// 全部记录
struct AllTripsView: View {
    let trips: [LocalTrip]
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: DT.cardSpacing) {
                PageHeader(title: "全部记录", subtitle: "共 \(trips.count) 趟")
                if trips.isEmpty {
                    GlassCard(radius: 24) {
                        Text("暂无行程记录").font(.subheadline).foregroundColor(DT.textSub)
                    }
                }
                ForEach(trips) { trip in
                    NavigationLink { TripDetailView(trip: trip) } label: { TripRowView(trip: trip) }
                        .buttonStyle(.plain)
                }
            }
            .padding(DT.pagePadding)
        }
        .background(ApexBackground())
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 安吉星凭据入口：只写手机 Keychain，不进工程/仓库/日志
struct TrailLoginView: View {
    var onDone: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var permToken = ""
    @State private var vin = ""
    @State private var busy = false
    @State private var message = ""
    @State private var messageIsError = true
    @State private var hasSavedToken = false
    @State private var savedTokenLength = 0
    @State private var showToken = false

    private var trimmedUsername: String { username.trimmingCharacters(in: .whitespaces) }
    private var trimmedToken: String { permToken.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedVin: String { vin.trimmingCharacters(in: .whitespaces).uppercased() }
    /// 缺哪项说哪项；已保存令牌不回显，留空视为用已保存令牌
    private var missingHints: [String] {
        var hints: [String] = []
        if trimmedUsername.isEmpty { hints.append("账号没填") }
        if trimmedToken.isEmpty && !hasSavedToken { hints.append("长期令牌没填") }
        if trimmedVin.count != 17 { hints.append("VIN 须 17 位（当前 \(trimmedVin.count) 位）") }
        return hints
    }
    private var canSave: Bool { missingHints.isEmpty && !busy }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    PageHeader(title: "安吉星凭据", subtitle: "只存本机 Keychain，不上传")
                    GlassCard {
                        VStack(spacing: 14) {
                            field("账号", text: $username, secure: false)
                            tokenField
                            field("车架号 VIN（17位）", text: $vin, secure: false)
                            if !missingHints.isEmpty {
                                Label(missingHints.joined(separator: "；"), systemImage: "exclamationmark.circle.fill")
                                    .font(.caption).foregroundColor(DT.warn)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if !message.isEmpty {
                                Label(message, systemImage: messageIsError ? "xmark.circle.fill" : "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundColor(messageIsError ? DT.error : DT.accent)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Button {
                                messageIsError = false
                                message = "已点击，正在检查填写内容…"
                                Task { await save() }
                            } label: {
                                HStack(spacing: 8) {
                                    if busy { ProgressView().tint(.black) }
                                    Text(busy ? "验证中…" : "保存并验证")
                                }
                                .font(.headline).foregroundColor(.black)
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(canSave ? DT.accent : DT.textAux, in: Capsule())
                                .contentShape(Capsule())
                            }
                            .buttonStyle(PressScaleStyle())
                            .disabled(busy)
                            if !canSave && !busy {
                                Text("点保存会指出缺哪项；补齐后按钮变荧光色")
                                    .font(.caption2).foregroundColor(DT.textAux)
                            }
                            if TrailCredentials.load() != nil {
                                Button("清除凭据") {
                                    TrailCredentials.clear()
                                    TrailHistoryClient.shared.reset()
                                    hasSavedToken = false; savedTokenLength = 0; permToken = ""
                                    messageIsError = false
                                    message = "凭据已清除"
                                }
                                .foregroundColor(DT.error)
                            }
                        }
                    }
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.foregroundColor(DT.accent)
                }
            }
            .onAppear {
                if let c = TrailCredentials.load() {
                    username = c.username; vin = c.vin
                    hasSavedToken = !c.permToken.isEmpty; savedTokenLength = c.permToken.count
                    // 令牌不回显，避免截图泄露；留空保存时用已保存令牌
                }
            }
        }
    }
    /// 令牌框：可粘贴、可显隐、显示已填长度，避免“填了像没填”
    private var tokenField: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("长期令牌").font(.caption).foregroundColor(DT.textSub)
                Spacer()
                if !trimmedToken.isEmpty {
                    Text("已填 \(trimmedToken.count) 位").font(.caption2).foregroundColor(DT.accent)
                } else if hasSavedToken {
                    Text("已保存（\(savedTokenLength) 位），留空用已保存").font(.caption2).foregroundColor(DT.accent)
                } else {
                    Text("未填").font(.caption2).foregroundColor(DT.warn)
                }
            }
            HStack(spacing: 10) {
                Group {
                    if showToken { TextField("粘贴长期令牌", text: $permToken) }
                    else { SecureField("粘贴长期令牌", text: $permToken) }
                }
                .foregroundColor(.white)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                Button {
                    if let pasted = UIPasteboard.general.string {
                        permToken = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        messageIsError = false
                        message = permToken.isEmpty ? "剪贴板是空的" : "已粘贴令牌（\(permToken.count) 位）"
                    } else {
                        messageIsError = true
                        message = "剪贴板没有文字，先复制令牌再点粘贴"
                    }
                } label: {
                    Label("粘贴", systemImage: "doc.on.clipboard").font(.caption).bold()
                }
                .foregroundColor(DT.accent)
                Button { showToken.toggle() } label: {
                    Image(systemName: showToken ? "eye.slash" : "eye")
                }
                .foregroundColor(DT.textSub)
                if !permToken.isEmpty {
                    Button { permToken = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .foregroundColor(DT.textAux)
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
    private func field(_ title: String, text: Binding<String>, secure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundColor(DT.textSub)
            Group {
                if secure { SecureField(title, text: text) }
                else { TextField(title, text: text) }
            }
            .foregroundColor(.white)
            .padding(12)
            .background(Color.white.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
        }
    }
    @MainActor
    private func save() async {
        guard missingHints.isEmpty else {
            messageIsError = true
            message = missingHints.joined(separator: "；")
            return
        }
        let token = trimmedToken.isEmpty ? (TrailCredentials.load()?.permToken ?? "") : trimmedToken
        let cred = TrailCredentials(username: trimmedUsername, permToken: token, vin: trimmedVin)
        busy = true
        messageIsError = false
        message = "正在向安吉星验证令牌…（最长约 30 秒）"
        defer { busy = false }
        OpLogStore.log(.trail, "凭据验证开始")
        do {
            try await TrailHistoryClient.shared.validate(cred: cred)
            OpLogStore.log(.trail, "凭据验证成功")
            cred.save()
            hasSavedToken = true; savedTokenLength = cred.permToken.count
            messageIsError = false
            message = "验证成功，凭据已保存到本机 Keychain"
            onDone()
            try? await Task.sleep(nanoseconds: 900_000_000)
            dismiss()
        } catch {
            OpLogStore.log(.trail, "凭据验证失败", result: error.localizedDescription)
            messageIsError = true
            message = "验证失败：\(error.localizedDescription)，凭据未保存"
        }
    }
}

// MARK: - 06 我的
struct MineView: View {
    @ObservedObject private var obd = TelemetryStore.shared
    @ObservedObject private var migration = TripMigrationService.shared
    @State private var trailStatus = ""
    @AppStorage("apex.trailLastSuccessAt") private var lastSuccessAt: Double = 0
    @State private var showTrailLogin = false
    @State private var showOBD = false
    @State private var showParking = false
    @State private var showDiagLog = false
    @State private var showOrbit = false
    @ObservedObject private var parking = ParkingStore.shared
    @AppStorage("apex.vehicleName") private var vehicleName = "凯迪拉克 CT5"
    @AppStorage("apex.vehiclePlate") private var vehiclePlate = ""

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: DT.cardSpacing) {
                PageHeader(title: "我的", subtitle: "车辆与设备")
                GlassCard {
                    HStack(spacing: 14) {
                        Image(systemName: "car.side.fill").font(.system(size: 44))
                            .foregroundColor(.white.opacity(0.9))
                        VStack(alignment: .leading, spacing: 3) {
                            TextField("车辆名称", text: $vehicleName)
                                .foregroundColor(.white).bold()
                            TextField("车牌（选填）", text: $vehiclePlate)
                                .font(.caption).foregroundColor(DT.textSub)
                        }
                    }
                }
                menuRow("OBD 设备", obd.isDataValid ? "\(obd.connectedName ?? "OBD") · 实时数据正常" : obd.statusText) {
                    showOBD = true
                }
                trailCard
                menuRow("停车记录", parkingSubtitle) {
                    showParking = true
                }
                menuRow("诊断日志", "OBD 原始日志 · 操作日志 · 导出取证") {
                    showDiagLog = true
                }
                menuRow("APEX ORBIT", "圆屏智能终端 · 设备管理") {
                    showOrbit = true
                }
                GlassCard(radius: 24) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("数据与隐私").foregroundColor(.white).bold()
                        Text("本地优先 · 不上传。安吉星凭据只存手机 Keychain，行程只存手机本地数据库。")
                            .font(.caption).foregroundColor(DT.textSub)
                    }
                }
                GlassCard(radius: 24) {
                    HStack {
                        Text("关于 APEX").foregroundColor(.white).bold()
                        Spacer()
                        Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "--")").font(.caption).foregroundColor(DT.textSub)
                    }
                }
            }
            .padding(DT.pagePadding)
        }
        .background(ApexBackground())
        .navigationBarHidden(true)
        .sheet(isPresented: $showTrailLogin) { TrailLoginView() }
        .sheet(isPresented: $showOBD) { NavigationStack { OBDConnectView() } }
        .sheet(isPresented: $showParking) { NavigationStack { ParkingListView() } }
        .sheet(isPresented: $showDiagLog) { DiagLogView() }
        .sheet(isPresented: $showOrbit) { OrbitHomeView() }
    }
    private var parkingSubtitle: String {
        if let last = parking.records.first {
            return "最近 \(zhDate(last.date))\(last.address.map { " · \($0)" } ?? "")"
        }
        return "暂无记录 · 熄火自动记录"
    }

    /// 安吉星行程数据（原行程页整块移入设置）：状态+刷新+更新凭据
    private var trailCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundColor(DT.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("安吉星行程数据").foregroundColor(.white).bold()
                        Text(trailStatusText).font(.caption).foregroundColor(DT.textSub)
                    }
                    Spacer()
                    if migration.migrating { ProgressView().tint(DT.accent) }
                }
                HStack(spacing: 12) {
                    Button(migration.migrating ? "刷新中…" : "刷新行程") {
                        Task { await refreshTrail() }
                    }
                    .font(.subheadline).bold().foregroundColor(.black)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(migration.migrating ? DT.textAux : DT.accent, in: Capsule())
                    .disabled(migration.migrating)
                    Button(TrailCredentials.load() == nil ? "填入凭据" : "更新凭据") {
                        showTrailLogin = true
                    }
                    .font(.subheadline).foregroundColor(.white)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(Color.white.opacity(0.10), in: Capsule())
                }
            }
        }
    }

    private var trailStatusText: String {
        if migration.migrating { return "刷新中，正在拉取安吉星行程…" }
        if !trailStatus.isEmpty { return trailStatus }
        if TrailCredentials.load() == nil { return "未填凭据，历史行程不可用（凭据只存本机 Keychain）" }
        if lastSuccessAt > 0 {
            return "上次更新 \(zhDate(Date(timeIntervalSince1970: lastSuccessAt)))"
        }
        return "凭据已填，可刷新历史行程"
    }

    @MainActor
    private func refreshTrail() async {
        guard !migration.migrating else { return }
        guard TrailCredentials.load() != nil else {
            trailStatus = "未填凭据，先填入安吉星凭据"
            showTrailLogin = true
            return
        }
        trailStatus = ""
        await migration.migrateIfNeeded(force: true)
        if let s = migration.statusText {
            if s.contains("迁移完成") {
                lastSuccessAt = Date().timeIntervalSince1970
                trailStatus = "已更新 \(zhDate(Date()))"
            } else {
                trailStatus = "刷新失败：\(s)（已保留本地行程）"
            }
        }
    }

    private func menuRow(_ title: String, _ sub: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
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
}

/// OBD 设备扫描/连接（协议在核心层，界面只调公开接口）
struct OBDConnectView: View {
    @ObservedObject private var manager = OBDManager.shared
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: DT.cardSpacing) {
                PageHeader(title: "OBD 设备", subtitle: manager.statusText)
                HStack(spacing: 12) {
                    Button(manager.scanning ? "停止扫描" : "扫描设备") {
                        if manager.scanning { manager.stopScan() } else { manager.startScan() }
                    }
                    .font(.subheadline).bold().foregroundColor(.black)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(DT.accent, in: Capsule())
                    if manager.connectedName != nil {
                        Button("断开") { manager.disconnect() }
                            .font(.subheadline).foregroundColor(DT.error)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(DT.error.opacity(0.16), in: Capsule())
                    }
                }
                ForEach(manager.devices) { device in
                    Button { manager.connect(device) } label: {
                        GlassCard(radius: 24) {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(device.name).foregroundColor(.white).bold()
                                    Text(device.likelyOBD ? "疑似 OBD" : "蓝牙设备")
                                        .font(.caption)
                                        .foregroundColor(device.likelyOBD ? DT.accent : DT.textAux)
                                }
                                Spacer()
                                Text("\(device.rssi) dBm").font(.caption).foregroundColor(DT.textAux)
                            }
                        }
                    }.buttonStyle(.plain)
                }
                if manager.devices.isEmpty {
                    Text("还没发现设备，点扫描并确保 OBD 已通电。")
                        .font(.caption).foregroundColor(DT.textSub)
                }
            }
            .padding(DT.pagePadding)
        }
        .background(ApexBackground())
        .navigationBarHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { dismiss() }.foregroundColor(DT.accent)
            }
        }
    }
}
