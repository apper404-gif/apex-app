import SwiftUI
import MapKit
import CoreLocation

// MARK: - 行程详情（布局照 DriveOS v1.0.1 TripDetailView）
// 行程路线地图（霓虹轨迹自动播放/重播/居中）→ 出发/结束位置 →
// 行程数据（里程/用时/最高/平均车速/急加减速/驾驶评分/起止时间）→
// 行程油耗 → 油费（标号/单价用户填写，不预置油价）。
// 数据只用本地 LocalTrip 已有字段；轨迹优先本地库，安吉星行程本地无轨迹时
// 用已保存凭据拉 trail 轨迹并缓存回本地库。没有的数据显示 --，不伪造。
struct TripDetailView: View {
    let trip: LocalTrip
    @State private var coords: [CLLocationCoordinate2D] = []
    @State private var loading = true
    @State private var errorText: String?
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var playProgress: Double = 0
    @State private var playbackTask: Task<Void, Never>?
    @State private var trackCache: [CLLocationCoordinate2D] = []
    @State private var cumulativeCache: [Double] = []
    // 油费：标号默认 95 可设默认；单价用户填写按标号保存，不预置油价冒充实时价
    @AppStorage("apex.tripFuelGradeDefault") private var defaultGrade = 95
    @AppStorage("apex.tripFuelPrice92") private var price92 = 0.0
    @AppStorage("apex.tripFuelPrice95") private var price95 = 0.0
    @AppStorage("apex.tripFuelPrice98") private var price98 = 0.0
    @State private var selectedGrade = 95
    @State private var gradeInitialized = false

