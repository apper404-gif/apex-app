import SwiftUI

// MARK: - 05 行程（本地 GPS + 安吉星 trail 历史行程刷新预留）
// 凭据只存手机 Keychain，行程只存手机本地 SQLite；工程与仓库内无任何凭据/行程数据。
struct TripView: View {
    @ObservedObject private var migration = TripMigrationService.shared
    @State private var trips: [LocalTrip] = []
    @State private var showTrailLogin = false
    @State private var trailStatus = ""
    @AppStorage("apex.trailLastSuccessAt") private var lastSuccessAt: Double = 0

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    PageHeader(title: "行程", subtitle: "本地 GPS · 安吉星历史行程")
                    trailRefreshCard
                    TripRecordCard()
                    if let t = trips.first { latestCard(t) }
                    weekStats
                    ForEach(trips.prefix(10)) { trip in tripRow(trip) }
                    if trips.isEmpty {
                        GlassCard(radius: 24) {
                            Text("暂无行程记录").font(.caption).foregroundColor(DT.textSub)
                        }
                    }
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
            .onAppear { reload() }
            .sheet(isPresented: $showTrailLogin) {
                TrailLoginView { reload() }
            }
        }
    }

    private var trailRefreshCard: some View {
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
            return "上次刷新成功 \(zhDate(Date(timeIntervalSince1970: lastSuccessAt)))"
        }
        return "凭据已填，可刷新历史行程"
    }

    @MainActor
    private func refreshTrail() async {
        guard TrailCredentials.load() != nil else {
            trailStatus = "未填凭据，先填入安吉星凭据"
            showTrailLogin = true
            return
        }
        trailStatus = ""
        await migration.migrateIfNeeded(force: true)
        if let s = migration.statusText {
            trailStatus = s
            if s.contains("迁移完成") { lastSuccessAt = Date().timeIntervalSince1970 }
        }
        reload()
    }

    private func reload() { trips = TripDatabase.shared.allTrips(limit: 200) }

    private func latestCard(_ t: LocalTrip) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("最近一次行程").font(.caption).foregroundColor(DT.textSub)
                    Spacer()
                    Text(zhDate(t.startTime)).font(.caption).foregroundColor(DT.textSub)
                }
                Text(t.distanceKm.map { String(format: "%.1f km", $0) } ?? "-- km")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .foregroundColor(.white).monospacedDigit()
                Text("\(t.startLocation ?? "未知起点") → \(t.endLocation ?? "未知终点")")
                    .font(.caption).foregroundColor(DT.textSub).lineLimit(1)
            }
        }
    }

    private var weekStats: some View {
        let cal = Calendar.current
        let week = trips.filter { cal.isDate($0.startTime, equalTo: Date(), toGranularity: .weekOfYear) }
        let km = week.reduce(0) { $0 + ($1.distanceKm ?? 0) }
        let maxRpmText = "--"
        return HStack(spacing: DT.cardSpacing) {
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("本周里程").font(.caption).foregroundColor(DT.textSub)
                    Text(week.isEmpty ? "-- km" : String(format: "%.0f km", km))
                        .font(.title3).bold().foregroundColor(.white).monospacedDigit()
                }
            }
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("本周行程").font(.caption).foregroundColor(DT.textSub)
                    Text("\(week.count) 趟").font(.title3).bold().foregroundColor(.white)
                }
            }
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("最高转速").font(.caption).foregroundColor(DT.textSub)
                    Text(maxRpmText).font(.title3).bold().foregroundColor(.white)
                }
            }
        }
    }

    private func tripRow(_ t: LocalTrip) -> some View {
        GlassCard(radius: 24) {
            HStack(spacing: 12) {
                Image(systemName: "mappin.circle").font(.title3).foregroundColor(DT.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(t.startLocation ?? "未知起点") → \(t.endLocation ?? "未知终点")")
                        .font(.subheadline).bold().foregroundColor(.white).lineLimit(1)
                    Text("\(zhDate(t.startTime)) · \(t.source == "legacy_trail" ? "安吉星" : "GPS")")
                        .font(.caption).foregroundColor(DT.textAux)
                }
                Spacer()
                Text(t.distanceKm.map { String(format: "%.1f km", $0) } ?? "-- km")
                    .font(.subheadline).bold().foregroundColor(DT.accent).monospacedDigit()
            }
        }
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
                            field(hasSavedToken ? "长期令牌（已保存不回显，留空用已保存）" : "长期令牌",
                                  text: $permToken, secure: true)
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
                            Button { Task { await save() } } label: {
                                HStack(spacing: 8) {
                                    if busy { ProgressView().tint(.black) }
                                    Text(busy ? "验证中…" : "保存并验证")
                                }
                                .font(.headline).foregroundColor(.black)
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(canSave ? DT.accent : DT.textAux, in: Capsule())
                            }
                            .disabled(!canSave)
                            if !canSave && !busy {
                                Text("补齐上面标出的问题后才能保存")
                                    .font(.caption2).foregroundColor(DT.textAux)
                            }
                            if TrailCredentials.load() != nil {
                                Button("清除凭据") {
                                    TrailCredentials.clear()
                                    TrailHistoryClient.shared.reset()
                                    hasSavedToken = false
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
                    hasSavedToken = !c.permToken.isEmpty
                    // 令牌不回显，避免截图泄露；留空保存时用已保存令牌
                }
            }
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
        message = ""
        defer { busy = false }
        do {
            try await TrailHistoryClient.shared.validate(cred: cred)
            cred.save()
            hasSavedToken = true
            messageIsError = false
            message = "验证成功，凭据已保存到本机 Keychain"
            onDone()
            try? await Task.sleep(nanoseconds: 900_000_000)
            dismiss()
        } catch {
            messageIsError = true
            message = "验证失败：\((error as? LocalizedError)?.errorDescription ?? "网络异常")，凭据未保存"
        }
    }
}

// MARK: - 06 我的
struct MineView: View {
    @ObservedObject private var obd = TelemetryStore.shared
    @State private var showTrailLogin = false
    @State private var showOBD = false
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
                menuRow("OBD 设备", obd.isConnected ? "\(obd.connectedName ?? "OBD") · 已连接" : obd.statusText) {
                    showOBD = true
                }
                menuRow("安吉星凭据", TrailCredentials.load() == nil ? "未填 · 历史行程不可用" : "已填 · 只存本机 Keychain") {
                    showTrailLogin = true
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
                        Text("v1.0").font(.caption).foregroundColor(DT.textSub)
                    }
                }
            }
            .padding(DT.pagePadding)
        }
        .background(ApexBackground())
        .navigationBarHidden(true)
        .sheet(isPresented: $showTrailLogin) { TrailLoginView() }
        .sheet(isPresented: $showOBD) { NavigationStack { OBDConnectView() } }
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