    private var unitPrice: Double {
        switch selectedGrade {
        case 92: return price92
        case 98: return price98
        default: return price95
        }
    }
    private var unitPriceBinding: Binding<Double> {
        Binding(get: { unitPrice },
                set: { v in
                    switch selectedGrade {
                    case 92: price92 = v
                    case 98: price98 = v
                    default: price95 = v
                    }
                })
    }
    private var estimatedCost: Double? {
        guard let liters = trip.fuelConsumptionL, unitPrice > 0 else { return nil }
        return liters * unitPrice
    }
    /// 驾驶评分（DriveOS 公式）：急加/急刹折算每百公里扣分，里程<1km 不评分
    private var drivingScore: (score: Int, grade: String, color: Color)? {
        guard let a0 = trip.harshAccel, let b0 = trip.harshBrake,
              let km = trip.distanceKm, km >= 1 else { return nil }
        let a = Double(max(a0, 0)) * 100 / km
        let b = Double(max(b0, 0)) * 100 / km
        let score = Int(max(0, 100 - min(40, a) - min(40, b * 1.25)).rounded())
        switch score {
        case 90...: return (score, "优秀", DT.ok)
        case 75...: return (score, "良好", DT.accent)
        case 60...: return (score, "一般", DT.warn)
        default: return (score, "待改进", DT.error)
        }
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: DT.cardSpacing) {
                Text("行程路线").font(.headline).foregroundColor(.white)
                mapCard
                GlassCard {
                    VStack(spacing: 0) {
                        locationRow("出发位置", poi: trip.startLocation ?? "未知起点",
                                    address: trip.startAddress ?? "")
                        rowDivider
                        locationRow("结束位置", poi: trip.endLocation ?? "未知终点",
                                    address: trip.endAddress ?? "")
                    }
                }
                Text("行程数据").font(.headline).foregroundColor(.white)
                GlassCard {
                    VStack(spacing: 0) {
                        infoRow("里程", trip.distanceKm.map { String(format: "%.2f 公里", $0) } ?? "--")
                        rowDivider
                        infoRow("用时", humanDuration)
                        rowDivider
                        infoRow("最高车速", trip.maxSpeedKmh.map { String(format: "%.1f km/h", $0) } ?? "--")
                        rowDivider
                        infoRow("平均车速", trip.averageSpeedKmh.map { String(format: "%.0f km/h", $0) } ?? "--")
                        rowDivider
                        infoRow("急加速", trip.harshAccel.map { "\($0) 次" } ?? "--")
                        rowDivider
                        infoRow("急减速", trip.harshBrake.map { "\($0) 次" } ?? "--")
                        scoreRow
                        rowDivider
                        infoRow("开始时间", fullTimeText(trip.startTime))
                        rowDivider
                        infoRow("结束时间", trip.endTime.map(fullTimeText) ?? "--")
                    }
                }
                fuelSection
                costSection
                Text("\(trip.mergedGPSID != nil ? "安吉星 + 本地 GPS 合并" : trip.source == "legacy_trail" ? "数据由安吉星提供" : "本地 GPS 记录") · 轨迹点 \(coords.count) 个")
                    .font(.caption2).foregroundColor(DT.textAux)
            }
            .padding(DT.pagePadding)
        }
        .background(ApexBackground())
        .navigationTitle("行程详情")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadTrack() }
        .onDisappear {
            playbackTask?.cancel()
            playbackTask = nil
        }
        .onAppear {
            if !gradeInitialized {
                selectedGrade = defaultGrade
                gradeInitialized = true
            }
        }
    }

    private var scoreRow: some View {
        HStack(spacing: 10) {
            if let s = drivingScore {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(s.score)")
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .foregroundColor(s.color).monospacedDigit()
                        Text("分").font(.caption).foregroundColor(DT.textAux)
                    }
                    Text("驾驶评分").font(.caption2).foregroundColor(DT.textAux)
                }
                Text(s.grade).font(.subheadline).bold().foregroundColor(s.color)
            } else {
                Image(systemName: "steeringwheel").font(.caption2).foregroundColor(DT.textAux)
                Text("暂无评分").font(.caption2).bold().foregroundColor(DT.textAux)
            }
            Spacer()
        }
        .padding(.vertical, 10)
    }

    // MARK: 行程油耗（本地有实测才显示，无则 --）
    private var fuelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("行程油耗").font(.headline).foregroundColor(.white)
            GlassCard {
                VStack(spacing: 0) {
                    infoRow("耗油量", trip.fuelConsumptionL.map { String(format: "%.2f L", $0) } ?? "--")
                    rowDivider
                    infoRow("百公里油耗", per100Text)
                    rowDivider
                    Text(trip.fuelConsumptionL == nil
                         ? "该行程无实测耗油数据（安吉星行程接口无耗油字段），不估算填充"
                         : "耗油量为本地记录的实测值")
                        .font(.caption2).foregroundColor(DT.textAux)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                }
            }
        }
    }
    private var per100Text: String {
        guard let liters = trip.fuelConsumptionL, let km = trip.distanceKm, km > 0 else { return "--" }
        return String(format: "%.2f L/100 km", liters / km * 100)
    }

    // MARK: 油费（单价用户填写）
    private var costSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("油费").font(.headline).foregroundColor(.white)
            GlassCard {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("本次汽油标号").foregroundColor(DT.textSub)
                        HStack(spacing: 10) {
                            ForEach([92, 95, 98], id: \.self) { grade in
                                Button { selectedGrade = grade } label: {
                                    Text(selectedGrade == grade ? "✓ \(grade) 号" : "\(grade) 号")
                                        .font(.subheadline).bold()
                                        .foregroundColor(selectedGrade == grade ? .black : .white)
                                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                                        .background(selectedGrade == grade ? DT.accent : DT.card2)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(PressScaleStyle())
                            }
                        }
                    }
                    .padding(.vertical, 10)
                    rowDivider
                    Button { defaultGrade = selectedGrade } label: {
                        HStack {
                            Text(defaultGrade == selectedGrade
                                 ? "\(selectedGrade) 号已设为新行程默认"
                                 : "将 \(selectedGrade) 号设为新行程默认")
                                .foregroundColor(defaultGrade == selectedGrade ? DT.textAux : .white)
                            Spacer()
                            if defaultGrade == selectedGrade {
                                Image(systemName: "checkmark").foregroundColor(DT.accent)
                            }
                        }
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.plain)
                    rowDivider
                    infoRow("油费金额", estimatedCost.map { String(format: "¥%.2f", $0) } ?? "--")
                    rowDivider
                    infoRow("油品", "\(selectedGrade) 号汽油")
                    rowDivider
                    HStack {
                        Text("每升单价").foregroundColor(DT.textSub)
                        Spacer()
                        TextField("输入单价", value: unitPriceBinding,
                                  format: .number.precision(.fractionLength(2)))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .foregroundColor(.white)
                            .frame(width: 90)
                        Text("元/升").foregroundColor(DT.textSub)
                    }
                    .padding(.vertical, 12)
                    rowDivider
                    infoRow("价格来源", unitPrice > 0 ? "用户设定" : "未设定，填单价")
                }
            }
            if unitPrice <= 0 {
                Text("填入每升单价后显示油费金额（耗油量无数据时油费为 --）")
                    .font(.caption2).foregroundColor(DT.textAux)
            }
        }
    }

    private var rowDivider: some View {
        Divider().background(DT.textAux.opacity(0.25))
    }
    private func infoRow(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundColor(DT.textSub)
            Spacer()
            Text(value).foregroundColor(.white).monospacedDigit()
        }
        .padding(.vertical, 12)
    }
    private func locationRow(_ name: String, poi: String, address: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(name).foregroundColor(DT.textSub)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(poi).foregroundColor(.white).multilineTextAlignment(.trailing)
                if !address.isEmpty && address != poi {
                    Text(address).font(.caption2).foregroundColor(DT.textAux)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .padding(.vertical, 12)
    }

    // MARK: 动态轨迹地图（照 DriveOS：暗灰底线 + 霓虹辉光已走轨迹 + 起终点 + 发光头部）
    private static let neon = Color(red: 0.16, green: 1.0, blue: 0.42)

    private func prepareTrackCache() {
        if coords.count > 320 {
            let step = Double(coords.count - 1) / 319.0
            trackCache = (0..<320).map { coords[Int((Double($0) * step).rounded())] }
        } else {
            trackCache = coords
        }
        guard trackCache.count > 1 else {
            cumulativeCache = trackCache.map { _ in 0 }
            return
        }
        var result: [Double] = [0]
        for i in 1..<trackCache.count {
            let a = CLLocation(latitude: trackCache[i - 1].latitude,
                               longitude: trackCache[i - 1].longitude)
            let b = CLLocation(latitude: trackCache[i].latitude,
                               longitude: trackCache[i].longitude)
            result.append(result[i - 1] + a.distance(from: b))
        }
        cumulativeCache = result
    }

    private var playedTrack: (coords: [CLLocationCoordinate2D], head: CLLocationCoordinate2D?) {
        let all = trackCache
        guard all.count >= 2 else { return (all, all.first) }
        let cum = cumulativeCache
        let total = cum.last ?? 0
        guard total > 0 else { return (all, all.last) }
        let target = total * min(max(playProgress, 0), 1)
        var played: [CLLocationCoordinate2D] = []
        for i in all.indices {
            if cum[i] <= target {
                played.append(all[i])
            } else {
                let prev = all[i - 1]
                let seg = cum[i] - cum[i - 1]
                let f = seg > 0 ? (target - cum[i - 1]) / seg : 0
                let head = CLLocationCoordinate2D(
                    latitude: prev.latitude + (all[i].latitude - prev.latitude) * f,
                    longitude: prev.longitude + (all[i].longitude - prev.longitude) * f)
                played.append(head)
                return (played, head)
            }
        }
        return (played, all.last)
    }

    private var mapCard: some View {
        ZStack {
            if coords.count >= 2 {
                Map(position: $cameraPosition, interactionModes: [.pan, .zoom]) {
                    MapPolyline(coordinates: trackCache)
                        .stroke(Color.white.opacity(0.28),
                                style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                    MapPolyline(coordinates: playedTrack.coords)
                        .stroke(Self.neon.opacity(0.16),
                                style: StrokeStyle(lineWidth: 13, lineCap: .round, lineJoin: .round))
                    MapPolyline(coordinates: playedTrack.coords)
                        .stroke(Self.neon.opacity(0.38),
                                style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                    MapPolyline(coordinates: playedTrack.coords)
                        .stroke(Self.neon,
                                style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    Annotation("起", coordinate: coords.first!) {
                        pin(color: DT.ok, text: "起", textColor: .white)
                    }
                    .annotationTitles(.hidden)
                    Annotation("终", coordinate: coords.last!) {
                        pin(color: DT.accent, text: "终", textColor: .black)
                    }
                    .annotationTitles(.hidden)
                    if let head = playedTrack.head {
                        Annotation("", coordinate: head) {
                            ZStack {
                                Circle().fill(DT.accent.opacity(0.35)).frame(width: 30, height: 30)
                                Circle().fill(Color.white).frame(width: 13, height: 13)
                                    .overlay(Circle().stroke(DT.accent, lineWidth: 3))
                            }
                            .shadow(color: Self.neon.opacity(0.9), radius: 8)
                        }
                        .annotationTitles(.hidden)
                    }
                }
                .mapStyle(.standard(elevation: .flat, emphasis: .muted))
                .environment(\.colorScheme, .dark)
                Color.black.opacity(0.22).allowsHitTesting(false)
            } else if coords.count == 1 {
                Map(position: $cameraPosition, interactionModes: [.pan, .zoom]) {
                    Annotation("起", coordinate: coords.first!) {
                        pin(color: DT.ok, text: "起", textColor: .white)
                    }
                    .annotationTitles(.hidden)
                }
                .mapStyle(.standard(elevation: .flat, emphasis: .muted))
                .environment(\.colorScheme, .dark)
                Color.black.opacity(0.22).allowsHitTesting(false)
            } else {
                Rectangle().fill(DT.card2)
                if loading {
                    ProgressView().tint(DT.accent)
                } else {
                    Text(errorText ?? "无轨迹数据").font(.caption).foregroundColor(DT.warn)
                        .padding()
                }
            }
            VStack {
                HStack(alignment: .top, spacing: 8) {
                    HStack(spacing: 6) {
                        Circle().fill(Self.neon).frame(width: 8, height: 8)
                        Text("\(trip.distanceKm.map { String(format: "%.2f 公里", $0) } ?? "-- 公里") · \(humanDuration)")
                            .font(.subheadline).bold().foregroundColor(.white)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.black.opacity(0.45))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                    Spacer()
                    if coords.count >= 2 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.5)) {
                                cameraPosition = .region(region)
                            }
                        } label: {
                            Image(systemName: "scope")
                                .font(.subheadline).bold().foregroundColor(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.black.opacity(0.45))
                                .clipShape(Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
                        }
                        .buttonStyle(PressScaleStyle())
                        Button { startPlayback() } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.counterclockwise")
                                Text("重播").bold()
                            }
                            .font(.subheadline).foregroundColor(.black)
                            .padding(.horizontal, 14).frame(height: 36)
                            .background(DT.accent).clipShape(Capsule())
                        }
                        .buttonStyle(PressScaleStyle())
                    }
                }
                Spacer()
                HStack(alignment: .bottom) {
                    HStack(spacing: 6) {
                        Circle().fill(Self.neon).frame(width: 7, height: 7)
                        Text(coords.count >= 2 ? "霓虹轨迹 · 支持双指缩放拖动" : "轨迹点不足，仅显示位置")
                            .font(.caption2).foregroundColor(.white)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.black.opacity(0.45))
                    .clipShape(Capsule())
                    Spacer()
                    Text("极速 \(trip.maxSpeedKmh.map { String(Int($0.rounded())) } ?? "--")")
                        .font(.caption).bold().foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Capsule())
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16))
                        Capsule()
                            .fill(LinearGradient(colors: [Self.neon, DT.accent],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(width: geo.size.width * min(max(playProgress, 0), 1))
                    }
                }
                .frame(height: 4)
                .padding(.top, 10)
            }
            .padding(12)
        }
        .frame(height: 360)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(Color.white.opacity(0.10), lineWidth: 1))
    }

    private func startPlayback() {
        playbackTask?.cancel()
        guard coords.count >= 2 else { playProgress = 0; return }
        playProgress = 0
        let duration = 6.0 + min((trip.distanceKm ?? 0) / 50.0, 2.0)
        playbackTask = Task { @MainActor in
            let start = Date()
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(start)
                playProgress = min(elapsed / duration, 1)
                if playProgress >= 1 { break }
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
    }

    private var humanDuration: String {
        guard let sec = trip.durationSec else { return "--" }
        let s = Int(sec)
        if s >= 3600 { return "\(s / 3600) 小时 \(s % 3600 / 60) 分" }
        if s >= 60 { return "\(s / 60) 分 \(s % 60) 秒" }
        return "\(s) 秒"
    }
    private func fullTimeText(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日 HH:mm"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f.string(from: d)
    }
    private var region: MKCoordinateRegion {
        let lats = coords.map { $0.latitude }, lons = coords.map { $0.longitude }
        let cLat = ((lats.min() ?? 0) + (lats.max() ?? 0)) / 2
        let cLon = ((lons.min() ?? 0) + (lons.max() ?? 0)) / 2
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: cLat, longitude: cLon),
            span: MKCoordinateSpan(
                latitudeDelta: max(((lats.max() ?? 0) - (lats.min() ?? 0)) * 1.45, 0.008),
                longitudeDelta: max(((lons.max() ?? 0) - (lons.min() ?? 0)) * 1.45, 0.008)))
    }
    private func pin(color: Color, text: String, textColor: Color) -> some View {
        Text(text).font(.caption).bold().foregroundColor(textColor)
            .frame(width: 28, height: 28).background(color).clipShape(Circle())
            .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1.5))
            .shadow(color: color.opacity(0.8), radius: 6)
    }

    /// 轨迹：本地库优先（GPS 行程/已缓存）；安吉星行程本地无轨迹时
    /// 用本机 Keychain 凭据拉 trail 轨迹并缓存回本地库，下次直接本地读。
    @MainActor
    private func loadTrack() async {
        let local = TripDatabase.shared.points(for: trip)
        if local.count >= 2 {
            coords = local.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        } else if trip.source == "legacy_trail",
                  let legacyID = trip.legacyID, !legacyID.hasPrefix("hash-") {
            guard let cred = TrailCredentials.load() else {
                loading = false
                errorText = "未填安吉星凭据，轨迹不可用"
                return
            }
            do {
                let pts = try await TrailHistoryClient.shared.tripTrack(cred: cred, tripID: legacyID)
                coords = pts.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
                if coords.count >= 2 {
                    TripDatabase.shared.insertPoints(pts.enumerated().map { i, p in
                        LocalTripPoint(tripID: trip.id, latitude: p.lat, longitude: p.lon,
                                       altitude: nil, speedKmh: p.speed,
                                       timestamp: trip.startTime.addingTimeInterval(Double(i)))
                    })
                }
            } catch {
                errorText = (error as? LocalizedError)?.errorDescription ?? "轨迹加载失败"
            }
        } else if local.count == 1 {
            coords = local.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        }
        prepareTrackCache()
        if coords.count < 2 {
            if errorText == nil { errorText = "该行程无轨迹数据" }
            if coords.count == 1 { cameraPosition = .region(region) }
        } else {
            cameraPosition = .region(region)
            startPlayback()
        }
        loading = false
    }
}
