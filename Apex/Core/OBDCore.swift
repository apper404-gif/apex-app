// APEX 核心层：复用自 ct5_ipa obd-platform d32f2dc3 已验证代码，协议逻辑未改。
import SwiftUI
import CoreBluetooth
import UIKit

// MARK: - OBD 油量快照（连接/断开时自动记录，供行程详情匹配出发/结束油量）

struct OBDFuelSnapshot: Codable, Identifiable {
    var id = UUID()
    var time: Date
    var fuelPercent: Double
    var odometerKm: Int?
    var source: String   // 连接 / 断开
}

final class OBDSnapshotStore: ObservableObject {
    static let shared = OBDSnapshotStore()
    @Published private(set) var snapshots: [OBDFuelSnapshot] = []
    private let key = "obdFuelSnapshots"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([OBDFuelSnapshot].self, from: data) {
            snapshots = list
        }
    }

    func add(fuelPercent: Double, odometerKm: Int?, source: String) {
        // 50 秒内同油量不重复记（自动重连抖动防抖；行驶中每 60 秒定期快照不受影响）。
        // PID 2F 单字节原始值 0-255，换算步进 100/255≈0.39%，快照存 Double 原始精度，
        // 防抖阈值须小于一个步进，否则真实变化一张快照都记不上
        if let last = snapshots.last,
           Date().timeIntervalSince(last.time) < 50,
           abs(last.fuelPercent - fuelPercent) < 0.2 { return }
        snapshots.append(OBDFuelSnapshot(time: Date(), fuelPercent: fuelPercent,
                                         odometerKm: odometerKm, source: source))
        if snapshots.count > 5000 { snapshots.removeFirst(snapshots.count - 5000) }
        if let data = try? JSONEncoder().encode(snapshots) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// 行程出发/结束油量 = 离出发/结束时刻最近的快照。
    /// 旧逻辑只认「出发前」和「结束后」的快照：OBD 行程中途才连上（出发快照
    /// 在出发后）、或查看时还没断开（无断开快照）就双双落空显示接口未返回
    /// （2026-12-17 18:37 行程根源）。现配合连接期间每 60 秒定期快照，
    /// 出发取 [出发前6h, min(结束,出发后30min)] 内最近一张，
    /// 结束取 [结束前6h, 结束后6h] 内最近一张；界面标注快照时刻，不冒充精确值。
    func match(start: Date, end: Date) -> (start: OBDFuelSnapshot?, end: OBDFuelSnapshot?) {
        func nearest(_ cands: [OBDFuelSnapshot], to t: Date) -> OBDFuelSnapshot? {
            cands.min { a, b in
                let da = abs(a.time.timeIntervalSince(t)), db = abs(b.time.timeIntervalSince(t))
                return da == db ? a.time < b.time : da < db
            }
        }
        let startUpper = min(end, start.addingTimeInterval(1800))
        let s = nearest(snapshots.filter {
            $0.time >= start.addingTimeInterval(-6 * 3600) && $0.time <= startUpper
        }, to: start)
        var endCands = snapshots.filter {
            $0.time >= end.addingTimeInterval(-6 * 3600) && $0.time <= end.addingTimeInterval(6 * 3600)
        }
        // 有别的选择时不让出发/结束共用同一张；只剩一张时共用并标注时刻，好过空白
        if endCands.count > 1, let s { endCands.removeAll { $0.id == s.id } }
        let e = nearest(endCands, to: end)
        return (s, e)
    }
}

// MARK: - OBD 实测油耗（燃油流量 PID 5E / MAF PID 10 换算，轮询积分累计）

/// 累计耗油样本：连接期间每 30 秒记一张（累计升数），行程实测耗油 =
/// 结束样本累计 − 出发样本累计。累计值跨 App 重启持久化，断档不积分。
struct OBDFuelUseSample: Codable, Identifiable {
    var id = UUID()
    var time: Date
    var cumLiters: Double
    var source: String   // 燃油流量 / MAF换算
}

final class OBDFuelUseStore: ObservableObject {
    static let shared = OBDFuelUseStore()
    @Published private(set) var samples: [OBDFuelUseSample] = []
    /// 全时累计耗油（升），积分结果，重启不清零
    private(set) var cumLiters: Double = 0
    private let key = "obdFuelUseSamples"
    private let cumKey = "obdFuelCumLiters"
    private var lastSampleAt: Date?

    private init() {
        cumLiters = UserDefaults.standard.double(forKey: cumKey)
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([OBDFuelUseSample].self, from: data) {
            samples = list
            // 累计以样本末值兜底（cumKey 丢失时不倒退）
            if let last = list.last { cumLiters = max(cumLiters, last.cumLiters) }
        }
    }

    func addCum(_ liters: Double) {
        cumLiters += liters
        UserDefaults.standard.set(cumLiters, forKey: cumKey)
    }

    /// 记样本（30 秒节流，force 用于连接首读/断开收尾）
    func record(source: String, force: Bool = false) {
        if !force, let last = lastSampleAt, Date().timeIntervalSince(last) < 30 { return }
        lastSampleAt = Date()
        samples.append(OBDFuelUseSample(time: Date(), cumLiters: cumLiters, source: source))
        if samples.count > 20000 { samples.removeFirst(samples.count - 20000) }
        if let data = try? JSONEncoder().encode(samples) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// 行程实测耗油：出发/结束各取最近样本作差。
    /// 有效条件（不满足返回 nil，界面回退估算并标明）：
    /// 出发样本在出发 ±5 分钟内、结束样本在结束前 5 分钟～结束后 30 分钟内、
    /// 行程内样本间隔无 >10 分钟断档（后台挂起/断连期间烧的油没记上，不能冒充实测）。
    func measured(start: Date, end: Date) -> (liters: Double, source: String)? {
        func nearest(to t: Date, in range: ClosedRange<Date>) -> OBDFuelUseSample? {
            samples.filter { range.contains($0.time) }
                .min { abs($0.time.timeIntervalSince(t)) < abs($1.time.timeIntervalSince(t)) }
        }
        guard let s = nearest(to: start, in: start.addingTimeInterval(-300)...start.addingTimeInterval(300)),
              let e = nearest(to: end, in: end.addingTimeInterval(-300)...end.addingTimeInterval(1800)),
              e.time > s.time, e.cumLiters >= s.cumLiters else { return nil }
        let inside = samples.filter { $0.time >= s.time && $0.time <= e.time }
        var prev = s.time
        for sample in inside {
            if sample.time.timeIntervalSince(prev) > 600 { return nil }
            prev = sample.time
        }
        if e.time.timeIntervalSince(prev) > 600 { return nil }
        return (e.cumLiters - s.cumLiters, e.source)
    }
}

// MARK: - ELM327 BLE 管理（万车宝等蓝牙 OBD）

struct OBDDevice: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
    var likelyOBD: Bool {
        let n = name.uppercased()
        return ["OBD", "ELM", "万车宝", "VGATE", "ICAR", "KONNWEI", "V-LINK", "VLINK", "CARISTA", "LELINK", "AD20", "ADVANCER"]
            .contains { n.contains($0) }
    }
}

final class OBDManager: NSObject, ObservableObject {
    static let shared = OBDManager()

    @Published var bluetoothReady = false
    @Published var scanning = false
    @Published var devices: [OBDDevice] = []
    @Published var connectedName: String?
    @Published var statusText = "未连接"
    enum ConnState: String { case disconnected="DISCONNECTED", bluetoothConnected="BLUETOOTH_CONNECTED",
        initializing="INITIALIZING", ecuConnecting="ECU_CONNECTING", waitingForEngine="WAITING_FOR_ENGINE",
        readingData="READING_DATA", connected="CONNECTED", recovering="RECOVERING" }
    @Published private(set) var connState: ConnState = .disconnected {
        didSet { if oldValue != connState { log("OBD状态 \(oldValue.rawValue) → \(connState.rawValue)") } }
    }
    /// R2.2 四层状态机（单一事实源）；connState 仅为旧日志口径的派生映射
    private var machine = BLESessionMachine()
    @Published private(set) var sessionState: BLESessionState = .disconnected
    @Published private(set) var vehicleDataState: VehicleDataState = .unavailable
    private var reconnectWork: DispatchWorkItem?
    private var connectTimeoutWork: DispatchWorkItem?
    private var scanTimeoutWork: DispatchWorkItem?
    private var writeCharOwnerID: UUID?
    private var notifyCharOwnerID: UUID?
    private var ad20WriteCharOwnerID: UUID?
    /// 通知通道绑定的 Session（赋值特征时捕获，回调不得读当前 Session 冒充校验）
    private var notifySessionID: UUID?
    private func syncMachine() {
        sessionState = machine.state
        vehicleDataState = machine.dataState
        switch machine.state {
        case .disconnected, .scanning, .connecting, .reconnecting, .failed:
            connState = .disconnected
        case .bleConnected, .discoveringServices, .subscribingNotifications:
            connState = .bluetoothConnected
        case .initializingOBD:
            connState = .initializing
        case .sessionReady:
            connState = machine.dataState == .stale ? .waitingForEngine : .connected
        case .receivingData:
            connState = .readingData
        case .dataValid:
            connState = .connected
        }
    }
    @discardableResult
    private func transitionSession(to next: BLESessionState, peripheral: CBPeripheral? = nil,
                                   sessionID: UUID? = nil) -> Bool {
        // 同步回调入口捕获当前 Session；异步链必须传入创建时捕获的 sessionID
        let captured = sessionID ?? machine.sessionID
        let ok = machine.transition(to: next, peripheralID: peripheral?.identifier,
                                    sessionID: captured)
        if ok { syncMachine() }
        return ok
    }
    private func isCurrent(_ peripheral: CBPeripheral) -> Bool {
        machine.accepts(peripheralID: peripheral.identifier)
            && self.peripheral === peripheral
    }
    var isBLEConnected: Bool { machine.state.isBLEConnected }
    var isSessionReady: Bool { machine.state.isSessionReady }
    var isDataValid: Bool { machine.state.isDataValid }
    private var recoveryAttempts = 0
    /// 自动重连退避：断开/失败后 2/5/10/20/30 秒递增，封顶 30 秒，连上清零
    private var autoReconnectAttempts = 0
    private var autoScan = false
    private var firstRpmAt: Date?
    func setConnState(_ st: ConnState) { connState = st }
    /// 逐参数最后有效采样时刻（6.1 缺陷 A 修复）：key=TelemetryParameter rawValue。
    /// 仅参数字段被赋非 nil 新采样时由 didSet 记录；超时/无效/解析失败不赋值，
    /// 故不刷新。TelemetryStore 以此判定 stale，连接存活不再代理刷新全部参数。
    private(set) var paramSampleAt: [String: Date] = [:]
    /// R3.0 诊断结构化统计（只观测，不参与调度/解析判定）
    let diagStats = DiagStats()
    private static let diagTaskByFieldKey: [String: String] = [
        "engine_rpm": "engineRPM", "vehicle_speed": "vehicleSpeed",
        "throttle": "throttle", "fuel_consumption": "fuelRate",
        "maf": "maf", "engine_load": "engineLoad",
        "accelerator_pedal_d": "acceleratorPedalD",
        "accelerator_pedal_e": "acceleratorPedalE",
        "battery_voltage": "batteryVoltage", "coolant_temp": "coolantTemperature",
        "oil_temp": "oilTemperature", "trans_temp": "transmissionTemperature",
        "intake_temp": "intakeTemperature", "intake_pressure": "intakePressure",
        "ambient_temp": "ambientTemperature", "fuel_percent": "fuelLevel",
    ]
    private func noteSample(_ key: String) {
        paramSampleAt[key] = Date()
        machine.markFieldValid(key)
        if let task = Self.diagTaskByFieldKey[key] { diagStats.noteSuccess(task) }
    }
    /// 字段无效响应/超时：立即 stale（清采样时刻），不清其他字段、不填 0
    private func noteFieldInvalid(_ key: String) {
        paramSampleAt.removeValue(forKey: key)
        machine.markFieldInvalid(key); syncMachine()
        if let task = Self.diagTaskByFieldKey[key] { diagStats.noteFailure(task) }
    }
    @Published var fuelPercent: Double? { didSet { if fuelPercent != nil { noteSample("fuel_percent") } } }
    @Published var rpm: Int? { didSet { if rpm != nil { noteSample("engine_rpm") }; notifyEngineSample(); noteSessionSample() } }
    /// OBD 原始车速（PID 0D，km/h）。与车辆仪表不一致（实测仪表 80 / OBD 原始 77），
    /// 界面显示默认用 calibratedSpeedKmh（原始 × 1.039）；例外：赛道模式 0-100 测速
    /// 显示与到 100 判定用原始真实值（老大定，界面标注「OBD真实速度」）。
    @Published var speedKmh: Int? { didSet { if speedKmh != nil { noteSample("vehicle_speed") }; notifyEngineSample(); noteSessionSample() } }
    /// 车速校准系数（老大实测：仪表 80 / OBD 77）：全 App 唯一定义处
    static let speedCalibrationFactor: Double = SpeedCalibration.factor
    /// 校准车速精确值（本次里程积分用；0-100 判定改用原始真实值）
    var calibratedSpeedExact: Double? {
        speedKmh.map { Double($0) * Self.speedCalibrationFactor }
    }
    /// 校准车速显示值（原始 ×1.039 四舍五入再 +3；静止 0 保持 0 不显 3）。
    /// 仪表盘/车辆页/首页卡/灵动岛统一用这个；0-100 判定用 OBD 原始值，
    /// 里程积分用 calibratedSpeedExact，均不受 +3 影响。见 SpeedCalibration。
    var calibratedSpeedKmh: Int? {
        speedKmh.map { SpeedCalibration.displayKmh(raw: $0) }
    }
    /// 转速/车速采样回调（App 注入 VehicleStore 判定已启动/已熄火）。
    /// 此前 rpm 只显示在 OBD 页，从未接到车辆状态——开车也显示已熄火的根源之一。
    var onEngineSample: ((Int?, Int?) -> Void)? {
        didSet { if rpm != nil || speedKmh != nil { notifyEngineSample() } }
    }
    private func notifyEngineSample() { onEngineSample?(rpm, speedKmh) }
    @Published var coolantC: Int? { didSet { if coolantC != nil { noteSample("coolant_temp") } } }
    @Published var voltage: Double? { didSet { if voltage != nil { noteSample("battery_voltage") } } }
    /// 机油温度（标准 PID 5C）；nil=还没读到，oilTempSupported=false=已探明不支持
    @Published var oilTempC: Int? { didSet { if oilTempC != nil { noteSample("oil_temp") } } }
    @Published var oilTempSupported: Bool?
    /// 变速箱油温（GM 厂家 PID 22 1940，公式 A-40°C，Torque GM 扩展 PID / OBDb CT5 数据）
    @Published var transTempC: Int? { didSet { if transTempC != nil { noteSample("trans_temp") } } }
    @Published var transTempSupported: Bool?
    /// 实际挡位（0-10）：标准 PID 01 A4 或 GM 厂家 PID 22 199A 探到才有值。
    /// 01A4 解析（SAE J1979 查证）：A0=档位支持、A1=速比支持，
    /// B 高 4 位=实际挡位（0 空档，1-15 档，1 也可能指倒档），速比=(256C+D)/1000。
    /// 22199A（Torque GM 扩展表 Current Gear，公式 A，老 GM 车验证、CT5 未验证）。
    @Published var gearValue: Int?
    /// 换挡杆位置候选值：GM 厂家 DID 22 1B30（TCM DA18）社区 OBDb 映射
    /// 1=N、2=P、3=R、4...13=D1...D10。该映射来自 CT4/CT5 社区数据，
    /// 尚待本车真机验证；只有收到 1...13 的真实响应才采用，失败回退实际挡位。
    @Published private(set) var gearSelectorValue: Int?
    private var gearSampleAt: Date?
    private var gearSelectorSampleAt: Date?
    /// 档位来源说明（只在 OBD 页/诊断日志留痕）
    @Published var gearSourceText = "未探到挡位 PID"
    /// 手动模式（老大定 M1-M10）：true=手动 M、false=自动 D、nil=未知。
    /// 公开资料未查到 GM 手动模式可靠 PID（22199A 只是当前档位，
    /// Selected Gear 无公开 PID 号），现慢轮询探测 199A 邻近候选
    /// 22 1999/199B/199C/199D 只记诊断日志原始响应，不据此标 M；
    /// 实车对比 D/M 两态日志确认某候选位后，在 applyManualProbe 里接判定。
    @Published private(set) var manualMode: Bool?
    private var manualProbeIndex = 0  // 候选逐个低优先级探测，不再一轮塞 4 个
    /// 统一档位显示：优先新鲜的 22 1B30 换挡杆位置（N/P/R/D1-D10），
    /// 其次新鲜的实际挡位；两者都无/过期显示 --，不再按车速推断 P/D。
    var gearDisplayText: String {
        let now = Date()
        let selectorFresh = gearSelectorSampleAt.map {
            now.timeIntervalSince($0) <= PollingTask.gear.staleAfter
        } ?? false
        let actualFresh = gearSampleAt.map {
            now.timeIntervalSince($0) <= PollingTask.gear.staleAfter
        } ?? false
        return GearDisplay.text(selectorValue: gearSelectorValue,
                                selectorFresh: selectorFresh,
                                actualGear: gearValue,
                                actualFresh: actualFresh,
                                manualMode: manualMode)
    }
    /// 手动判定预留接口：候选探测原始响应只留痕，确认编码前不置 manualMode
    private func applyManualProbe(pid: String, raw: String) {
        log("手动模式探测 \(pid) 原始响应：\(raw.isEmpty ? "（空/超时）" : raw)（未确认编码，不标 M）")
    }
    private var gearSource: Int?   // 0=01A4 1=22199A 2=221B30，通了记住只轮询这一路
    private var gearProbeCursor = 0 // 未知来源时依次探 221B30 -> 01A4 -> 22199A，每轮只探一路
    private var gearFailRounds = 0
    private var gearKnownFailCount = 0
    private var nextGearProbeAt = Date.distantPast
    /// 实测燃油流量（L/h）：PID 5E 燃油流量优先，不支持时 MAF PID 10 换算
    /// （空燃比 14.7、汽油密度 745g/L）。nil=还没读到/都不支持
    @Published var fuelRateLph: Double? { didSet { if fuelRateLph != nil { noteSample("fuel_consumption") } } }
    @Published var fuelRateSource: String?
    private var fuelFlowSupported: Bool?
    private var mafSupported: Bool?
    private var fuelFlowFailCount = 0
    private var mafFailCount = 0
    private var fuelProbeUseMAF = false // 5E/MAF 交替探测，避免单次失败误判或长期堵住 MAF
    private var lastFuelRate: Double?
    private var lastFuelRateAt: Date?
    /// 增压压力（bar）：进气歧管绝对压力 PID 0B(kPa) − 大气压 PID 33(kPa)，
    /// 差值/100 换算 bar；PID 33 不支持时用标准大气压 101kPa 兜底（日志注明）。
    /// PID 0B 不支持/还没读到为 nil，界面显示 --，不造假。
    @Published var mafGs: Double? { didSet { if mafGs != nil { noteSample("maf") } } }
    @Published private(set) var mafHistory: [(date: Date, gs: Double)] = []
    @Published var boostBar: Double?
    @Published var boostSupported: Bool?
    /// 进气温度 PID 0F（A-40°C）、节气门开度 PID 11（A*100/255 %），慢轮询；
    /// 不支持/未读到 nil，界面 -- 不造假
    @Published var intakeTempC: Int? { didSet { if intakeTempC != nil { noteSample("intake_temp") } } }
    @Published var intakeTempSupported: Bool?
    @Published var throttlePercent: Int? { didSet { if throttlePercent != nil { noteSample("throttle") } } }
    @Published var throttleSupported: Bool?
    private var intakeTempFailCount = 0
    private var throttleFailCount = 0
    /// 阶段6.1 标准 PID 补齐：负荷04/踏板49/4A/环境温度46 慢轮询，
    /// 连续失败3次判定不支持停发；真机验证前 supported=nil，界面 --。
    @Published var engineLoadPercent: Int? { didSet { if engineLoadPercent != nil { noteSample("engine_load") } } }
    @Published var engineLoadSupported: Bool?
    @Published var pedalDPercent: Int? { didSet { if pedalDPercent != nil { noteSample("accelerator_pedal_d") } } }
    @Published var pedalDSupported: Bool?
    @Published var pedalEPercent: Int? { didSet { if pedalEPercent != nil { noteSample("accelerator_pedal_e") } } }
    @Published var pedalESupported: Bool?
    @Published var ambientTempC: Int? { didSet { if ambientTempC != nil { noteSample("ambient_temp") } } }
    @Published var ambientTempSupported: Bool?
    private var engineLoadFailCount = 0
    private var pedalDFailCount = 0
    private var pedalEFailCount = 0
    private var ambientTempFailCount = 0
    /// 进气歧管绝对压力 PID 0B（kPa）：已有不支持证据（位图不含+实车超时），
    /// 6.1 连接时探测一次复核并记录原始响应；无响应标不支持停发，
    /// 有响应才转慢轮询。独立于增压换算，不复活已删除的增压显示。
    @Published var intakePressureKPa: Double? { didSet { if intakePressureKPa != nil { noteSample("intake_pressure") } } }
    @Published var intakePressureSupported: Bool?
    private var intakePressureProbeDone = false
    /// 增压历史（最近 60 秒，性能模式曲线图）：applyBoost 时采样，≥0.9 秒一点
    @Published private(set) var boostHistory: [(date: Date, bar: Double)] = []
    /// 本次行程统计（日常模式底部三列）：发动机启动（或连上已运行）起算，
    /// 里程=校准车速积分，时长=起算至今，平均油耗=实测耗油增量/里程。
    /// 熄火/断开后保留本次数据直到下次启动重置，不造假。
    @Published private(set) var sessionStartAt: Date?
    @Published private(set) var sessionEndedAt: Date?
    @Published private(set) var sessionDistanceKm: Double = 0
    @Published private(set) var sessionActive = false
    private var sessionFuelStartCum: Double?
    private var lastSessionSpeedAt: Date?
    private var lastSessionSpeedKmh: Double?
    /// 本次实测平均油耗 L/100km：里程>0.5km 且实测耗油有增量才有值
    var sessionAvgConsumptionL100: Double? {
        guard let start = sessionFuelStartCum, sessionDistanceKm > 0.5 else { return nil }
        let used = OBDFuelUseStore.shared.cumLiters - start
        guard used > 0 else { return nil }
        return used / sessionDistanceKm * 100
    }
    private func noteSessionSample() {
        let now = Date()
        let running = (rpm ?? 0) > 0
        if running, !sessionActive {
            sessionActive = true
            sessionStartAt = now
            sessionEndedAt = nil
            sessionDistanceKm = 0
            sessionFuelStartCum = OBDFuelUseStore.shared.cumLiters
            lastSessionSpeedAt = now
            lastSessionSpeedKmh = calibratedSpeedExact
            return
        }
        if !running, rpm == 0, sessionActive, (speedKmh ?? 0) == 0 {
            // 熄火停稳：结束本次（数据保留显示），下次启动重置
            sessionActive = false
            sessionEndedAt = now
            lastSessionSpeedAt = nil
            lastSessionSpeedKmh = nil
            return
        }
        guard sessionActive, let calibrated = calibratedSpeedExact else { return }
        if let lastAt = lastSessionSpeedAt, let lastSpeed = lastSessionSpeedKmh {
            let dt = now.timeIntervalSince(lastAt)
            if dt > 0, dt <= 5 {
                sessionDistanceKm += (lastSpeed + calibrated) / 2 * dt / 3600
            }
        }
        lastSessionSpeedAt = now
        lastSessionSpeedKmh = calibrated
    }
    private var manifoldKPa: Double?
    private var boostDidSupported: Bool?  // GM厂家增压 DID 2220E3（OBDb CT5_BP_ACT，ECM DA11，val/100 kPa）
    private var boostDidFailCount = 0     // 2220E3 连续失败次数，>=10 降为每10慢轮询探一次
    private var boostDidSkipRounds = 0    // 降频后距上次探测的慢轮询计数
    private var boostDidVariant = 0       // 0=物理地址DA11 1=功能广播DB33，交替试，通了记住
    private var baroKPa: Int?
    private var baroSupported: Bool?
    private var boostFailCount = 0
    private var baroFailCount = 0
    private var boostBitmapLogged = false  // 支持PID位图只记一次（兼容旧状态重置）
    private var bitmapProbeIndex = 0       // 位图 00/20/40/60 逐个低优先级探测
    private var pollingScheduler = PollingScheduler()
    private var pollingStartedAt: Date?
    /// 当前底栏页（App 注入）：0 首页 / 1 驾驶舱全量可见；
    /// 2 导航 / 3 行程只高频保快参数与油量水温电压，其余降频 4 倍。
    var visibleTab: Int = 0
    private var visiblePollingTasks: Set<PollingTask>? {
        switch visibleTab {
        case 2, 3:
            return [.gear, .engineRPM, .vehicleSpeed,
                    .fuelLevel, .coolantTemperature, .batteryVoltage]
        default:
            return nil
        }
    }
    private var freezeFrameProbePending = false
    @Published var clearingDTCs = false
    private var oilTempFailCount = 0
    private var transTempFailCount = 0
    private var transTempVariant = 0   // 0=功能广播 1=物理地址(TCM)，通了记住
    @Published var dtcs: [String] = []
    @Published var dtcChecked = false
    /// 阶段6.1：当前(Mode03)/待定(Mode07)/永久(Mode0A)故障码分开保存，
    /// dtcs 仍为合并展示列表（兼容健康卡/异常提醒计数口径）
    @Published var storedDTCs: [String] = []
    @Published var pendingDTCs: [String] = []
    @Published var permanentDTCs: [String] = []
    @Published var permanentDTCChecked = false
    /// 待定码读取成功标志：区分「成功无待定」与「读取失败」（缺陷 B）
    @Published var pendingDTCChecked = false
    /// 永久码历史结果（仅历史标注展示，不作当前结果）与最后成功读取时间
    @Published var permanentDTCHistory: [String] = []
    @Published var permanentDTCLastSuccessAt: Date?
    /// 逐 Mode 诊断记录（缺陷 C）：key=mode03/mode07/mode0A/pid01/mode02
    @Published var diagnosticModes: [String: DiagnosticModeRecord] = [:]
    private func diagAttempt(_ key: String) {
        var r = diagnosticModes[key] ?? DiagnosticModeRecord()
        let now = Date(); r.requestedAt = now; r.lastAttemptAt = now
        diagnosticModes[key] = r
    }
    private func diagResult(_ key: String, responded: Bool, parsed: Bool,
                            supported: Bool? = nil, error: String? = nil) {
        var r = diagnosticModes[key] ?? DiagnosticModeRecord()
        let now = Date()
        if responded { r.respondedAt = now }
        r.parsedOK = parsed
        if let supported { r.supported = supported }
        if parsed { r.error = nil; r.lastSuccessAt = now; if r.supported == nil { r.supported = true } }
        else { r.error = error ?? "无响应/解析失败" }
        diagnosticModes[key] = r
    }
    /// Mode01 PID01：MIL/故障码数量/排放就绪，读到才有值
    @Published var diagnosticStatus: DiagnosticStatus?
    /// 冻结帧：只探测记录原始响应，帧结构未真机验证前不解析，恒 BLOCKED
    @Published var freezeFrameStatus = "BLOCKED：冻结帧帧结构未真机验证"
    private var freezeFrameProbeDone = false
    /// 故障码状态文案：未读取/读取中/无故障码（已确认）/读取失败，绝不无响应冒充无故障码
    @Published var dtcStatusText = "未读取"
    /// OBD 诊断原始日志（收发命令、原始响应、GATT 列表），供截图定位
    @Published private(set) var diagLog: [String] = []
    @Published private(set) var gattSummary: [String] = []
    @Published private(set) var elmReady = false
    /// AD20 私有协议模式（朗仁/万车宝 AD20，非 ELM327）
    @Published private(set) var ad20Mode = false
    /// 已记忆的 OBD 设备名（手动连接成功后记住，以后上车自动连接）
    @Published private(set) var savedDeviceName: String?
    /// 用户手动断开后为 true：本次运行不再自动连接，重启 App 或点「恢复自动连接」后恢复
    @Published private(set) var manualDisconnect = false

    static let savedDeviceIDKey = "obdSavedDeviceID"
    private static let savedDeviceNameKey = "obdSavedDeviceName"
    private var savedDeviceID: UUID?
    /// 已挂 pending connect，等待 OBD 通电广播后系统自动连上
    private var pendingAutoConnect = false

    /// 由界面注入当前总里程（缓存），快照时一并记录
    var odometerProvider: () -> Int? = { nil }

    /// 连接状态变化回调（true=连接成功，false=非手动断开），
    /// 由 App 注入触发自动刷新车况+定位；手动断开/忘记设备不触发断开刷新
    var onConnectionChange: ((Bool) -> Void)? {
        didSet {
            // 回调注入前 OBD 可能已连上（App init 先建蓝牙管理、didConnect/
            // 状态恢复抢在 SwiftUI onAppear 注入回调之前，事件发给了 nil 且
            // connectionEventActive 已置位，之后再无事件补发——2026-12-17
            // 「OBD 已连接但首页数据停在凌晨」根源）。注入时若已连接，立即补发。
            if connectionEventActive, let cb = onConnectionChange {
                DispatchQueue.main.async { cb(true) }
            }
        }
    }
    /// 去重：同一连接周期只报一次连、一次断，蓝牙抖动重复回调不重复触发
    private var connectionEventActive = false
    var isConnected: Bool { machine.state.isBLEConnected }
    private func notifyConnectionChange(_ connected: Bool) {
        if connected {
            guard !connectionEventActive else { return }
            connectionEventActive = true
            diagStats.noteBLEEvent("connected")
            onConnectionChange?(true)
        } else {
            guard connectionEventActive else { return }
            connectionEventActive = false
            diagStats.noteBLEEvent("disconnected")
            if !manualDisconnect { onConnectionChange?(false) }
        }
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var discovered: [UUID: CBPeripheral] = [:]

    // 常见 ELM327 BLE 服务/特征（万车宝、Vgate、iCar、Konnwei 等）
    private let knownServices: [CBUUID] = ["FFF0", "FFE0", "18F0", "FF00", "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"]
        .map { CBUUID(string: $0) }
    private let preferredWrite: [String] = ["FFF2", "FFE1", "FFF1", "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"]
    private let preferredNotify: [String] = ["FFF1", "FFE1", "FFF2", "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"]

    // 命令队列：串行发送，等 ">" 提示符或超时
    private var queue: [(cmd: String, timeout: Double, sessionID: UUID, done: (String) -> Void)] = []
    private var current: (cmd: String, timeout: Double, sessionID: UUID, done: (String) -> Void)?
    private var buffer = ""
    private var timeoutWork: DispatchWorkItem?
    private var pollTimer: Timer?
    private var initDone = false
    private var snapshotTakenOnConnect = false
    private var lastPeriodicSnapshotAt: Date?

    /// 油量读数统一入口（ELM/AD20 两路共用）：连接后首读记「连接」快照，
    /// 之后连接期间每 60 秒记一张「行驶中」快照。旧版只在连接/断开各记一张，
    /// 长连接（OBD 常电、蓝牙一直连着）时连接快照可能在行程前数小时、
    /// 断开快照还没发生，行程详情出发/结束油量双双匹配不到。
    private func recordFuelReading(_ pct: Double) {
        fuelPercent = pct
        if !snapshotTakenOnConnect {
            snapshotTakenOnConnect = true
            lastPeriodicSnapshotAt = Date()
            OBDSnapshotStore.shared.add(fuelPercent: pct,
                                        odometerKm: odometerProvider(), source: "连接")
        } else if lastPeriodicSnapshotAt == nil
                    || Date().timeIntervalSince(lastPeriodicSnapshotAt!) >= 60 {
            lastPeriodicSnapshotAt = Date()
            OBDSnapshotStore.shared.add(fuelPercent: pct,
                                        odometerKm: odometerProvider(), source: "行驶中")
        }
    }
    /// 燃油流量读数统一入口（ELM/AD20 两路共用）：梯形积分累计耗油。
    /// 间隔 >12 秒（后台挂起/断连）不积分——那段时间烧的油没测到，
    /// 行程匹配时靠样本断档判定回退估算，不冒充实测。
    private func recordFuelRate(_ lph: Double, source: String) {
        let now = Date()
        if let last = lastFuelRate, let lastAt = lastFuelRateAt {
            let dt = now.timeIntervalSince(lastAt)
            if dt > 0, dt <= 12 {
                OBDFuelUseStore.shared.addCum((last + lph) / 2 * dt / 3600)
            }
        }
        lastFuelRate = lph
        lastFuelRateAt = now
        fuelRateLph = lph
        fuelRateSource = source
        OBDFuelUseStore.shared.record(source: source)
    }

    /// MAF（g/s）换算燃油流量 L/h：÷14.7 空燃比得燃油 g/s，×3600÷745g/L
    static func mafToLph(_ mafGs: Double) -> Double { mafGs * 3600 / (14.7 * 745) }

    // GATT 全量收集 + 写/通知特征逐对探测（AD20 等私有终端特征未知，不能靠猜一对）
    private var allChars: [(service: CBUUID, char: CBCharacteristic)] = []
    private var pendingServiceCount = 0
    private var probing = false
    private var probePairs: [(write: CBCharacteristic, notify: CBCharacteristic)] = []
    private var probeIndex = 0
    private var lastDataAt: Date?
    private var pollFailCycles = 0
    /// ECU 存活判定（1.0.23）：AD20 常电、熄火后蓝牙不断、ECU 睡眠无响应，
    /// 旧实时值会冻结在界面（老大实测熄火仍显 880 转/14.4V）。
    /// 以转速/车速快轮询为存活信号（ATRV 是适配器自身电压、ECU 睡了也回，不算），
    /// 连续 8 秒无新数据判定 ECU 睡眠：清实时数据标 --、走断开刷新链
    /// （含灵动岛中断后结束）；数据回来自动恢复连接事件。
    private var lastEcuDataAt: Date?
    private var ecuAsleep = false
    private static let ecuStaleThreshold: TimeInterval = 8
    // AD20 私有协议状态
    private var ad20Seq: UInt8 = 0
    private var ad20WriteChar: CBCharacteristic?
    private var ad20Queue: [(payload: [UInt8], timeout: Double, sessionID: UUID, match: ([UInt8]) -> Bool, done: ([UInt8]?) -> Void)] = []
    private var ad20Current: (payload: [UInt8], timeout: Double, sessionID: UUID, match: ([UInt8]) -> Bool, done: ([UInt8]?) -> Void)?
    private var ad20TimeoutWork: DispatchWorkItem?
    private var ad20RxState = 0   // 0等55 1seq 2len 3payload 4checksum
    private var ad20RxSeq: UInt8 = 0
    private var ad20RxLen = 0
    private var ad20RxPayload: [UInt8] = []
    private var ad20RxEscape = false
    var ad20ProtocolIndex = -1   // 已探测成功的 AD20 协议下标，-1=未就绪
    private var ad20DeviceInfoOK = false

    func log(_ msg: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        diagLog.append("[\(f.string(from: Date()))] \(msg)")
        if diagLog.count > 400 { diagLog.removeFirst(diagLog.count - 400) }
    }
    func clearDiagLog() { diagLog = [] }
    var diagLogText: String { (gattSummary + ["---"] + diagLog).joined(separator: "\n") }
    static func hex(_ data: Data) -> String { data.map { String(format: "%02X", $0) }.joined(separator: " ") }
    static func printable(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
    static func propsText(_ c: CBCharacteristic) -> String {
        var parts: [String] = []
        if c.properties.contains(.read) { parts.append("read") }
        if c.properties.contains(.write) { parts.append("write") }
        if c.properties.contains(.writeWithoutResponse) { parts.append("writeNoResp") }
        if c.properties.contains(.notify) { parts.append("notify") }
        if c.properties.contains(.indicate) { parts.append("indicate") }
        return parts.joined(separator: ",")
    }

    private override init() {
        super.init()
        if let idStr = UserDefaults.standard.string(forKey: Self.savedDeviceIDKey) {
            savedDeviceID = UUID(uuidString: idStr)
            savedDeviceName = UserDefaults.standard.string(forKey: Self.savedDeviceNameKey)
            if savedDeviceID != nil {
                statusText = "等待 OBD 通电自动连接（上车启动后自动连）"
            }
        }
        // 状态恢复：App 被系统杀掉后，蓝牙连接事件可唤醒 App 重连
        // （用户手动上滑杀 App 时 iOS 不唤醒，属系统限制）
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "com.afu.ct5chekong.obd-central"
        ])
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    @objc private func appWillEnterForeground() {
        // 回前台检查通信：蓝牙连着但 ECU 失效（未初始化/数据过期）→ 自动恢复，不等手动断开
        if isBLEConnected, !initDone, machine.probeToken == nil,
           machine.state == .bleConnected || machine.state == .failed {
            // 探测/初始化进行中不重复启动（R2.2）；仅无探测任务时恢复
            log("回前台发现蓝牙已连但 ECU 未初始化，触发自动恢复")
            machine.resetProtocolSwitches()
            if ad20Mode { startAD20() } else if isAD20Device() { startAD20() } else { startProbe() }
        } else if isConnected, initDone, let last = lastEcuDataAt, Date().timeIntervalSince(last) > 15 {
            log("回前台发现 ECU 数据过期\(Int(Date().timeIntervalSince(last)))秒，检查轮询")
            startPolling()
        }
        tryAutoConnect()
        // 已连接状态下回前台：补发连接事件，由 store 按数据新旧决定是否刷新
        // （后台连接时刷新可能被系统挂起，回前台数据旧则补刷一次）
        if connectionEventActive {
            onConnectionChange?(true)
            // 后台期间轮询被挂起、定期快照断档，回前台用最近油量补记一张
            if let pct = fuelPercent { recordFuelReading(pct) }
        }
    }

    /// App 启动/进入前台时调用：有记忆设备则挂 pending connect；
    /// 已连接则补发连接事件（store 数据旧才真刷，防抖在 store 侧）
    func appDidBecomeActive() {
        tryAutoConnect()
        if connectionEventActive { onConnectionChange?(true) }
    }

    /// 自动连接：retrieve 已记忆设备并发起 pending connect，
    /// OBD 未通电时连接请求由系统挂起，通电广播后自动连上。
    private func cancelReconnectWork() {
        reconnectWork?.cancel(); reconnectWork = nil
        machine.cancelReconnect()
    }

    private func scheduleAutoReconnect() {
        reconnectWork?.cancel(); reconnectWork = nil
        guard let scheduled = machine.scheduleReconnect() else {
            statusText = "自动重连已停止，请手动扫描连接"
            syncMachine()
            return
        }
        syncMachine()
        let gen = scheduled.generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.machine.noteReconnectFired(generation: gen) else { return }
            self.autoReconnectAttempts = self.machine.reconnectAttempts
            guard !self.manualDisconnect, !self.isBLEConnected else { return }
            self.tryAutoConnect()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + scheduled.delay, execute: work)
    }

    private func tryAutoConnect() {
        guard !manualDisconnect, connectedName == nil, !pendingAutoConnect,
              machine.sessionID == nil, central.state == .poweredOn else { return }
        guard let savedID = savedDeviceID else {
            // 没记住设备：自动扫描，扫到疑似 OBD（AD20 等）自动连接并记住
            if !scanning { startScan(auto: true) }
            return
        }
        guard let p = central.retrievePeripherals(withIdentifiers: [savedID]).first else {
            statusText = "已记忆的 OBD 找不到了，请手动扫描连接一次"
            return
        }
        stopScan()
        cancelReconnectWork()
        peripheral = p
        p.delegate = self
        _ = machine.beginConnection(peripheralID: p.identifier); syncMachine()
        pendingAutoConnect = true
        statusText = "等待 OBD 通电自动连接（上车启动后自动连）"
        central.connect(p, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true,
            CBConnectPeripheralOptionNotifyOnNotificationKey: true
        ])
        // pending connect 明确超时（30 分钟等通电窗口），超时清理并走退避重连
        let pendingSession = machine.sessionID
        connectTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pendingAutoConnect,
                  self.machine.sessionID == pendingSession else { return }
            self.log("pending connect 超时，清理并退避重连")
            self.pendingAutoConnect = false
            self.central.cancelPeripheralConnection(p)
            self.machine.disconnect(manual: false, willReconnect: true); self.syncMachine()
            self.scheduleAutoReconnect()
        }
        connectTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1800, execute: work)
    }

    /// 手动断开后恢复自动连接意图并立即尝试
    func resumeAutoConnect() {
        manualDisconnect = false
        machine.setManualDisconnect(false)
        machine.resetReconnect()
        tryAutoConnect()
    }

    /// 快捷指令后台触发「连接 OBD」：不打开界面，恢复自动连接意图并挂 pending connect。
    /// 总里程注入缺失时快照里程为空，不影响连接。
    @discardableResult
    func connectFromShortcut() -> String {
        if let name = connectedName {
            return "OBD \(name)：\(statusText)"
        }
        guard savedDeviceID != nil else {
            return "还没记住 OBD 设备，请先打开 APEX 在「我的 → 蓝牙 OBD」手动连接一次"
        }
        manualDisconnect = false
        machine.setManualDisconnect(false)
        machine.resetReconnect()
        tryAutoConnect()
        if pendingAutoConnect {
            return "已开始自动连接 OBD，上车通电后自动连上"
        }
        switch central.state {
        case .poweredOff:
            return "蓝牙未开启；已恢复自动连接，打开蓝牙后自动连 OBD"
        case .unauthorized:
            return "蓝牙权限未允许，去设置 → APEX 打开蓝牙"
        case .poweredOn:
            // retrieve 失败等情况，statusText 已写明原因
            return statusText
        default:
            // 蓝牙状态未定：poweredOn 回调会补触发 tryAutoConnect
            return "已恢复自动连接，蓝牙就绪后自动连 OBD"
        }
    }

    /// 忘记已记忆设备：清除记忆并断开，不再自动连接
    func forgetDevice() {
        savedDeviceID = nil
        savedDeviceName = nil
        UserDefaults.standard.removeObject(forKey: Self.savedDeviceIDKey)
        UserDefaults.standard.removeObject(forKey: Self.savedDeviceNameKey)
        manualDisconnect = true
        machine.setManualDisconnect(true)
        reconnectWork?.cancel(); reconnectWork = nil
        connectTimeoutWork?.cancel(); connectTimeoutWork = nil
        pendingAutoConnect = false
        cancelQueuedCommands()
        machine.disconnect(manual: true, willReconnect: false); syncMachine()
        connectedName = nil
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        statusText = "已忘记设备，不再自动连接"
    }

    // MARK: 扫描 / 连接
    func startScan(auto: Bool = false) {
        autoScan = auto
        guard central.state == .poweredOn else {
            statusText = "蓝牙未开启或未授权，去设置里打开蓝牙并允许 APEX 使用"
            return
        }
        guard machine.sessionID == nil else { return }
        _ = machine.startScanning(); syncMachine()
        devices = []
        discovered = [:]
        scanning = true
        statusText = "扫描中…（OBD 插在车上并通电）"
        // 不限服务扫描：部分万车宝不广播服务 UUID，按名称识别
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.scanning else { return }
            self.stopScan()
            if self.devices.isEmpty { self.statusText = "没扫到设备，确认 OBD 已插好通电再扫" }
        }
        scanTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    func stopScan() {
        scanning = false
        scanTimeoutWork?.cancel(); scanTimeoutWork = nil
        machine.stopScanning(); syncMachine()
        central.stopScan()
    }

    func connect(_ device: OBDDevice) {
        guard let p = discovered[device.id] else { return }
        manualDisconnect = false
        machine.setManualDisconnect(false)
        machine.resetReconnect()
        reconnectWork?.cancel(); reconnectWork = nil
        pendingAutoConnect = false
        cancelQueuedCommands()
        if let old = peripheral {
            // 同设备重连也先取消旧连接；旧断开回调由 stale 列表消费，不清新 Session
            central.cancelPeripheralConnection(old)
            pollTimer?.invalidate(); pollTimer = nil
            initDone = false; elmReady = false; probing = false
        }
        stopScan()
        peripheral = p
        p.delegate = self
        let sid = machine.beginConnection(peripheralID: p.identifier); syncMachine()
        statusText = "连接 \(device.name)…"
        central.connect(p, options: nil)
        connectTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.machine.sessionID == sid,
                  self.machine.state == .connecting else { return }
            self.log("连接超时，取消本次连接")
            self.central.cancelPeripheralConnection(p)
            self.machine.fail(); self.syncMachine()
            self.statusText = "连接失败：超时，请确认 OBD 通电后重试"
        }
        connectTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    /// 手动断开：取消自动重连意图，本次运行不再自动连接
    /// （重启 App 或点「恢复自动连接」后恢复）
    func disconnect() {
        manualDisconnect = true
        machine.setManualDisconnect(true)
        reconnectWork?.cancel(); reconnectWork = nil
        connectTimeoutWork?.cancel(); connectTimeoutWork = nil
        pendingAutoConnect = false
        cancelQueuedCommands()
        pollTimer?.invalidate(); pollTimer = nil
        initDone = false; elmReady = false; probing = false
        machine.disconnect(manual: true, willReconnect: false); syncMachine()
        connectedName = nil
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        statusText = "已手动断开，本次不再自动连接（重启 App 或恢复自动连接后恢复）"
    }

    // MARK: 命令发送
    /// 取消当前/排队指令并回调空结果释放调用链；旧 Session 指令绝不带入新连接
    private func cancelQueuedCommands() {
        timeoutWork?.cancel(); timeoutWork = nil
        ad20TimeoutWork?.cancel(); ad20TimeoutWork = nil
        diagStats.noteCancel(count: ([current].compactMap { $0 } + queue).count
            + ([ad20Current].compactMap { $0 } + ad20Queue).count)
        let elm = ([current].compactMap { $0 } + queue)
        queue = []; current = nil; buffer = ""
        let ad20 = ([ad20Current].compactMap { $0 } + ad20Queue)
        ad20Queue = []; ad20Current = nil
        elm.forEach { $0.done("") }
        ad20.forEach { $0.done(nil) }
    }
    private func send(_ cmd: String, timeout: Double = 3, done: @escaping (String) -> Void = { _ in }) {
        guard let sid = machine.sessionID, let pid = machine.peripheralID,
              machine.canWrite(peripheralID: pid, sessionID: sid,
                               characteristicBelongsToPeripheral: writeCharOwnerID == pid) else {
            log("发送被拒（Session/状态不允许）：\(cmd)")
            done("")
            return
        }
        diagStats.noteEnqueue(length: queue.count + 1)
        queue.append((cmd, timeout, sid, { [weak self] r in
            guard self?.machine.sessionID == sid else { return }
            done(r)
        }))
        pump()
    }

    /// 诊断页手动发命令
    func sendDiagCommand(_ cmd: String) {
        if ad20Mode {
            log("手动探针：重读 AD20 设备信息 6002/0x82")
            ad20ReadInfo(param: 0x82) { [weak self] r in
                self?.log("6002/0x82 响应：\(r.map { Self.hex(Data($0)) } ?? "（无响应/超时）")")
            }
            return
        }
        guard isSessionReady, writeChar != nil else { log("手动发送 \(cmd)：会话未就绪或无写特征"); return }
        send(cmd, timeout: 5) { [weak self] r in
            self?.log("手动 \(cmd) 完成，响应 \(r.isEmpty ? "（空/超时）" : Self.printable(Data(r.utf8)))")
        }
    }

    /// 诊断页重新逐对探测写/通知特征
    func reprobe() {
        guard isBLEConnected, machine.probeToken == nil else { log("重新探测：未连接或探测进行中"); return }
        pollTimer?.invalidate(); pollTimer = nil
        initDone = false; elmReady = false
        machine.resetProtocolSwitches()
        cancelQueuedCommands()
        transitionSession(to: .initializingOBD)
        if isAD20Device() { startAD20() } else { startProbe() }
    }

    private func pump() {
        guard current == nil, let next = queue.first else { return }
        guard let p = peripheral, let wc = writeChar, p.state == .connected,
              machine.canWrite(peripheralID: p.identifier, sessionID: next.sessionID,
                               characteristicBelongsToPeripheral: writeCharOwnerID == p.identifier) else {
            queue.removeFirst()
            log("丢弃失效 Session 排队指令：\(next.cmd)")
            next.done("")
            pump()
            return
        }
        queue.removeFirst()
        diagStats.noteDequeue(length: queue.count)
        current = next
        buffer = ""
        let data = Data((next.cmd + "\r").utf8)
        // BLE 串口类特征多要求 writeWithoutResponse；两者都支持时优先无响应写，
        // 只支持 withResponse 时才用它（错误由 didWriteValueFor 记录日志）
        let type: CBCharacteristicWriteType =
            wc.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        log("TX → \(wc.uuid.uuidString) [\(type == .withoutResponse ? "noResp" : "withResp")] \(next.cmd)\\r  hex: \(Self.hex(data))")
        // 按外设可接受的最大写长分片（无响应写），保守下限 20
        let mtu = max(20, p.maximumWriteValueLength(for: type))
        var offset = 0
        while offset < data.count {
            let end = min(offset + mtu, data.count)
            p.writeValue(data.subdata(in: offset..<end), for: wc, type: type)
            offset = end
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.current?.sessionID == next.sessionID else { return }
            self.diagStats.noteQueueTimeout()
            self.log("命令 \(next.cmd) 超时（\(next.timeout)s），已收：\(self.buffer.isEmpty ? "（空）" : Self.printable(Data(self.buffer.utf8)))")
            self.finishCurrent()
        }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + next.timeout, execute: work)
    }

    private func finishCurrent() {
        timeoutWork?.cancel()
        guard let cur = current else { return }
        current = nil
        if !buffer.isEmpty { lastDataAt = Date(); _ = machine.markDataReceived(valid: false); syncMachine() }
        cur.done(buffer)
        buffer = ""
        pump()
    }

    // MARK: 特征逐对探测（找真正能收发 ELM 文本的那一对）
    private func isStandardService(_ uuid: CBUUID) -> Bool {
        let u = uuid.uuidString.uppercased()
        let std = ["1800", "1801", "180A", "180F", "1812", "180D", "1816", "1818"]
        return std.contains(u) || std.contains { u.hasPrefix("0000" + $0) }
    }

    private func startProbe() {
        guard let sid = machine.sessionID, let token = machine.beginProbe(sessionID: sid) else {
            log("ELM 探测未启动：无 Session 或已有探测任务")
            return
        }
        transitionSession(to: .initializingOBD)
        let writes = allChars.filter {
            !isStandardService($0.service) &&
            ($0.char.properties.contains(.write) || $0.char.properties.contains(.writeWithoutResponse))
        }
        let notifies = allChars.filter {
            !isStandardService($0.service) &&
            ($0.char.properties.contains(.notify) || $0.char.properties.contains(.indicate))
        }
        func score(service: CBUUID, uuid: String, preferred: [String]) -> Int {
            var sc = 0
            if knownServices.contains(service) { sc += 10 }
            if let i = preferred.firstIndex(of: uuid) { sc += 20 - i * 2 }
            return sc
        }
        var pairs: [(w: CBCharacteristic, n: CBCharacteristic, sc: Int)] = []
        for w in writes {
            for n in notifies {
                var sc = score(service: w.service, uuid: w.char.uuid.uuidString.uppercased(), preferred: preferredWrite)
                       + score(service: n.service, uuid: n.char.uuid.uuidString.uppercased(), preferred: preferredNotify)
                if w.service == n.service { sc += 5 }
                if w.char.uuid != n.char.uuid { sc += 3 }
                pairs.append((w.char, n.char, sc))
            }
        }
        pairs.sort { $0.sc > $1.sc }
        probePairs = Array(pairs.prefix(8)).map { (write: $0.w, notify: $0.n) }
        log("探测候选：写特征 \(writes.count) 个、通知特征 \(notifies.count) 个、组合 \(probePairs.count) 对")
        guard !probePairs.isEmpty else {
            machine.endProbe(token: token)
            machine.fail(); syncMachine()
            statusText = "连接失败：没找到可写/可通知特征（看 OBD 诊断日志）"
            log("无候选特征对，无法发命令")
            return
        }
        probing = true
        probeIndex = 0
        statusText = "探测 OBD 通信特征…"
        probeNext()
    }

    private func probeNext() {
        guard probing else { return }
        guard probeIndex < probePairs.count else {
            probing = false
            elmReady = false
            if let t = machine.probeToken { machine.endProbe(token: t) }
            log("全部 \(probePairs.count) 对特征 ATI 均无 ELM/OK 响应")
            if ad20Chars() != nil, machine.registerProtocolSwitch() {
                log("ELM 无响应且存在 AD20 特征（写0004/通知0003），切换 AD20 私有协议")
                startAD20()
            } else {
                machine.fail(); syncMachine()
                statusText = "连接失败：未探测到 ELM327 响应（看 OBD 诊断日志）"
            }
            return
        }
        let pair = probePairs[probeIndex]
        writeChar = pair.write
        notifyChar = pair.notify
        writeCharOwnerID = peripheral?.identifier
        notifyCharOwnerID = peripheral?.identifier
        notifySessionID = machine.sessionID
        peripheral?.setNotifyValue(true, for: pair.notify)
        log("探测第 \(probeIndex + 1)/\(probePairs.count) 对：写 \(pair.write.uuid.uuidString) / 通知 \(pair.notify.uuid.uuidString)")
        let probeSession = machine.sessionID
        send("ATI", timeout: 2.5) { [weak self] r in
            guard let self, self.probing, self.machine.sessionID == probeSession else { return }
            let up = r.uppercased()
            // 私有二进制帧里也可能有 0x3E，不能只凭 ">" 判定 ELM
            let asciiText = r.unicodeScalars.allSatisfy { $0.value < 128 }
            if up.contains("ELM") || up.contains("OK") || (r.contains(">") && asciiText) {
                self.probing = false
                if let t = self.machine.probeToken { self.machine.endProbe(token: t) }
                self.log("探测成功：响应 \(Self.printable(Data(r.utf8)))")
                self.initializeELM()
            } else {
                if !r.isEmpty {
                    self.log("该对有非 ELM 数据（疑似私有协议）：\(Self.printable(Data(r.utf8))) hex: \(Self.hex(Data(r.utf8)))")
                }
                self.probeIndex += 1
                self.probeNext()
            }
        }
    }

    // MARK: 初始化 + 轮询
    private func initializeELM() {
        guard let sid = machine.sessionID else { return }
        transitionSession(to: .initializingOBD)
        statusText = "正在初始化"; log("OBD初始化开始")
        let steps = ["ATZ", "ATE0", "ATL0", "ATS0", "ATH0", "ATSP0"]
        var answered = 0
        func run(_ i: Int) {
            guard i < steps.count else {
                // 0100 触发 ECU 协议搜索（SEARCHING 可能较慢），确认真能读车
                send("0100", timeout: 8) { [weak self] r in
                    guard let self, self.machine.sessionID == sid else { return }
                    self.log("0100 响应：\(r.isEmpty ? "（空/超时）" : Self.printable(Data(r.utf8)))")
                    if answered == 0 && r.isEmpty {
                        self.elmReady = false
                        self.machine.fail(); self.syncMachine()
                        self.statusText = "连接失败：OBD 无响应（看 OBD 诊断日志）"
                        return
                    }
                    self.initDone = true
                    self.elmReady = true
                    self.pollFailCycles = 0
                    self.transitionSession(to: .sessionReady, sessionID: sid)
                    self.statusText = "设备就绪"; self.recoveryAttempts = 0; self.log("OBD初始化结束，会话就绪，轮询启动")
                    OpLogStore.log(.obd, "OBD 探测成功：ELM 实时读取中", result: "成功")
                    self.startPolling()
                }
                return
            }
            send(steps[i], timeout: steps[i] == "ATZ" ? 4 : 2) { [weak self] r in
                guard self?.machine.sessionID == sid else { return }
                if !r.isEmpty { answered += 1 }
                run(i + 1)
            }
        }
        run(0)
    }

    private var pollTick = 0
    private var pollStartedRounds = 0
    private var pollSkippedTicks = 0
    /// 优先级轮询：Timer 每 0.05 秒检查一次到期任务，但快字段（挡位/转速/车速）
    /// 目标周期 0.2 秒；每轮带快/非快公平陪跑槽。队列未空时整拍跳过不堆积，
    /// 慢 PID 不再整批排队堵住快数据。调度细则见 PollingPolicy.swift。
    private func startPolling() {
        guard let pollSession = machine.sessionID else { return }
        pollTimer?.invalidate()
        pollTick = 0
        pollStartedRounds = 0
        pollSkippedTicks = 0
        pollingScheduler.reset()
        pollingStartedAt = Date()
        if pollOnce() { pollStartedRounds += 1 }
        // .common 模式：界面滚动/后台保活期间 Timer 不停（默认模式滚动就停拍）
        pollTimer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, self.machine.sessionID == pollSession, self.isConnected else {
                // BLE 已断开（含迟到断开回调被消费的情形）立即停轮询，
                // 不再向死链路空转请求；重连初始化完成后 startPolling 恢复。
                self?.pollTimer?.invalidate(); self?.pollTimer = nil
                return
            }
            self.checkEcuStale()
            self.pollTick += 1
            if self.pollOnce() {
                self.pollStartedRounds += 1
            } else {
                self.pollSkippedTicks += 1
            }
            // 每 200 拍（10 秒）记一次实际发起/跳过数，诊断日志可核对真实刷新率
            if self.pollTick % 200 == 0 {
                self.log("优先级轮询：近10秒发起 \(self.pollStartedRounds) 轮、跳过/等待 \(self.pollSkippedTicks) 拍（快字段目标0.2s、快/非快公平陪跑）")
                self.pollStartedRounds = 0
                self.pollSkippedTicks = 0
            }
        }
        RunLoop.main.add(pollTimer!, forMode: .common)
    }

    /// 当前可调度任务：已判定不支持的 PID 不再入队；探测类任务延迟到连接稳定后，
    /// 且只占非快公平槽位。
    private func availablePollingTasks(now: Date) -> Set<PollingTask> {
        var tasks: Set<PollingTask> = [.engineRPM, .vehicleSpeed]
        if gearSource != nil || now >= nextGearProbeAt { tasks.insert(.gear) }
        if throttleSupported != false { tasks.insert(.throttle) }
        if fuelFlowSupported != false || mafSupported != false { tasks.insert(.fuelRate) }
        // 5E 供油耗时 MAF 仍单独低频刷新供驾驶舱显示；MAF 本身供油耗时不重复请求。
        if mafSupported != false, fuelFlowSupported == true { tasks.insert(.maf) }
        if engineLoadSupported != false { tasks.insert(.engineLoad) }
        if pedalDSupported != false { tasks.insert(.acceleratorPedalD) }
        if pedalESupported != false { tasks.insert(.acceleratorPedalE) }
        tasks.insert(.batteryVoltage)
        tasks.insert(.coolantTemperature)
        if oilTempSupported != false { tasks.insert(.oilTemperature) }
        if transTempSupported != false { tasks.insert(.transmissionTemperature) }
        if intakeTempSupported != false { tasks.insert(.intakeTemperature) }
        if intakePressureSupported == true || !intakePressureProbeDone {
            tasks.insert(.intakePressure)
        }
        if ambientTempSupported != false { tasks.insert(.ambientTemperature) }
        if baroSupported != false { tasks.insert(.barometricPressure) }
        tasks.insert(.fuelLevel)
        let probeReady = pollingStartedAt.map { now.timeIntervalSince($0) >= 3 } ?? false
        if freezeFrameProbePending || bitmapProbeIndex < 4 || manualProbeIndex < 4 {
            if probeReady { tasks.insert(.probe) }
        } else {
            // 探测项全部做完：本连接内不再排 probe 槽位。
            pollingScheduler.markUnsupported(.probe)
        }
        return tasks
    }

    private func notePollingSuccess() {
        pollFailCycles = 0
        if statusText.contains("无响应") {
            statusText = ad20Mode ? "已连接 · 实时读取中（AD20）" : "已连接 · 实时读取中"
        }
    }

    /// 转速/车速读到新值时调用（ELM/AD20 快轮询共用）：刷新存活时间；
    /// ECU 睡眠后数据回来（重新打火）恢复连接事件（保活/灵动岛随之恢复）。
    private func noteEcuData() {
        lastEcuDataAt = Date()
        if firstRpmAt == nil, (rpm ?? 0) > 0 {
            firstRpmAt = Date(); log("RPM首次有效数据 \(rpm ?? 0)")
            // 故障码链每步超时较长，延后自动读取且只在静止时启动，
            // 先让挡位/快数据稳定；用户手动点诊断读取不受此延迟影响。
            scheduleAutoDTCRead()
        }
        _ = machine.markDataReceived(valid: true); syncMachine()
        if ecuAsleep {
            ecuAsleep = false
            pollFailCycles = 0
            statusText = "实时数据正常"
            log("ECU 恢复响应，实时数据继续")
            OpLogStore.log(.obd, "ECU 恢复响应（重新打火），实时数据继续")
            notifyConnectionChange(true)
        }
    }

    private func scheduleAutoDTCRead() {
        let dtcSession = machine.sessionID
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.machine.sessionID == dtcSession, self.isConnected else { return }
            if (self.speedKmh ?? 0) > 0 {
                self.scheduleAutoDTCRead() // 行驶中不让诊断链堵挡位，静止后再读
                return
            }
            self.readDTCs()
        }
    }

    /// 每拍检查：曾有数据、现连续超阈值无转速/车速新值 → ECU 睡眠（熄火）。
    /// 慢轮询整轮串行超时可达数十秒，不能靠整轮失败计数判定，故用时间戳。
    private func checkEcuStale() {
        guard initDone, isConnected, !ecuAsleep,
              let last = lastEcuDataAt,
              Date().timeIntervalSince(last) >= Self.ecuStaleThreshold else { return }
        ecuAsleep = true
        log("ECU 连续 \(Int(Self.ecuStaleThreshold)) 秒无响应（熄火睡眠），清实时数据、触发断开刷新链")
        OpLogStore.log(.obd, "ECU 无响应（熄火），实时数据清零、触发断开刷新")
        // 断开收尾快照（与蓝牙真断开同口径）：结束油量 + 累计耗油收尾
        if let pct = fuelPercent, snapshotTakenOnConnect {
            OBDSnapshotStore.shared.add(fuelPercent: pct,
                                        odometerKm: odometerProvider(), source: "断开")
            snapshotTakenOnConnect = false
        }
        if let src = fuelRateSource {
            OBDFuelUseStore.shared.record(source: src, force: true)
        }
        if sessionActive { sessionEndedAt = Date() }
        sessionActive = false; lastSessionSpeedAt = nil; lastSessionSpeedKmh = nil
        // 清实时数据标 --（油量百分比保留作快照/显示，不冒充实时转速电压）
        rpm = nil; speedKmh = nil; voltage = nil; coolantC = nil
        oilTempC = nil; transTempC = nil; boostBar = nil; boostHistory = []; mafGs = nil; mafHistory = []
        manifoldKPa = nil; baroKPa = nil
        intakeTempC = nil; throttlePercent = nil; gearValue = nil; gearSelectorValue = nil
        gearSampleAt = nil; gearSelectorSampleAt = nil
        engineLoadPercent = nil; pedalDPercent = nil; pedalEPercent = nil
        ambientTempC = nil; intakePressureKPa = nil
        fuelRateLph = nil; lastFuelRate = nil; lastFuelRateAt = nil
        paramSampleAt = [:]
        _ = machine.checkDataTimeout(now: Date(), threshold: 0); syncMachine()
        statusText = "数据中断"
        // 断开记录链：保活停、发动机实时层清、停车/异常记录、灵动岛中断后结束。
        // 蓝牙本身未断（connectedName 保留），轮询继续，打火数据回来自动恢复。
        notifyConnectionChange(false)
    }

    /// 本轮挡位要探/读哪一路：已知来源只读该路；未知时依次探
    /// 221B30（换挡杆位置）-> 01A4（实际挡位）-> 22199A（实际挡位），每轮只发一个请求。
    private func gearRequestSource() -> Int {
        gearSource ?? [2, 0, 1][min(gearProbeCursor, 2)]
    }

    private func applyGear(_ value: Int, source: Int, raw: String) {
        guard (0...10).contains(value) else {
            log("挡位响应值 \(value) 超出 0-10 不采用，原始：\(raw)")
            noteGearRequestFailed(source: source)
            return
        }
        if gearSource != source {
            log("挡位通（\(source == 0 ? "01A4" : "22199A")）=\(value)，原始响应：\(raw)")
        }
        gearSource = source
        gearValue = value
        gearSampleAt = Date()
        diagStats.noteSuccess("gear"); diagStats.noteGearParsed(value: value)
        gearFailRounds = 0
        gearKnownFailCount = 0
        gearSourceText = source == 0 ? "实测 PID 01A4" : "实测 PID 22199A"
    }

    /// 22 1B30 社区映射：1=N、2=P、3=R、4...13=D1...D10。
    /// 只有真实响应落在 1...13 才锁定该来源；本车验证前报告中标为候选来源。
    private func applyGearSelector(_ value: Int, raw: String) {
        guard (1...13).contains(value) else {
            log("换挡杆位置 221B30 响应值 \(value) 超出 1-13 不采用，原始：\(raw)")
            noteGearRequestFailed(source: 2)
            return
        }
        if gearSource != 2 {
            log("换挡杆位置 221B30 通=\(value)，原始响应：\(raw)")
        }
        gearSource = 2
        gearSelectorValue = value
        gearSelectorSampleAt = Date()
        diagStats.noteSuccess("gear"); diagStats.noteGearParsed(value: value)
        gearValue = value >= 4 ? value - 3 : 0
        gearSampleAt = gearSelectorSampleAt
        gearFailRounds = 0
        gearKnownFailCount = 0
        gearSourceText = "候选实测 DID 221B30（待本车验证）"
    }

    private func noteGearRequestFailed(source: Int) {
        diagStats.noteFailure("gear"); diagStats.noteGearLost(); diagStats.noteRetry("gear")
        if gearSource == source {
            gearKnownFailCount += 1
            if gearKnownFailCount >= 3 {
                log("挡位来源 \(source) 连续 3 次无合理响应，重新轮探三路来源")
                gearSource = nil
                gearProbeCursor = 0
                gearKnownFailCount = 0
                gearFailRounds = 0
                nextGearProbeAt = Date()
                gearSourceText = "未探到挡位 PID"
            }
            return
        }
        guard gearSource == nil else { return }
        gearProbeCursor += 1
        if gearProbeCursor >= 3 {
            gearProbeCursor = 0
            gearFailRounds += 1
            let delay: TimeInterval = gearFailRounds >= 3 ? 15 : 1
            nextGearProbeAt = Date().addingTimeInterval(delay)
            gearSourceText = "未探到挡位 PID"
            log("挡位 221B30/01A4/22199A 一轮均无合理响应（第\(gearFailRounds)轮），\(Int(delay))秒后重试；无实测显示 --，不推断 P/D")
        }
    }

    /// 增压换算：(歧管绝对压力 − 大气压)/100 = bar。负值=真空，如实显示。
    private func applyBoost() {
        guard let map = manifoldKPa else { return }
        let baro = baroKPa ?? 101
        boostBar = (map - Double(baro)) / 100.0
        boostSupported = true
        if let bar = boostBar {
            let now = Date()
            if boostHistory.last.map({ now.timeIntervalSince($0.date) >= 0.9 }) ?? true {
                boostHistory.append((date: now, bar: bar))
                boostHistory.removeAll { now.timeIntervalSince($0.date) > 60 }
            }
        }
        boostFailCount = 0
    }
    private func boostProbeFailed() {
        // 1.0.25实车：0B每轮超时且位图0100=BE5FA813证不支持。连接探一次失败即停发，
        // 不再每轮1s超时拖慢；厂家DID 2220E3探针随后接力，增压暂保持 --。
        boostFailCount += 1
        if boostSupported != true {
            boostSupported = false
            log("增压标准路 PID 0B 无响应（位图亦证不支持），停发；转探GM厂家DID 2220E3，增压显示 --")
        }
    }
    /// 本慢轮询是否探 2220E3：通了每轮轮询；未通每轮探，连续失败10次后降为每10慢轮询探一次。
    /// 0B 未判定失败前不探（先探0B一次）。每慢轮询只调用一次。
    private func boostDidDue() -> Bool {
        if boostDidSupported == true { return true }
        guard boostSupported == false else { return false }
        if boostDidFailCount < 10 { return true }
        boostDidSkipRounds += 1
        if boostDidSkipRounds >= 10 { boostDidSkipRounds = 0; return true }
        return false
    }
    /// GM厂家增压 DID 2220E3 响应：62 20E3 + 2字节，kPa=val/100（OBDb CT5_BP_ACT）。
    /// 探测期原始响应每探必记诊断日志；合理范围0-400kPa才采用并转每慢轮询轮询，
    /// 增压=(kPa-大气压)/100 bar。判定结果（通/连续10次不通降频）另写操作日志。
    private func applyBoostDid(kPa: Double, raw: String, addr: String) {
        let probing = boostDidSupported != true
        if probing { log("增压厂家DID 2220E3（\(addr)）原始响应：\(raw.isEmpty ? "（空/超时）" : raw)") }
        guard (0...400).contains(kPa) else {
            if probing {
                boostDidFailCount += 1
                boostDidVariant = 1 - boostDidVariant  // 物理/广播交替
                if boostDidFailCount == 10 {
                    log("增压厂家DID 2220E3 物理DA11/广播DB33交替连续10次无合理响应，降为每10慢轮询探一次，增压保持 --")
                    OpLogStore.log(.obd, "增压判定：厂家DID 2220E3 物理/广播交替连续10次无响应，增压 --，降为每10慢轮询探一次", result: "不支持")
                }
            }
            return
        }
        if probing {
            log("增压厂家DID 2220E3 通（\(addr)）：\(kPa)kPa，转每慢轮询轮询")
            OpLogStore.log(.obd, "增压判定：厂家DID 2220E3 通（\(addr)），\(kPa)kPa，增压开始显示", result: "成功")
        }
        boostDidSupported = true
        boostDidFailCount = 0
        manifoldKPa = kPa
        applyBoost()
    }
    private func baroProbeFailed() {
        baroFailCount += 1
        if baroFailCount >= 3, baroSupported != true {
            baroSupported = false
            pollingScheduler.markUnsupported(.barometricPressure)
            log("大气压 PID 33 无响应，判定不支持本连接停发，增压换算改用标准大气压 101kPa 兜底")
            applyBoost()
        }
    }

    /// ELM 公平轮询：队列空才选任务；挡位首位，快/非快双槽 WFQ。
    @discardableResult
    private func pollOnce() -> Bool {
        if ad20Mode { return ad20PollOnce() }
        guard isConnected, initDone, elmReady, queue.isEmpty, current == nil else { return false }
        let tasks = pollingScheduler.select(now: Date(), available: availablePollingTasks(now: Date()),
                                        visible: visiblePollingTasks)
        guard !tasks.isEmpty else { return false }
        for task in tasks { enqueueELMTask(task) }
        return true
    }

    private func enqueueELMTask(_ task: PollingTask) {
        diagStats.noteRequest(task.rawValue)
        switch task {
        case .gear:
            enqueueGearELM()
        case .engineRPM:
            send("010C", timeout: task.timeout) { [weak self] r in
                if let b = Self.pidBytes(r, pid: "0C"), b.count >= 2 {
                    self?.rpm = (b[0] * 256 + b[1]) / 4
                    self?.noteEcuData(); self?.notePollingSuccess()
                } else { self?.noteFieldInvalid("engine_rpm") }
            }
        case .vehicleSpeed:
            send("010D", timeout: task.timeout) { [weak self] r in
                if let b = Self.pidBytes(r, pid: "0D"), let v = b.first {
                    self?.speedKmh = v
                    self?.noteEcuData(); self?.notePollingSuccess()
                } else { self?.noteFieldInvalid("vehicle_speed") }
            }
        case .throttle:
            send("0111", timeout: throttleSupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "11"), let v = b.first {
                    self.throttlePercent = Int((Double(v) * 100 / 255).rounded())
                    self.throttleSupported = true; self.throttleFailCount = 0
                } else {
                    self.throttleFailCount += 1
                    if self.throttleFailCount >= 3 { self.throttleSupported = false; self.log("节气门 PID 11 连续3次无响应，判定不支持并停发") }
                }
            }
        case .fuelRate:
            enqueueFuelRateELM()
        case .maf:
            enqueueMAFELM(recordFuel: false)
        case .engineLoad:
            send("0104", timeout: engineLoadSupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "04"), let v = b.first {
                    self.engineLoadPercent = Int((Double(v) * 100 / 255).rounded())
                    self.engineLoadSupported = true; self.engineLoadFailCount = 0
                } else {
                    self.engineLoadFailCount += 1
                    if self.engineLoadFailCount >= 3 { self.engineLoadSupported = false; self.log("发动机负荷 PID 04 连续3次无响应，判定不支持并停发") }
                }
            }
        case .acceleratorPedalD:
            send("0149", timeout: pedalDSupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "49"), let v = b.first {
                    self.pedalDPercent = Int((Double(v) * 100 / 255).rounded())
                    self.pedalDSupported = true; self.pedalDFailCount = 0
                } else {
                    self.pedalDFailCount += 1
                    if self.pedalDFailCount >= 3 { self.pedalDSupported = false; self.log("加速踏板D PID 49 连续3次无响应，判定不支持并停发") }
                }
            }
        case .acceleratorPedalE:
            send("014A", timeout: pedalESupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "4A"), let v = b.first {
                    self.pedalEPercent = Int((Double(v) * 100 / 255).rounded())
                    self.pedalESupported = true; self.pedalEFailCount = 0
                } else {
                    self.pedalEFailCount += 1
                    if self.pedalEFailCount >= 3 { self.pedalESupported = false; self.log("加速踏板E PID 4A 连续3次无响应，判定不支持并停发") }
                }
            }
        case .batteryVoltage:
            send("ATRV", timeout: task.timeout) { [weak self] r in
                if let v = Self.parseVoltage(r) { self?.voltage = v }
            }
        case .coolantTemperature:
            send("0105", timeout: task.timeout) { [weak self] r in
                if let b = Self.pidBytes(r, pid: "05"), let v = b.first { self?.coolantC = v - 40 }
            }
        case .oilTemperature:
            send("015C", timeout: oilTempSupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "5C"), let v = b.first {
                    self.oilTempC = v - 40; self.oilTempSupported = true; self.oilTempFailCount = 0
                } else {
                    self.oilTempFailCount += 1
                    if self.oilTempFailCount >= 3 { self.oilTempSupported = false; self.log("机油温度 PID 5C 连续3次无响应，判定不支持并停发") }
                }
            }
        case .transmissionTemperature:
            send("221940", timeout: transTempSupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                let hex = r.uppercased().filter { $0.isHexDigit }
                if let range = hex.range(of: "621940"),
                   let v = Int(String(hex[range.upperBound...].prefix(2)), radix: 16) {
                    self.transTempC = v - 40; self.transTempSupported = true; self.transTempFailCount = 0
                } else {
                    self.transTempFailCount += 1
                    if self.transTempFailCount >= 3 { self.transTempSupported = false; self.log("变速箱油温 221940 连续3次无响应，判定不支持并停发（ELM 未设 TCM 头）") }
                }
            }
        case .intakeTemperature:
            send("010F", timeout: intakeTempSupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "0F"), let v = b.first {
                    self.intakeTempC = v - 40; self.intakeTempSupported = true; self.intakeTempFailCount = 0
                } else {
                    self.intakeTempFailCount += 1
                    if self.intakeTempFailCount >= 3 { self.intakeTempSupported = false; self.log("进气温度 PID 0F 连续3次无响应，判定不支持并停发") }
                }
            }
        case .intakePressure:
            let probing = !intakePressureProbeDone
            intakePressureProbeDone = true
            send("010B", timeout: probing ? 0.5 : task.timeout) { [weak self] r in
                guard let self else { return }
                if probing { self.log("进气压力 PID 0B 探测原始响应：\(r.isEmpty ? "（空/超时）" : Self.printable(Data(r.utf8)))") }
                if let b = Self.pidBytes(r, pid: "0B"), let v = b.first {
                    self.intakePressureKPa = Double(v); self.intakePressureSupported = true
                } else if probing {
                    self.intakePressureSupported = false
                    self.pollingScheduler.markUnsupported(.intakePressure)
                    self.log("进气压力 PID 0B 探测无响应，判定不支持本连接停发")
                }
            }
        case .ambientTemperature:
            send("0146", timeout: ambientTempSupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "46"), let v = b.first {
                    self.ambientTempC = v - 40; self.ambientTempSupported = true; self.ambientTempFailCount = 0
                } else {
                    self.ambientTempFailCount += 1
                    if self.ambientTempFailCount >= 3 { self.ambientTempSupported = false; self.log("环境温度 PID 46 连续3次无响应，判定不支持并停发") }
                }
            }
        case .barometricPressure:
            send("0133", timeout: baroSupported == true ? task.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "33"), let v = b.first {
                    self.baroKPa = v; self.baroSupported = true; self.baroFailCount = 0
                    self.applyBoost()
                } else { self.baroProbeFailed() }
            }
        case .fuelLevel:
            send("012F", timeout: task.timeout) { [weak self] r in
                guard let self, let b = Self.pidBytes(r, pid: "2F"), let v = b.first else { return }
                self.recordFuelReading(Double(v) * 100.0 / 255.0)
            }
        case .probe:
            enqueueProbeELM()
        }
    }

    private func enqueueFuelRateELM() {
        if fuelFlowSupported == true || (fuelFlowSupported == nil && !fuelProbeUseMAF) {
            send("015E", timeout: fuelFlowSupported == true ? PollingTask.fuelRate.timeout : 0.5) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "5E"), b.count >= 2 {
                    self.fuelFlowSupported = true; self.fuelFlowFailCount = 0
                    self.recordFuelRate(Double(b[0] * 256 + b[1]) / 20, source: "燃油流量")
                } else {
                    self.fuelFlowFailCount += 1
                    self.fuelProbeUseMAF = true // 下一槽位先试 MAF，不让 5E 探测堵住空气流量
                    if self.fuelFlowFailCount >= 3 {
                        self.fuelFlowSupported = false
                        self.log("燃油流量 PID 5E 连续3次无响应，判定不支持，改 MAF 换算")
                    }
                }
            }
        } else {
            enqueueMAFELM(recordFuel: true)
        }
    }

    private func enqueueMAFELM(recordFuel: Bool) {
        send("0110", timeout: mafSupported == true ? PollingTask.maf.timeout : 0.5) { [weak self] r in
            guard let self else { return }
            if let b = Self.pidBytes(r, pid: "10"), b.count >= 2 {
                self.mafSupported = true; self.mafFailCount = 0
                let gs = Double(b[0] * 256 + b[1]) / 100
                self.mafGs = gs
                let now = Date()
                if self.mafHistory.last.map({ now.timeIntervalSince($0.date) >= 0.9 }) ?? true {
                    self.mafHistory.append((date: now, gs: gs))
                    self.mafHistory.removeAll { now.timeIntervalSince($0.date) > 60 }
                }
                if recordFuel {
                    if self.fuelFlowSupported == nil, self.fuelFlowFailCount > 0 {
                        self.fuelFlowSupported = false
                        self.log("MAF PID 10 已通且 5E 曾无响应，油耗改 MAF 换算，不再反复探测 5E")
                    }
                    self.recordFuelRate(Self.mafToLph(gs), source: "MAF换算")
                }
            } else {
                self.mafFailCount += 1
                if recordFuel, self.fuelFlowSupported == nil { self.fuelProbeUseMAF = false }
                if self.mafFailCount >= 3 {
                    self.mafSupported = false
                    self.log("MAF PID 10 连续3次无响应，判定不支持并停发")
                }
            }
        }
    }

    private func enqueueGearELM() {
        let source = gearRequestSource()
        let timeout = PollingTask.gear.timeout
        switch source {
        case 2:
            send("221B30", timeout: timeout) { [weak self] r in
                guard let self else { return }
                let hex = r.uppercased().filter { $0.isHexDigit }
                if let range = hex.range(of: "621B30"),
                   let v = Int(String(hex[range.upperBound...].prefix(2)), radix: 16) {
                    self.applyGearSelector(v, raw: r)
                } else {
                    if self.gearSource == nil { self.log("换挡杆位置 221B30 无合理响应，原始：\(r.isEmpty ? "（空/超时）" : r)") }
                    self.noteGearRequestFailed(source: 2)
                }
            }
        case 0:
            send("01A4", timeout: timeout) { [weak self] r in
                guard let self else { return }
                if let b = Self.pidBytes(r, pid: "A4"), b.count >= 2, b[0] & 0x01 != 0 {
                    self.applyGear(b[1] >> 4, source: 0, raw: r)
                } else {
                    if self.gearSource == nil { self.log("挡位 01A4 无合理响应，原始：\(r.isEmpty ? "（空/超时）" : r)") }
                    self.noteGearRequestFailed(source: 0)
                }
            }
        default:
            send("22199A", timeout: timeout) { [weak self] r in
                guard let self else { return }
                let hex = r.uppercased().filter { $0.isHexDigit }
                if let range = hex.range(of: "62199A"),
                   let v = Int(String(hex[range.upperBound...].prefix(2)), radix: 16),
                   (0...10).contains(v) {
                    self.applyGear(v, source: 1, raw: r)
                } else {
                    if self.gearSource == nil { self.log("挡位 22199A 无合理响应，原始：\(r.isEmpty ? "（空/超时）" : r)") }
                    self.noteGearRequestFailed(source: 1)
                }
            }
        }
    }

    private func enqueueProbeELM() {
        if freezeFrameProbePending {
            freezeFrameProbePending = false
            probeFreezeFrameELM()
            return
        }
        guard manualProbeIndex < 4 else { return }
        let pid = ["221999", "22199B", "22199C", "22199D"][manualProbeIndex]
        manualProbeIndex += 1
        send(pid, timeout: 0.5) { [weak self] r in
            self?.applyManualProbe(pid: pid, raw: r)
        }
    }

    /// 清除故障码 Mode 04（UI 已二次确认），清后自动重读确认
    func clearDTCs() {
        if ad20Mode { ad20ClearDTCs(); return }
        guard initDone, elmReady, !clearingDTCs else {
            dtcStatusText = "清除失败：OBD 未就绪"
            log("清故障码被拒：elmReady=\(elmReady)")
            return
        }
        clearingDTCs = true
        dtcStatusText = "清除中…"
        log("发送 Mode04 清除故障码")
        send("04", timeout: 6) { [weak self] r in
            guard let self else { return }
            self.clearingDTCs = false
            let hex = r.uppercased().filter { $0.isHexDigit }
            self.log("Mode04 响应：\(r.isEmpty ? "（空/超时）" : Self.printable(Data(r.utf8)))")
            if hex.contains("44") {
                self.dtcStatusText = "已清除，重新读取确认…"
                let dtcSession = machine.sessionID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.machine.sessionID == dtcSession else { return }
                self.readDTCs()
            }
            } else {
                self.dtcStatusText = r.isEmpty ? "清除失败：无响应/超时" : "清除失败：响应异常"
            }
        }
    }

    /// 诊断链让出：Mode 之间先入队挡位/转速/车速快请求，
    /// 串行队列不变、不并发，核心参数不被整条诊断链长期阻塞。
    private func enqueueFastPollELM() {
        enqueueGearELM()
        send("010C", timeout: PollingTask.engineRPM.timeout) { [weak self] r in
            if let b = Self.pidBytes(r, pid: "0C"), b.count >= 2 {
                self?.rpm = (b[0] * 256 + b[1]) / 4; self?.noteEcuData()
            }
        }
        send("010D", timeout: PollingTask.vehicleSpeed.timeout) { [weak self] r in
            if let b = Self.pidBytes(r, pid: "0D"), let v = b.first {
                self?.speedKmh = v; self?.noteEcuData()
            }
        }
    }

    func readDTCs() {
        if ad20Mode { ad20ReadDTCs(); return }
        guard initDone, elmReady else {
            dtcStatusText = "读取失败：OBD 未就绪（未探测到 ELM 响应）"
            dtcChecked = false
            log("读故障码被拒：elmReady=\(elmReady)")
            return
        }
        dtcStatusText = "读取中…"
        diagAttempt("mode03")
        send("03", timeout: 6) { [weak self] r in
            guard let self else { return }
            self.log("03 存贮码响应：\(r.isEmpty ? "（空/超时）" : Self.printable(Data(r.utf8)))")
            let stored = Self.parseDTCs(r, responseByte: 0x43)
            self.diagResult("mode03", responded: !r.isEmpty, parsed: stored != nil,
                            supported: r.uppercased().contains("7F03") ? false : nil,
                            error: stored == nil ? "Mode03 无响应/解析失败" : nil)
            self.enqueueFastPollELM() // 诊断链让出：先刷转速/车速再读下一 Mode
            self.diagAttempt("mode07")
            // 再读 Mode07 待定码（与存贮码分开保存，展示合并去重）
            self.send("07", timeout: 4) { [weak self] r7 in
                guard let self else { return }
                self.log("07 待定码响应：\(r7.isEmpty ? "（空/超时）" : Self.printable(Data(r7.utf8)))")
                let pending = Self.parseDTCs(r7, responseByte: 0x47)
                self.diagResult("mode07", responded: !r7.isEmpty, parsed: pending != nil,
                                supported: r7.uppercased().contains("7F07") ? false : nil,
                                error: pending == nil ? "Mode07 无响应/解析失败" : nil)
                self.enqueueFastPollELM()
                self.diagAttempt("mode0A")
                // Mode0A 永久码（响应字节 0x4A），与当前/待定区分
                self.send("0A", timeout: 4) { [weak self] rA in
                    guard let self else { return }
                    self.log("0A 永久码响应：\(rA.isEmpty ? "（空/超时）" : Self.printable(Data(rA.utf8)))")
                    let permanent = Self.parseDTCs(rA, responseByte: 0x4A)
                    self.diagResult("mode0A", responded: !rA.isEmpty, parsed: permanent != nil,
                                    supported: rA.uppercased().contains("7F0A") ? false : nil,
                                    error: permanent == nil ? "Mode0A 无响应/解析失败" : nil)
                    self.enqueueFastPollELM()
                    self.diagAttempt("pid01")
                    // Mode01 PID01：MIL/故障码数量/排放就绪
                    self.send("0101", timeout: 4) { [weak self] r1 in
                        guard let self else { return }
                        self.log("0101 诊断状态响应：\(r1.isEmpty ? "（空/超时）" : Self.printable(Data(r1.utf8)))")
                        let parsed01 = Self.pidBytes(r1, pid: "01").flatMap {
                            $0.count >= 4 ? DiagnosticStatus.parse(bytes: $0.map { UInt8($0) }) : nil
                        }
                        self.diagnosticStatus = parsed01 // 失败清旧值，不冒充当前
                        self.diagResult("pid01", responded: !r1.isEmpty, parsed: parsed01 != nil,
                                        error: parsed01 == nil ? "PID01 无响应/解析失败" : nil)
                        self.freezeFrameProbePending = true
                        self.applyDTCResult(stored: stored, pending: pending, permanent: permanent)
                    }
                }
            }
        }
    }

    // MARK: 解析
    /// 从响应里找 41 <PID> 后面的数据字节
    static func pidBytes(_ response: String, pid: String) -> [Int]? {
        let hex = response.uppercased().filter { $0.isHexDigit }
        guard let range = hex.range(of: "41" + pid) else { return nil }
        var rest = String(hex[range.upperBound...])
        var bytes: [Int] = []
        while rest.count >= 2 {
            let pair = String(rest.prefix(2))
            guard let v = Int(pair, radix: 16) else { break }
            bytes.append(v)
            rest = String(rest.dropFirst(2))
            if bytes.count >= 4 { break }
        }
        return bytes.isEmpty ? nil : bytes
    }

    static func parseVoltage(_ response: String) -> Double? {
        let cleaned = response.uppercased().replacingOccurrences(of: "V", with: " ")
        for token in cleaned.split(whereSeparator: { !$0.isNumber && $0 != "." }) {
            if let v = Double(token), v > 5, v < 20 { return v }
        }
        return nil
    }

    // DTC-PARSER-BEGIN
    /// 故障码响应解析。CAN 格式：43/47 <数量> <每码2字节> [00填充到8字节]，
    /// 只取数量个码，填充不显示。例 43 01 22 6D 00 00 00 00 -> ["P226D"]。
    /// 旧版用 (总长-2)/4==数量 判断数量字节，被 00 填充撑破后没跳过数量，
    /// 整体错位一字节读成 P0122/C2D00（老大实车 P226D 被误报，2026-12-19）。
    /// 非 CAN 老协议无数量字节（43 后直接跟码、可能带校验字节），作兜底解析。
    /// 返回 nil = 响应里没有 43/47 或格式不成立（读取失败）；[] = 已确认无码。
    static func parseDTCBytes(_ bytes: [UInt8], responseByte: UInt8) -> [String]? {
        guard let idx = bytes.firstIndex(of: responseByte) else { return nil }
        let body = Array(bytes[(idx + 1)...])
        guard !body.isEmpty else { return nil }
        let count = Int(body[0])
        let rest = Array(body.dropFirst())
        // 数量字节成立：其后至少有 count 个码，且多出来的字节全是 00 填充
        if rest.count >= count * 2, rest.dropFirst(count * 2).allSatisfy({ $0 == 0 }) {
            return dtcCodes(fromPairs: Array(rest.prefix(count * 2)))
        }
        // 无数量字节兜底：body 全部按码对解析，00 00 填充跳过，尾部单字节（校验）忽略
        let codes = dtcCodes(fromPairs: body)
        return codes.isEmpty && body.contains(where: { $0 != 0 }) ? nil : codes
    }

    private static func dtcCodes(fromPairs bytes: [UInt8]) -> [String] {
        var codes: [String] = []
        var i = 0
        while i + 1 < bytes.count {
            let b0 = bytes[i], b1 = bytes[i + 1]
            i += 2
            if b0 == 0 && b1 == 0 { continue }
            let letter = ["P", "C", "B", "U"][Int(b0 >> 6)]
            let code = letter + String(format: "%X%03X", Int((b0 >> 4) & 0x3), (Int(b0 & 0xF) << 8) | Int(b1))
            if !codes.contains(code) { codes.append(code) }
        }
        return codes
    }

    /// ELM 文本响应：按分隔符分段（多 ECU 多段），逐段解析后合并去重。
    /// 只认整段都是偶数位 hex 的段，避免 SEARCHING 等文本里的 A/E 被当 hex。
    static func parseDTCs(_ response: String, responseByte: UInt8 = 0x43) -> [String]? {
        var merged: [String]? = nil
        for segment in response.uppercased().split(whereSeparator: { !$0.isHexDigit }) {
            guard segment.count >= 2, segment.count % 2 == 0 else { continue }
            var bytes: [UInt8] = []
            var ok = true
            var s = segment
            while !s.isEmpty {
                guard let v = UInt8(s.prefix(2), radix: 16) else { ok = false; break }
                bytes.append(v)
                s = s.dropFirst(2)
            }
            guard ok, let codes = parseDTCBytes(bytes, responseByte: responseByte) else { continue }
            if merged == nil { merged = [] }
            for c in codes where !(merged?.contains(c) ?? false) { merged?.append(c) }
        }
        return merged
    }

    /// 存贮码（Mode03）+ 临时码（Mode07）合并：同码只显示一次，
    /// 仅临时有的标「（临时）」，与万车宝官方存贮+临时各一条对应去重。
    static func mergeDTCs(stored: [String], pending: [String]) -> [String] {
        var out: [String] = []
        for c in stored where !out.contains(c) { out.append(c) }
        for c in pending where !out.contains(c) { out.append(c + "（临时）") }
        return out
    }
    // DTC-PARSER-END

    /// 冻结帧探测（ELM）：连接后只探一次 Mode02 PID0C 帧00，
    /// 原始响应记诊断日志；帧结构未真机验证前不解析、不展示数值。
    private func probeFreezeFrameELM() {
        guard !freezeFrameProbeDone else { return }
        freezeFrameProbeDone = true
        diagAttempt("mode02")
        send("020C00", timeout: 0.5) { [weak self] r in
            self?.log("冻结帧探测 020C00 原始响应：\(r.isEmpty ? "（空/超时）" : Self.printable(Data(r.utf8)))（帧结构未验证，不解析）")
            // 只探测：parsed=false、supported 保持未知，不冒充解析成功
            self?.diagResult("mode02", responded: !r.isEmpty, parsed: false,
                             error: "BLOCKED：冻结帧帧结构未真机验证，仅探测记录原始响应")
        }
    }

    /// 当前/待定/永久三类结果分开保存；dtcs 合并展示兼容既有计数口径。
    /// 缺陷 B 修复：任一类读取失败（nil）时该类当前结果清空、checked=false，
    /// 绝不沿用旧结果冒充当前；永久码旧结果只进历史字段并标最后成功时间。
    /// 读取失败绝不伪装成无故障。
    private func applyDTCResult(stored: [String]?, pending: [String]?,
                                permanent: [String]? = nil) {
        defer {
            OpLogStore.log(.dtc, "故障码读取：\(dtcStatusText)\(dtcs.isEmpty ? "" : "（\(dtcs.joined(separator: "、"))）")",
                           result: dtcChecked ? "成功" : "失败")
        }
        // 永久码：成功（有码/无码）才更新当前结果；失败清空当前、旧值转历史
        if let permanent {
            permanentDTCs = permanent
            permanentDTCChecked = true
            permanentDTCHistory = permanent
            permanentDTCLastSuccessAt = Date()
        } else {
            permanentDTCs = []
            permanentDTCChecked = false
        }
        // 展示只取本次成功结果；失败时 permanent=nil，展示为空（不取旧值）
        let permanentDisplay = (permanent ?? [])
            .filter { !(stored ?? []).contains($0) && !(pending ?? []).contains($0) }
            .map { $0 + "（永久）" }
        // 待定码：成功才 checked；失败清空不沿用
        if let pending {
            pendingDTCs = pending
            pendingDTCChecked = true
        } else {
            pendingDTCs = []
            pendingDTCChecked = false
        }
        if let stored {
            storedDTCs = stored
            dtcs = Self.mergeDTCs(stored: stored, pending: pending ?? []) + permanentDisplay
            dtcChecked = true
            if dtcs.isEmpty {
                dtcStatusText = (pending == nil || permanent == nil)
                    ? "当前码无故障（待定/永久读取失败，未确认）" : "无故障码（已确认）"
            } else {
                dtcStatusText = "共 \(dtcs.count) 个故障码"
            }
        } else {
            storedDTCs = []
            dtcs = Self.mergeDTCs(stored: [], pending: pending ?? []) + permanentDisplay
            dtcChecked = false
            dtcStatusText = dtcs.isEmpty ? "读取失败：无响应/超时"
                                         : "存贮码读取失败，已读到 \(dtcs.count) 个（待定/永久）"
        }
    }
}

// MARK: - CBCentralManagerDelegate / CBPeripheralDelegate

extension OBDManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothReady = central.state == .poweredOn
        switch central.state {
        case .poweredOn:
            tryAutoConnect()
        case .poweredOff:
            teardownForBluetoothUnavailable(status: "蓝牙已关闭")
        case .unauthorized:
            teardownForBluetoothUnavailable(status: "蓝牙权限未允许，去设置 → APEX 打开蓝牙")
        case .unsupported:
            teardownForBluetoothUnavailable(status: "此设备不支持蓝牙低功耗")
        case .resetting:
            teardownForBluetoothUnavailable(status: "蓝牙正在重置…")
        case .unknown:
            teardownForBluetoothUnavailable(status: "蓝牙状态未知，等待系统就绪…")
        @unknown default:
            teardownForBluetoothUnavailable(status: "蓝牙状态异常")
        }
    }

    /// 蓝牙不可用：停扫描/轮询/队列/重连，Session 失效；已保存设备不删，
    /// poweredOn 后可重新连接，旧任务 generation 已失效不会自动恢复。
    private func teardownForBluetoothUnavailable(status: String) {
        scanning = false
        scanTimeoutWork?.cancel(); scanTimeoutWork = nil
        central.stopScan()
        pollTimer?.invalidate(); pollTimer = nil
        cancelReconnectWork()
        connectTimeoutWork?.cancel(); connectTimeoutWork = nil
        pendingAutoConnect = false
        cancelQueuedCommands()
        initDone = false; elmReady = false; probing = false
        notifySessionID = nil
        machine.invalidateForBluetoothUnavailable(); syncMachine()
        connectedName = nil
        statusText = status
    }

    /// 状态恢复：App 被系统杀掉后由蓝牙事件唤醒时，恢复之前的连接
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let p = restored.first else { return }
        peripheral = p
        p.delegate = self
        if p.state == .connected {
            _ = machine.restoreConnected(peripheralID: p.identifier); syncMachine()
            connectedName = p.name ?? savedDeviceName ?? "OBD"
            statusText = "蓝牙已连接"; log("蓝牙连接时间 \(Date())")
            transitionSession(to: .discoveringServices, peripheral: p)
            p.discoverServices(nil)
            notifyConnectionChange(true)
        } else if !manualDisconnect, savedDeviceID != nil {
            pendingAutoConnect = false
            tryAutoConnect()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name
            ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? ""
        guard !name.isEmpty, scanning, machine.sessionID == nil else { return }
        discovered[peripheral.identifier] = peripheral
        let device = OBDDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
        if let idx = devices.firstIndex(where: { $0.id == device.id }) {
            devices[idx] = device
        } else {
            devices.append(device)
        }
        devices.sort { ($0.likelyOBD ? 0 : 1, -$0.rssi) < ($1.likelyOBD ? 0 : 1, -$1.rssi) }
        if autoScan, savedDeviceID == nil, connectedName == nil, device.likelyOBD {
            autoScan = false
            log("自动扫描发现疑似 OBD \(device.name)，自动连接")
            connect(device)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isCurrent(peripheral) else {
            log("忽略旧设备连接回调：\(peripheral.name ?? peripheral.identifier.uuidString)")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        connectTimeoutWork?.cancel(); connectTimeoutWork = nil
        reconnectWork?.cancel(); reconnectWork = nil
        pendingAutoConnect = false
        autoReconnectAttempts = 0
        machine.resetReconnect()
        transitionSession(to: .bleConnected, peripheral: peripheral)
        connectedName = peripheral.name ?? savedDeviceName ?? "OBD"
        // 记住设备，以后上车自动连接
        savedDeviceID = peripheral.identifier
        savedDeviceName = connectedName
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.savedDeviceIDKey)
        UserDefaults.standard.set(connectedName, forKey: Self.savedDeviceNameKey)
        statusText = "蓝牙已连接"; log("蓝牙连接时间 \(Date())")
        allChars = []; gattSummary = []
        elmReady = false; initDone = false; probing = false
        ad20Mode = false; ad20DeviceInfoOK = false; ad20ProtocolIndex = -1; ad20Seq = 0
        ad20RxState = 0; ad20RxEscape = false
        fuelPercent = nil; rpm = nil; speedKmh = nil; coolantC = nil; voltage = nil
        paramSampleAt = [:]
        lastEcuDataAt = nil; ecuAsleep = false; pollFailCycles = 0
        oilTempC = nil; oilTempSupported = nil; transTempC = nil; transTempSupported = nil
        oilTempFailCount = 0; transTempFailCount = 0; transTempVariant = 0; clearingDTCs = false
        gearValue = nil; gearSelectorValue = nil; gearSampleAt = nil; gearSelectorSampleAt = nil
        gearSource = nil; gearProbeCursor = 0; gearFailRounds = 0; gearKnownFailCount = 0
        nextGearProbeAt = Date.distantPast
        gearSourceText = "未探到挡位 PID"
        manualMode = nil; manualProbeIndex = 0; bitmapProbeIndex = 0
        pollingScheduler.reset(); pollingStartedAt = nil; freezeFrameProbePending = false
        boostBar = nil; boostSupported = nil; manifoldKPa = nil; baroKPa = nil
        baroSupported = nil; boostFailCount = 0; baroFailCount = 0
        boostBitmapLogged = false; boostDidSupported = nil; boostDidFailCount = 0; boostDidSkipRounds = 0; boostDidVariant = 0
        intakeTempC = nil; intakeTempSupported = nil; intakeTempFailCount = 0
        throttlePercent = nil; throttleSupported = nil; throttleFailCount = 0
        engineLoadPercent = nil; engineLoadSupported = nil; engineLoadFailCount = 0
        pedalDPercent = nil; pedalDSupported = nil; pedalDFailCount = 0
        pedalEPercent = nil; pedalESupported = nil; pedalEFailCount = 0
        ambientTempC = nil; ambientTempSupported = nil; ambientTempFailCount = 0
        intakePressureKPa = nil; intakePressureSupported = nil; intakePressureProbeDone = false
        freezeFrameProbeDone = false
        fuelRateLph = nil; fuelRateSource = nil
        fuelFlowSupported = nil; mafSupported = nil
        fuelFlowFailCount = 0; mafFailCount = 0; fuelProbeUseMAF = false
        lastFuelRate = nil; lastFuelRateAt = nil
        dtcs = []; dtcChecked = false; dtcStatusText = "未读取"
        storedDTCs = []; pendingDTCs = []; permanentDTCs = []; permanentDTCChecked = false
        pendingDTCChecked = false; permanentDTCHistory = []; permanentDTCLastSuccessAt = nil
        diagnosticModes = [:]
        diagnosticStatus = nil
        cancelQueuedCommands()
        log("蓝牙连接成功 \(Date())，已清旧缓冲区/请求队列，开始发现服务")
        OpLogStore.log(.obd, "OBD 已连接 \(connectedName ?? "?")，开始探测")
        transitionSession(to: .discoveringServices, peripheral: peripheral)
        peripheral.discoverServices(nil)
        notifyConnectionChange(true)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard isCurrent(peripheral) else { log("忽略旧设备连接失败回调"); return }
        connectTimeoutWork?.cancel(); connectTimeoutWork = nil
        cancelQueuedCommands()
        connectedName = nil
        pendingAutoConnect = false
        machine.disconnect(manual: manualDisconnect, willReconnect: !manualDisconnect && savedDeviceID != nil)
        syncMachine()
        if !manualDisconnect, savedDeviceID != nil {
            statusText = "重新连接中"
            scheduleAutoReconnect()
        } else {
            machine.fail(); syncMachine()
            statusText = "连接失败：\(error?.localizedDescription ?? "未知错误")"
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // 同设备快速重连：旧 Session 迟到断开只消费一次，不清新 Session（R2.3）
        if machine.consumeStaleDisconnect(peripheralID: peripheral.identifier) {
            log("忽略旧 Session 迟到断开回调")
            return
        }
        guard isCurrent(peripheral) else { log("忽略旧设备断开回调"); return }
        notifyConnectionChange(false)
        // 断开时记录结束油量快照
        if let pct = fuelPercent, snapshotTakenOnConnect {
            OBDSnapshotStore.shared.add(fuelPercent: pct,
                                        odometerKm: odometerProvider(), source: "断开")
        }
        // 断开时给累计耗油收尾样本（行程结束匹配用），清积分状态防跨连接误积
        if let src = fuelRateSource {
            OBDFuelUseStore.shared.record(source: src, force: true)
        }
        lastFuelRate = nil; lastFuelRateAt = nil; fuelRateLph = nil
        if sessionActive { sessionEndedAt = Date() }
        sessionActive = false; lastSessionSpeedAt = nil; lastSessionSpeedKmh = nil
        pollTimer?.invalidate()
        pollTimer = nil
        initDone = false; recoveryAttempts = 0; firstRpmAt = nil
        elmReady = false
        probing = false
        clearingDTCs = false
        cancelQueuedCommands()
        machine.disconnect(manual: manualDisconnect,
                           willReconnect: !manualDisconnect && savedDeviceID != nil)
        syncMachine()
        log("已断开\(error.map { "：\($0.localizedDescription)" } ?? "")")
        OpLogStore.log(.obd, "OBD 已断开\(error.map { "：\($0.localizedDescription)" } ?? "")")
        snapshotTakenOnConnect = false
        lastPeriodicSnapshotAt = nil
        connectedName = nil
        writeChar = nil; notifyChar = nil
        writeCharOwnerID = nil; notifyCharOwnerID = nil; ad20WriteCharOwnerID = nil
        ad20Mode = false
        ad20RxState = 0; ad20RxEscape = false
        pendingAutoConnect = false
        if savedDeviceID == nil {
            statusText = manualDisconnect ? "已忘记设备，不再自动连接" : "已断开"
        } else if manualDisconnect {
            statusText = "已手动断开，本次不再自动连接（重启 App 或恢复自动连接后恢复）"
        } else if savedDeviceID != nil {
            // 熄火断电等非手动断开：重新挂 pending connect，下次上车通电自动重连
            statusText = "重新连接中"
            scheduleAutoReconnect()
        } else {
            statusText = "已断开"
        }
    }
}

extension OBDManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(peripheral) else { log("忽略旧设备服务发现回调"); return }
        if let error { log("发现服务失败：\(error.localizedDescription)") }
        guard let services = peripheral.services, !services.isEmpty else {
            machine.fail(); syncMachine()
            statusText = "连接失败：没找到蓝牙服务，这个 OBD 可能不是 BLE 版"
            log("无服务")
            return
        }
        pendingServiceCount = services.count
        allChars = []
        gattSummary = ["设备：\(connectedName ?? peripheral.name ?? "?")"]
        for svc in services {
            gattSummary.append("服务 \(svc.uuid.uuidString)")
            log("服务 \(svc.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard isCurrent(peripheral) else { log("忽略旧设备特征发现回调"); return }
        if let error { log("服务 \(service.uuid.uuidString) 发现特征失败：\(error.localizedDescription)") }
        for c in service.characteristics ?? [] {
            allChars.append((service.uuid, c))
            let line = "  特征 \(c.uuid.uuidString) [\(Self.propsText(c))]（服务 \(service.uuid.uuidString)）"
            gattSummary.append(line)
            log(line)
            // 非标准服务的通知特征全部订阅，私有协议的自发帧也能进日志
            if !isStandardService(service.uuid),
               c.properties.contains(.notify) || c.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: c)
            }
        }
        pendingServiceCount -= 1
        if pendingServiceCount <= 0, isBLEConnected, !initDone, machine.probeToken == nil {
            transitionSession(to: .subscribingNotifications, peripheral: peripheral)
            log("服务发现完成 \(Date())：共 \(allChars.count) 个特征")
            if isAD20Device() {
                log("识别为 AD20 设备，优先走私有协议（写 6E400004 / 通知 6E400003）")
                startAD20()
            } else {
                startProbe()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrent(peripheral) else { return }
        log("通知订阅 \(characteristic.uuid.uuidString) isNotifying=\(characteristic.isNotifying)\(error.map { " 错误：\($0.localizedDescription)" } ?? "")")
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrent(peripheral) else { return }
        if let error {
            log("写入失败 \(characteristic.uuid.uuidString)：\(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrent(peripheral) else { return }
        // 通知来源校验：只接受当前预期数据通道，未知特征不进解析器
        let expectedUUID = ad20Mode
            ? "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"
            : notifyChar?.uuid.uuidString.uppercased()
        guard let capturedNotifySession = notifySessionID,
              machine.canAcceptNotification(
                peripheralID: peripheral.identifier, sessionID: capturedNotifySession,
                characteristicMatchesExpected: expectedUUID != nil
                    && characteristic === notifyChar
                    && characteristic.uuid.uuidString.uppercased() == expectedUUID) else {
            log("忽略非预期通知特征：\(characteristic.uuid.uuidString)")
            return
        }
        if let error {
            log("RX 错误 \(characteristic.uuid.uuidString)：\(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }
        log("RX ← \(characteristic.uuid.uuidString) \(data.count)字节 hex: \(Self.hex(data)) 文本: \(Self.printable(data))")
        if ad20Mode {
            for b in data { ad20FeedByte(b) }
            return
        }
        buffer += String(decoding: data, as: UTF8.self)
        let up = buffer.uppercased()
        if buffer.contains(">")
            || up.contains("NO DATA") || up.contains("ERROR") || up.contains("UNABLE TO CONNECT")
            || (probing && up.contains("ELM")) {
            finishCurrent()
        }
    }
}

// MARK: - AD20 私有协议驱动（朗仁/万车宝 AD20，逆向自官方 App libobdcore）
//
// 帧格式（发送）：AA | 转义(seq | len-1 | payload | checksum)
//   checksum = seq ^ (len-1) ^ payload 逐字节异或；转义 AA→AB 02、AB→AB 01
// 帧格式（接收）：55 | 转义(seq | len-1 | payload | checksum)
//   转义 55→56 02、56→56 01；校验同上
// 写特征 6E400004，通知 6E400003，无鉴权。
// 命令：6002 读设备信息（60 02 01 param）、6001 批量配置（60 01 count + TLV项）、
//       6009 ECU 请求（60 09 len 打包帧；6004 是另一条路径，官方数据流不用它）、
//       600A ECU 响应（60 0A xx + 打包帧）、600B ACK（60 0B 命令2字节 尾字节：01=成功 00=失败/拒绝）
// TLV 项 = tag + 值（无长度字节，值长由 tag 决定）：
//   tag01 协议类型(byte,CAN=0) tag02 波特率实际值(int32 BE,500k=500000，不是码4)
//   tag03/04/05/06 period(u16 BE) tag07 bool tag0E byte tag10 byte tag11 byte
//   tag12 CAN过滤(int32 BE ×2: id, ~mask&0x7FF) tag13 bool
// enterSystem(CAN,std,500k,07df/07e0/07f0,period:0/2/200/80/1000) 的 6001 项序列：
//   0E=0, 13=0, 02=500000, 10=2, 11=2, 12=[07E0,000F], 01=0, 06=0, 05=2, 04=200, 03=80, 07=0
// ECU 请求走 6009，data 是打包帧（官方 CCanLink::pack）：
//   std: [08][07][DF][ISO-TP长度][OBD字节][00补齐到8字节数据]
//   ext: [88][18][DB][33][F1][ISO-TP长度][OBD字节][00补齐]
// getEcuList 先发 01 00 探针，成功后设周期请求（tag08/09/0B/0A，01 00 每800ms）+ tag07=1 使能。
// 自动探测顺序（官方 ObdImplment.enterSystem）：CAN11 500K→CAN29 500K→CAN11 250K→
//   CAN29 250K→VPW→PWM→KWP fast→KWP addr→ISO，一种无 ECU 响应自动换下一种。

extension OBDManager {

    func ad20Chars() -> (write: CBCharacteristic, notify: CBCharacteristic)? {
        let w = allChars.first { $0.char.uuid.uuidString.uppercased() == "6E400004-B5A3-F393-E0A9-E50E24DCCA9E" }?.char
        let n = allChars.first { $0.char.uuid.uuidString.uppercased() == "6E400003-B5A3-F393-E0A9-E50E24DCCA9E" }?.char
        guard let w, let n else { return nil }
        return (w, n)
    }

    func isAD20Device() -> Bool {
        let name = (connectedName ?? "").uppercased()
        return (name.contains("AD20") || name.contains("ADVANCER")) && ad20Chars() != nil
    }

    // MARK: 帧编解码

    private func ad20Frame(payload: [UInt8]) -> Data {
        let seq = ad20Seq
        ad20Seq &+= 1
        let lenByte = UInt8(truncatingIfNeeded: payload.count - 1)
        var checksum = seq ^ lenByte
        for b in payload { checksum ^= b }
        var out: [UInt8] = [0xAA]
        for b in [seq, lenByte] + payload + [checksum] {
            if b == 0xAA { out += [0xAB, 0x02] }
            else if b == 0xAB { out += [0xAB, 0x01] }
            else { out.append(b) }
        }
        return Data(out)
    }

    /// 接收字节流状态机：55 起始，转义 56 02→55、56 01→56，校验通过才交付 payload
    func ad20FeedByte(_ raw: UInt8) {
        if ad20RxState == 0 {
            if raw == 0x55 { ad20RxState = 1; ad20RxEscape = false }
            return
        }
        var b = raw
        if ad20RxEscape {
            ad20RxEscape = false
            if raw == 0x02 { b = 0x55 }
            else if raw == 0x01 { b = 0x56 }
            else {
                log("AD20 接收转义异常：56 后跟 \(String(format: "%02X", raw))，丢弃该帧")
                ad20RxState = 0
                return
            }
        } else if raw == 0x56 {
            ad20RxEscape = true
            return
        }
        switch ad20RxState {
        case 1:
            ad20RxSeq = b; ad20RxState = 2
        case 2:
            ad20RxLen = Int(b) + 1; ad20RxPayload = []; ad20RxState = 3
        case 3:
            ad20RxPayload.append(b)
            if ad20RxPayload.count >= ad20RxLen { ad20RxState = 4 }
        case 4:
            ad20RxState = 0
            var checksum = ad20RxSeq ^ UInt8(truncatingIfNeeded: ad20RxLen - 1)
            for x in ad20RxPayload { checksum ^= x }
            if checksum == b {
                ad20HandlePayload(ad20RxPayload, seq: ad20RxSeq)
            } else {
                log("AD20 接收帧校验失败 seq=\(ad20RxSeq) payload=\(Self.hex(Data(ad20RxPayload))) 期望校验 \(String(format: "%02X", checksum)) 实际 \(String(format: "%02X", b))")
            }
        default:
            ad20RxState = 0
        }
    }

    private func ad20HandlePayload(_ payload: [UInt8], seq: UInt8) {
        log("AD20 RX帧 seq=\(seq) payload: \(Self.hex(Data(payload)))")
        if payload.count >= 5, payload[0] == 0x60, payload[1] == 0x0B {
            log("AD20 ACK 命令 \(String(format: "%02X%02X", payload[2], payload[3])) 尾字节 \(String(format: "%02X", payload[4]))（01=成功 00=失败/拒绝）")
        }
        lastDataAt = Date()
        if let cur = ad20Current, cur.sessionID == machine.sessionID, cur.match(payload) {
            _ = machine.markDataReceived(valid: false); syncMachine()
            ad20TimeoutWork?.cancel()
            ad20Current = nil
            cur.done(payload)
            ad20Pump()
        } else {
            log("AD20 未匹配帧（无等待中的请求或命令不符）：\(Self.hex(Data(payload)))")
        }
    }

    // MARK: 请求队列（串行，一发一等）

    private func ad20Send(payload: [UInt8], timeout: Double,
                          match: @escaping ([UInt8]) -> Bool,
                          done: @escaping ([UInt8]?) -> Void) {
        guard let sid = machine.sessionID, let pid = machine.peripheralID,
              machine.canWrite(peripheralID: pid, sessionID: sid,
                               characteristicBelongsToPeripheral: ad20WriteCharOwnerID == pid) else {
            log("AD20 发送被拒（Session/状态不允许）")
            done(nil)
            return
        }
        diagStats.noteEnqueue(length: ad20Queue.count + 1)
        ad20Queue.append((payload, timeout, sid, match, { [weak self] r in
            guard self?.machine.sessionID == sid else { return }
            done(r)
        }))
        ad20Pump()
    }

    private func ad20Pump() {
        guard ad20Current == nil, !ad20Queue.isEmpty else { return }
        let next = ad20Queue[0]
        guard let p = peripheral, let wc = ad20WriteChar, p.state == .connected,
              machine.canWrite(peripheralID: p.identifier, sessionID: next.sessionID,
                               characteristicBelongsToPeripheral: ad20WriteCharOwnerID == p.identifier) else {
            ad20Queue.removeFirst()
            log("丢弃失效 Session 的 AD20 排队指令")
            next.done(nil)
            ad20Pump()
            return
        }
        ad20Queue.removeFirst()
        diagStats.noteDequeue(length: ad20Queue.count)
        ad20Current = next
        let frame = ad20Frame(payload: next.payload)
        log("AD20 TX帧 payload: \(Self.hex(Data(next.payload))) 帧: \(Self.hex(frame))")
        // 20 字节分片，无响应写
        var offset = 0
        while offset < frame.count {
            let end = min(offset + 20, frame.count)
            p.writeValue(frame.subdata(in: offset..<end), for: wc, type: .withoutResponse)
            offset = end
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let cur = self.ad20Current, cur.sessionID == next.sessionID else { return }
            self.diagStats.noteQueueTimeout()
            self.log("AD20 请求超时（\(cur.timeout)s）：\(Self.hex(Data(cur.payload)))")
            self.ad20Current = nil
            cur.done(nil)
            self.ad20Pump()
        }
        ad20TimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + next.timeout, execute: work)
    }

    private static func cmdMatch(_ cmd: UInt16) -> ([UInt8]) -> Bool {
        { $0.count >= 2 && $0[0] == UInt8(cmd >> 8) && $0[1] == UInt8(cmd & 0xFF) }
    }
    private static func ackMatch(_ cmd: UInt16) -> ([UInt8]) -> Bool {
        { $0.count >= 5 && $0[0] == 0x60 && $0[1] == 0x0B
            && $0[2] == UInt8(cmd >> 8) && $0[3] == UInt8(cmd & 0xFF) && $0[4] == 0x01 }
    }

    // MARK: 设备信息 / 配置 / ECU 请求

    func ad20ReadInfo(param: UInt8, done: @escaping ([UInt8]?) -> Void) {
        ad20Send(payload: [0x60, 0x02, 0x01, param], timeout: 2.5,
                 match: { $0.count >= 3 && $0[0] == 0x60 && $0[1] == 0x02 && $0[2] == 0x01
                     && ($0.count < 4 || $0[3] == param) },
                 done: { resp in done(resp.map { $0.count >= 4 ? Array($0.dropFirst(4)) : [] }) })
    }

    // MARK: 协议定义与自动探测（官方 enterSystem 顺序）

    struct AD20Protocol {
        let name: String
        let kind: Kind
        let bps: Int          // tag02 实际波特率，0=不发 tag02
        let period: [Int]     // tag06/05/04/03
        let preDelay: Double  // 官方 KWP addr 前睡1s、ISO 前睡4s
        enum Kind { case canStd, canExt, vpw, pwm, kwpFast, kwpAddr, iso }
    }

    static let ad20Protocols: [AD20Protocol] = [
        .init(name: "CAN11 500K", kind: .canStd, bps: 500000, period: [0, 2, 200, 80], preDelay: 0),
        .init(name: "CAN29 500K", kind: .canExt, bps: 500000, period: [0, 2, 200, 80], preDelay: 0),
        .init(name: "CAN11 250K", kind: .canStd, bps: 250000, period: [0, 2, 200, 80], preDelay: 0),
        .init(name: "CAN29 250K", kind: .canExt, bps: 250000, period: [0, 2, 200, 80], preDelay: 0),
        .init(name: "VPW", kind: .vpw, bps: 0, period: [0, 55, 200, 80], preDelay: 0),
        .init(name: "PWM", kind: .pwm, bps: 0, period: [0, 55, 200, 80], preDelay: 0),
        .init(name: "KWP fast", kind: .kwpFast, bps: 10400, period: [0, 5, 200, 200], preDelay: 0),
        .init(name: "KWP addr", kind: .kwpAddr, bps: 10400, period: [0, 5, 200, 200], preDelay: 1),
        .init(name: "ISO", kind: .iso, bps: 0, period: [0, 55, 200, 200], preDelay: 4),
    ]
    private func ad20ConfigItems(_ proto: AD20Protocol) -> [[UInt8]] {
        func u16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func i32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        var items: [[UInt8]] = []
        switch proto.kind {
        case .canStd, .canExt:
            let ext = proto.kind == .canExt
            items.append([0x0E, 0x00])
            items.append([0x13, 0x00])
            items.append([0x02] + i32(proto.bps))
            items.append([0x10, ext ? 3 : 2])
            items.append([0x11, 0x02])
            if ext {
                items.append([0x12] + i32(0x18DAF100) + i32(~0x1FFFFF00 & 0x1FFFFFFF))
            } else {
                items.append([0x12] + i32(0x07E0) + i32(~0x07F0 & 0x7FF))
            }
            items.append([0x01, 0x00])
        case .kwpFast, .kwpAddr:
            items.append([0x02] + i32(proto.bps))
            items.append([0x0E, 0x00])
            items.append([0x01, proto.kind == .kwpFast ? 2 : 3])
        case .vpw, .pwm:
            items.append([0x0D, 0x00])
            items.append([0x0E, 0x02])
            items.append([0x0F, proto.kind == .vpw ? 0x48 : 0x41, 0x6B])
            items.append([0x01, proto.kind == .vpw ? 5 : 4])
        case .iso:
            items.append([0x0E, 0x00])
            items.append([0x01, 0x01])
        }
        items.append([0x06] + u16(proto.period[0]))
        items.append([0x05] + u16(proto.period[1]))
        items.append([0x04] + u16(proto.period[2]))
        items.append([0x03] + u16(proto.period[3]))
        items.append([0x07, 0x00])
        return items
    }

    private func ad20Config(_ proto: AD20Protocol, done: @escaping (Bool) -> Void) {
        let items = ad20ConfigItems(proto)
        let payload: [UInt8] = [0x60, 0x01, UInt8(items.count)] + items.flatMap { $0 }
        log("AD20 6001 配置 \(proto.name) 共 \(items.count) 项")
        ad20Send(payload: payload, timeout: 3, match: Self.ackMatch(0x6001)) { [weak self] resp in
            self?.log(resp != nil ? "AD20 6001 配置 ACK 成功（\(proto.name)）" : "AD20 6001 配置无成功 ACK（\(proto.name)，仍试 ECU 探针）")
            done(resp != nil)
        }
    }

    /// 官方 pack：把裸 OBD 字节打包成总线帧
    private func ad20Pack(_ proto: AD20Protocol, body: [UInt8], target: UInt8? = nil) -> [UInt8] {
        switch proto.kind {
        case .canStd:
            var frame: [UInt8] = [0x08, 0x07, target ?? 0xDF, UInt8(body.count)] + body
            while frame.count < 11 { frame.append(0x00) }
            return frame
        case .canExt:
            var frame: [UInt8] = target.map { [0x88, 0x18, 0xDA, $0, 0xF1, UInt8(body.count)] + body }
                ?? [0x88, 0x18, 0xDB, 0x33, 0xF1, UInt8(body.count)] + body
            while frame.count < 13 { frame.append(0x00) }
            return frame
        case .kwpFast, .kwpAddr:
            var frame: [UInt8] = [UInt8(0xC0 + body.count), 0x33, 0xF1] + body
            frame.append(frame.reduce(0, &+))
            return frame
        case .vpw, .iso:
            var frame: [UInt8] = [0x68, 0x6A, 0xF1] + body
            frame.append(frame.reduce(0, &+))
            return frame
        case .pwm:
            var frame: [UInt8] = [0x61, 0x6A, 0xF1] + body
            frame.append(frame.reduce(0, &+))
            return frame
        }
    }

    /// 发 ECU 请求（6009 + 打包帧），等含期望响应字节的 600A；ACK 尾字节00快速失败
    private func ad20EcuRequest(proto: AD20Protocol, mode: UInt8, pid: UInt8?,
                                timeout: Double = 2.5, done: @escaping ([UInt8]?) -> Void) {
        let body: [UInt8] = pid.map { [mode, $0] } ?? [mode]
        let expect: [UInt8] = pid.map { [mode + 0x40, $0] } ?? [mode + 0x40]
        ad20EcuRaw(proto: proto, body: body, expect: expect, target: nil, timeout: timeout, done: done)
    }

    /// 任意 body 的 ECU 请求；target=物理地址末字节（CAN29: DAxx 的 xx，CAN11: 07xx 的 xx），nil=功能广播
    private func ad20EcuRaw(proto: AD20Protocol, body: [UInt8], expect: [UInt8], target: UInt8?,
                            timeout: Double = 2.5, done: @escaping ([UInt8]?) -> Void) {
        let frame = ad20Pack(proto, body: body, target: target)
        let payload: [UInt8] = [0x60, 0x09, UInt8(frame.count)] + frame
        ad20Send(payload: payload, timeout: timeout, match: { resp in
            if resp.count >= 5, resp[0] == 0x60, resp[1] == 0x0B,
               resp[2] == 0x60, resp[3] == 0x09, resp[4] == 0x00 { return true }
            guard resp.count >= 3, resp[0] == 0x60, resp[1] == 0x0A else { return false }
            let data = Array(resp.dropFirst(3))
            guard data.count >= expect.count else { return false }
            for i in 0...(data.count - expect.count) where Array(data[i..<(i + expect.count)]) == expect {
                return true
            }
            return false
        }) { [weak self] resp in
            guard let resp, resp.count >= 3, resp[1] == 0x0A else {
                if resp != nil { self?.log("AD20 6009 被设备拒绝（ACK尾字节00）") }
                done(nil)
                return
            }
            done(Array(resp.dropFirst(3)))
        }
    }

    /// 在响应帧里找 41 <PID> 后的数据字节
    private static func ad20PidBytes(_ frame: [UInt8], pid: UInt8) -> [UInt8]? {
        guard frame.count >= 3 else { return nil }
        for i in 0...(frame.count - 2) where frame[i] == 0x41 && frame[i + 1] == pid {
            let rest = Array(frame[(i + 2)...])
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    /// 官方 getEcuList 成功后：周期请求 01 00 每800ms + 使能（保活）
    private func ad20EnablePeriod(_ proto: AD20Protocol) {
        func u16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        let packed = ad20Pack(proto, body: [0x01, 0x00])
        let items: [[UInt8]] = [
            [0x08, UInt8(packed.count)],
            [0x09] + packed,
            [0x0B] + u16(0xFFFF),
            [0x0A] + u16(800),
        ]
        let payload: [UInt8] = [0x60, 0x01, UInt8(items.count)] + items.flatMap { $0 }
        ad20Send(payload: payload, timeout: 3, match: Self.ackMatch(0x6001)) { [weak self] resp in
            self?.log(resp != nil ? "AD20 周期请求配置 ACK 成功" : "AD20 周期请求配置无 ACK（继续轮询）")
            guard let self else { return }
            let enable: [UInt8] = [0x60, 0x01, 0x01, 0x07, 0x01]
            self.ad20Send(payload: enable, timeout: 3, match: Self.ackMatch(0x6001)) { [weak self] resp2 in
                self?.log(resp2 != nil ? "AD20 周期请求已使能（tag07=1）" : "AD20 周期请求使能无 ACK（继续轮询）")
            }
        }
    }

    // MARK: 启动流程：6002 验通道 → 协议自动探测 → 轮询

    func startAD20() {
        guard let chars = ad20Chars() else {
            log("AD20 启动失败：缺写0004/通知0003特征")
            if machine.registerProtocolSwitch() { startProbe() }
            else { machine.fail(); syncMachine(); statusText = "连接失败：协议探测次数已达上限" }
            return
        }
        guard let sid = machine.sessionID, let token = machine.beginProbe(sessionID: sid) else {
            log("AD20 探测未启动：无 Session 或已有探测任务")
            return
        }
        transitionSession(to: .initializingOBD)
        ad20Mode = true
        ad20WriteChar = chars.write
        writeChar = chars.write
        notifyChar = chars.notify
        ad20WriteCharOwnerID = peripheral?.identifier
        writeCharOwnerID = peripheral?.identifier
        notifyCharOwnerID = peripheral?.identifier
        notifySessionID = machine.sessionID
        peripheral?.setNotifyValue(true, for: chars.notify)
        ad20Seq = 0
        ad20RxState = 0; ad20RxEscape = false
        ad20ProtocolIndex = -1
        statusText = "正在初始化"
        log("AD20 驱动启动：写 \(chars.write.uuid.uuidString) 通知 \(chars.notify.uuid.uuidString)")
        let params: [UInt8] = [0x82, 0x81, 0x83, 0x84, 0x85, 0x86]
        var answered = 0
        func readNext(_ i: Int) {
            guard i < params.count else {
                guard machine.sessionID == sid, machine.isProbeCurrent(token, sessionID: sid) else { return }
                ad20DeviceInfoOK = answered > 0
                if answered == 0 {
                    log("AD20 6002 全部无响应，通道未通，回退 ELM 探测")
                    ad20Mode = false
                    machine.endProbe(token: token)
                    if machine.registerProtocolSwitch() {
                        statusText = "正在初始化"
                        startProbe()
                    } else {
                        machine.fail(); syncMachine()
                        statusText = "连接失败：协议探测次数已达上限"
                    }
                    return
                }
                log("AD20 设备信息读到 \(answered)/\(params.count) 项，开始协议自动探测")
                statusText = "AD20 通道已通，自动探测 ECU 协议…"
                ad20ProbeProtocol(0)
                return
            }
            let param = params[i]
            ad20ReadInfo(param: param) { [weak self] data in
                guard let self, self.machine.sessionID == sid,
                      self.machine.isProbeCurrent(token, sessionID: sid) else { return }
                if let data {
                    answered += 1
                    let ascii = String(decoding: data, as: UTF8.self)
                        .filter { $0.isASCII && !$0.isNewline }
                    self.log("AD20 6002 参数 \(String(format: "0x%02X", param))：\(Self.hex(Data(data))) 文本: \(ascii)")
                } else {
                    self.log("AD20 6002 参数 \(String(format: "0x%02X", param))：无响应")
                }
                readNext(i + 1)
            }
        }
        readNext(0)
    }

    private func ad20ProbeProtocol(_ index: Int) {
        guard index < Self.ad20Protocols.count else {
            elmReady = false
            initDone = false
            ad20ProtocolIndex = -1
            recoveryAttempts += 1
            if let t = machine.probeToken { machine.endProbe(token: t) }
            guard recoveryAttempts <= 3, let sid = machine.sessionID else {
                machine.fail(); syncMachine()
                statusText = "连接失败：ECU 无响应，探测次数已达上限（请断开后重新连接）"
                log("AD20 全部协议无 ECU 响应且恢复次数达上限，停止重试")
                return
            }
            let delay = min(5 * Double(recoveryAttempts), 30)
            statusText = "正在初始化"
            log("AD20 全部协议无 ECU 响应，自动恢复第\(recoveryAttempts)次，\(Int(delay))秒后重试")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.machine.sessionID == sid, self.isBLEConnected,
                      !self.initDone, self.machine.probeToken == nil,
                      let token = self.machine.beginProbe(sessionID: sid) else { return }
                _ = token
                self.transitionSession(to: .initializingOBD)
                self.ad20ProbeProtocol(0)
            }
            return
        }
        let proto = Self.ad20Protocols[index]
        let probeSession = machine.sessionID
        let begin = { [weak self] in
            guard let self, self.machine.sessionID == probeSession else { return }
            self.log("AD20 协议探测 \(index + 1)/\(Self.ad20Protocols.count)：\(proto.name)")
            self.statusText = "AD20 探测 ECU 协议：\(proto.name)…"
            self.ad20Config(proto) { [weak self] _ in
                guard let self, self.machine.sessionID == probeSession else { return }
                // 官方 getEcuList：01 00 探针（CAN 非零协议配置后官方睡300ms，这里统一等0.3s）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.machine.sessionID == probeSession else { return }
                    self.ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x00, timeout: 3) { [weak self] frame in
                        guard let self, self.machine.sessionID == probeSession else { return }
                        guard let frame else {
                            self.log("AD20 \(proto.name) 无 ECU 响应，换下一种协议")
                            self.ad20ProbeProtocol(index + 1)
                            return
                        }
                        self.log("AD20 \(proto.name) ECU 响应帧：\(Self.hex(Data(frame)))")
                        self.ad20ProtocolIndex = index
                        self.initDone = true
                        self.elmReady = true
                        self.pollFailCycles = 0
                        if let t = self.machine.probeToken { self.machine.endProbe(token: t) }
                        self.transitionSession(to: .sessionReady, sessionID: probeSession)
                        self.statusText = "设备就绪"; self.recoveryAttempts = 0; self.log("OBD初始化结束，会话就绪，轮询启动")
                        OpLogStore.log(.obd, "OBD 探测成功：AD20 \(proto.name)，实时读取中", result: "成功")
                        self.ad20EnablePeriod(proto)
                        self.startPolling()
                    }
                }
            }
        }
        if proto.preDelay > 0 {
            log("AD20 \(proto.name) 探测前等待 \(proto.preDelay)s（官方时序）")
            DispatchQueue.main.asyncAfter(deadline: .now() + proto.preDelay) { begin() }
        } else {
            begin()
        }
    }

    // MARK: AD20 轮询 / 故障码

    /// AD20 公平轮询：与 ELM 共用同一调度策略，挡位首位，
    /// 快/非快双槽 WFQ，慢 PID 不再整批排队也不会被饿死。
    @discardableResult
    func ad20PollOnce() -> Bool {
        guard isConnected, initDone, elmReady, ad20Current == nil, ad20Queue.isEmpty, ad20ProtocolIndex >= 0 else { return false }
        let proto = Self.ad20Protocols[ad20ProtocolIndex]
        let tasks = pollingScheduler.select(now: Date(), available: availablePollingTasks(now: Date()),
                                        visible: visiblePollingTasks)
        guard !tasks.isEmpty else { return false }
        for task in tasks { enqueueAD20Task(task, proto: proto) }
        return true
    }

    private func enqueueAD20Task(_ task: PollingTask, proto: AD20Protocol) {
        diagStats.noteRequest(task.rawValue)
        func pid(_ p: UInt8, timeout: Double, onInvalid: (() -> Void)? = nil,
                 _ apply: @escaping ([UInt8]) -> Void) {
            ad20EcuRequest(proto: proto, mode: 0x01, pid: p, timeout: timeout) { frame in
                guard let frame, let b = Self.ad20PidBytes(frame, pid: p) else { onInvalid?(); return }
                apply(b)
            }
        }
        switch task {
        case .gear:
            enqueueGearAD20(proto)
        case .engineRPM:
            pid(0x0C, timeout: task.timeout,
                onInvalid: { [weak self] in self?.noteFieldInvalid("engine_rpm") }) { [weak self] b in
                if b.count >= 2 {
                    self?.rpm = (Int(b[0]) * 256 + Int(b[1])) / 4
                    self?.noteEcuData(); self?.notePollingSuccess()
                } else { self?.noteFieldInvalid("engine_rpm") }
            }
        case .vehicleSpeed:
            pid(0x0D, timeout: task.timeout,
                onInvalid: { [weak self] in self?.noteFieldInvalid("vehicle_speed") }) { [weak self] b in
                if let v = b.first {
                    self?.speedKmh = Int(v)
                    self?.noteEcuData(); self?.notePollingSuccess()
                } else { self?.noteFieldInvalid("vehicle_speed") }
            }
        case .throttle:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x11,
                           timeout: throttleSupported == true ? task.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x11), let v = b.first {
                    self.throttlePercent = Int((Double(v) * 100 / 255).rounded())
                    self.throttleSupported = true; self.throttleFailCount = 0
                } else {
                    self.throttleFailCount += 1
                    if self.throttleFailCount >= 3 { self.throttleSupported = false; self.log("节气门 PID 11 连续3次无响应，判定不支持并停发") }
                }
            }
        case .fuelRate:
            enqueueFuelRateAD20(proto)
        case .maf:
            enqueueMAFAD20(proto, recordFuel: false)
        case .engineLoad:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x04,
                           timeout: engineLoadSupported == true ? task.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x04), let v = b.first {
                    self.engineLoadPercent = Int((Double(v) * 100 / 255).rounded())
                    self.engineLoadSupported = true; self.engineLoadFailCount = 0
                } else {
                    self.engineLoadFailCount += 1
                    if self.engineLoadFailCount >= 3 { self.engineLoadSupported = false; self.log("发动机负荷 PID 04 连续3次无响应，判定不支持并停发") }
                }
            }
        case .acceleratorPedalD:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x49,
                           timeout: pedalDSupported == true ? task.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x49), let v = b.first {
                    self.pedalDPercent = Int((Double(v) * 100 / 255).rounded())
                    self.pedalDSupported = true; self.pedalDFailCount = 0
                } else {
                    self.pedalDFailCount += 1
                    if self.pedalDFailCount >= 3 { self.pedalDSupported = false; self.log("加速踏板D PID 49 连续3次无响应，判定不支持并停发") }
                }
            }
        case .acceleratorPedalE:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x4A,
                           timeout: pedalESupported == true ? task.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x4A), let v = b.first {
                    self.pedalEPercent = Int((Double(v) * 100 / 255).rounded())
                    self.pedalESupported = true; self.pedalEFailCount = 0
                } else {
                    self.pedalEFailCount += 1
                    if self.pedalEFailCount >= 3 { self.pedalESupported = false; self.log("加速踏板E PID 4A 连续3次无响应，判定不支持并停发") }
                }
            }
        case .batteryVoltage:
            // 电瓶电压走 PID 42（控制模块电压），6002 电压参数未扒清不编
            pid(0x42, timeout: task.timeout) { [weak self] b in
                if b.count >= 2 {
                    self?.voltage = Double(Int(b[0]) * 256 + Int(b[1])) / 1000.0
                }
            }
        case .coolantTemperature:
            pid(0x05, timeout: task.timeout) { [weak self] b in
                if let v = b.first { self?.coolantC = Int(v) - 40 }
            }
        case .oilTemperature:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x5C,
                           timeout: oilTempSupported == true ? task.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x5C), let v = b.first {
                    self.oilTempC = Int(v) - 40; self.oilTempSupported = true; self.oilTempFailCount = 0
                } else {
                    self.oilTempFailCount += 1
                    if self.oilTempFailCount >= 3 { self.oilTempSupported = false; self.log("机油温度 PID 5C 连续3次无响应，判定不支持并停发") }
                }
            }
        case .transmissionTemperature:
            ad20PollTransTemp(proto)
        case .intakeTemperature:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x0F,
                           timeout: intakeTempSupported == true ? task.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x0F), let v = b.first {
                    self.intakeTempC = Int(v) - 40; self.intakeTempSupported = true; self.intakeTempFailCount = 0
                } else {
                    self.intakeTempFailCount += 1
                    if self.intakeTempFailCount >= 3 { self.intakeTempSupported = false; self.log("进气温度 PID 0F 连续3次无响应，判定不支持并停发") }
                }
            }
        case .intakePressure:
            let probing = !intakePressureProbeDone
            intakePressureProbeDone = true
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x0B,
                           timeout: probing ? 0.5 : task.timeout) { [weak self] frame in
                guard let self else { return }
                if probing { self.log("进气压力 PID 0B 探测原始帧：\(frame.map { Self.hex(Data($0)) } ?? "（无响应）")") }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x0B), let v = b.first {
                    self.intakePressureKPa = Double(v); self.intakePressureSupported = true
                } else if probing {
                    self.intakePressureSupported = false
                    self.pollingScheduler.markUnsupported(.intakePressure)
                    self.log("进气压力 PID 0B 探测无响应，判定不支持本连接停发")
                }
            }
        case .ambientTemperature:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x46,
                           timeout: ambientTempSupported == true ? task.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x46), let v = b.first {
                    self.ambientTempC = Int(v) - 40; self.ambientTempSupported = true; self.ambientTempFailCount = 0
                } else {
                    self.ambientTempFailCount += 1
                    if self.ambientTempFailCount >= 3 { self.ambientTempSupported = false; self.log("环境温度 PID 46 连续3次无响应，判定不支持并停发") }
                }
            }
        case .barometricPressure:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x33,
                           timeout: baroSupported == true ? task.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x33), let v = b.first {
                    self.baroKPa = Int(v); self.baroSupported = true; self.baroFailCount = 0
                    self.applyBoost()
                } else { self.baroProbeFailed() }
            }
        case .fuelLevel:
            pid(0x2F, timeout: task.timeout) { [weak self] b in
                guard let self, let v = b.first else { return }
                self.recordFuelReading(Double(v) * 100.0 / 255.0)
            }
        case .probe:
            enqueueProbeAD20(proto)
        }
    }

    private func enqueueFuelRateAD20(_ proto: AD20Protocol) {
        if fuelFlowSupported == true || (fuelFlowSupported == nil && !fuelProbeUseMAF) {
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x5E,
                           timeout: fuelFlowSupported == true ? PollingTask.fuelRate.timeout : 0.5) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0x5E), b.count >= 2 {
                    self.fuelFlowSupported = true; self.fuelFlowFailCount = 0
                    self.recordFuelRate(Double(Int(b[0]) * 256 + Int(b[1])) / 20, source: "燃油流量")
                } else {
                    self.fuelFlowFailCount += 1
                    self.fuelProbeUseMAF = true
                    if self.fuelFlowFailCount >= 3 {
                        self.fuelFlowSupported = false
                        self.log("燃油流量 PID 5E 连续3次无响应，判定不支持，改 MAF 换算")
                    }
                }
            }
        } else {
            enqueueMAFAD20(proto, recordFuel: true)
        }
    }

    private func enqueueMAFAD20(_ proto: AD20Protocol, recordFuel: Bool) {
        ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x10,
                       timeout: mafSupported == true ? PollingTask.maf.timeout : 0.5) { [weak self] frame in
            guard let self else { return }
            if let frame, let b = Self.ad20PidBytes(frame, pid: 0x10), b.count >= 2 {
                self.mafSupported = true; self.mafFailCount = 0
                let gs = Double(Int(b[0]) * 256 + Int(b[1])) / 100
                self.mafGs = gs
                let now = Date()
                if self.mafHistory.last.map({ now.timeIntervalSince($0.date) >= 0.9 }) ?? true {
                    self.mafHistory.append((date: now, gs: gs))
                    self.mafHistory.removeAll { now.timeIntervalSince($0.date) > 60 }
                }
                if recordFuel {
                    if self.fuelFlowSupported == nil, self.fuelFlowFailCount > 0 {
                        self.fuelFlowSupported = false
                        self.log("MAF PID 10 已通且 5E 曾无响应，油耗改 MAF 换算，不再反复探测 5E")
                    }
                    self.recordFuelRate(Self.mafToLph(gs), source: "MAF换算")
                }
            } else {
                self.mafFailCount += 1
                if recordFuel, self.fuelFlowSupported == nil { self.fuelProbeUseMAF = false }
                if self.mafFailCount >= 3 {
                    self.mafSupported = false
                    self.log("MAF PID 10 连续3次无响应，判定不支持并停发")
                }
            }
        }
    }

    /// 挡位单请求：已知来源只读该路；未知时每轮只探一路，依次
    /// 221B30（TCM 物理地址）-> 01A4 -> 22199A（TCM 物理地址）。
    private func enqueueGearAD20(_ proto: AD20Protocol) {
        let source = gearRequestSource()
        let timeout = PollingTask.gear.timeout
        let tcmTarget: UInt8? = proto.kind == .canExt ? 0x18 : (proto.kind == .canStd ? 0xE2 : nil)
        switch source {
        case 2:
            ad20EcuRaw(proto: proto, body: [0x22, 0x1B, 0x30], expect: [0x62, 0x1B, 0x30],
                       target: tcmTarget, timeout: timeout) { [weak self] frame in
                guard let self else { return }
                if let frame, let idx = Self.findSeq(frame, [0x62, 0x1B, 0x30]),
                   idx + 3 < frame.count {
                    self.applyGearSelector(Int(frame[idx + 3]), raw: Self.hex(Data(frame)))
                } else {
                    if self.gearSource == nil { self.log("换挡杆位置 221B30 无合理响应，原始帧：\(frame.map { Self.hex(Data($0)) } ?? "（超时）")") }
                    self.noteGearRequestFailed(source: 2)
                }
            }
        case 0:
            ad20EcuRequest(proto: proto, mode: 0x01, pid: 0xA4, timeout: timeout) { [weak self] frame in
                guard let self else { return }
                if let frame, let b = Self.ad20PidBytes(frame, pid: 0xA4), b.count >= 2,
                   b[0] & 0x01 != 0 {
                    self.applyGear(Int(b[1] >> 4), source: 0, raw: Self.hex(Data(frame)))
                } else {
                    if self.gearSource == nil { self.log("挡位 01A4 无合理响应，原始帧：\(frame.map { Self.hex(Data($0)) } ?? "（超时）")") }
                    self.noteGearRequestFailed(source: 0)
                }
            }
        default:
            ad20EcuRaw(proto: proto, body: [0x22, 0x19, 0x9A], expect: [0x62, 0x19, 0x9A],
                       target: tcmTarget, timeout: timeout) { [weak self] frame in
                guard let self else { return }
                if let frame, let idx = Self.findSeq(frame, [0x62, 0x19, 0x9A]),
                   idx + 3 < frame.count, (0...10).contains(Int(frame[idx + 3])) {
                    self.applyGear(Int(frame[idx + 3]), source: 1, raw: Self.hex(Data(frame)))
                } else {
                    if self.gearSource == nil { self.log("挡位 22199A 无合理响应，原始帧：\(frame.map { Self.hex(Data($0)) } ?? "（超时）")") }
                    self.noteGearRequestFailed(source: 1)
                }
            }
        }
    }

    private func enqueueProbeAD20(_ proto: AD20Protocol) {
        if freezeFrameProbePending {
            freezeFrameProbePending = false
            probeFreezeFrameAD20(proto)
            return
        }
        if bitmapProbeIndex < 4 {
            let bp: UInt8 = [0x00, 0x20, 0x40, 0x60][bitmapProbeIndex]
            bitmapProbeIndex += 1
            if bitmapProbeIndex >= 4 { boostBitmapLogged = true }
            ad20EcuRequest(proto: proto, mode: 0x01, pid: bp, timeout: 0.5) { [weak self] frame in
                self?.log("支持PID位图 01\(String(format: "%02X", bp)) 原始响应：\(frame.map { Self.hex(Data($0)) } ?? "（空/超时）")")
            }
            return
        }
        guard manualProbeIndex < 4 else { return }
        let lo: UInt8 = [0x99, 0x9B, 0x9C, 0x9D][manualProbeIndex]
        manualProbeIndex += 1
        let target: UInt8? = proto.kind == .canExt ? 0x18 : (proto.kind == .canStd ? 0xE2 : nil)
        ad20EcuRaw(proto: proto, body: [0x22, 0x19, lo], expect: [0x62, 0x19, lo],
                   target: target, timeout: 0.5) { [weak self] frame in
            self?.applyManualProbe(pid: String(format: "2219%02X", lo),
                                   raw: frame.map { Self.hex(Data($0)) } ?? "")
        }
    }

    /// 变速箱油温 GM 厂家 PID 22 1940（A-40°C）；功能广播不通换 TCM 物理地址（CAN29 DA18 / CAN11 07E2）
    private func ad20PollTransTemp(_ proto: AD20Protocol) {
        let variant = transTempVariant
        let target: UInt8? = variant == 0 ? nil : (proto.kind == .canExt ? 0x18 : 0xE2)
        ad20EcuRaw(proto: proto, body: [0x22, 0x19, 0x40], expect: [0x62, 0x19, 0x40],
                   target: target, timeout: transTempSupported == true ? PollingTask.transmissionTemperature.timeout : 0.5) { [weak self] frame in
            guard let self else { return }
            if let frame, let idx = Self.findSeq(frame, [0x62, 0x19, 0x40]), idx + 3 < frame.count {
                let v = Int(frame[idx + 3]) - 40
                if self.transTempSupported != true {
                    self.log("变速箱油温 221940 通（\(variant == 0 ? "功能广播" : "TCM物理地址")）原始帧：\(Self.hex(Data(frame)))")
                }
                self.transTempC = v; self.transTempSupported = true; self.transTempFailCount = 0
            } else {
                self.transTempFailCount += 1
                self.log("变速箱油温 221940 \(variant == 0 ? "功能广播" : "TCM物理地址")无响应（第\(self.transTempFailCount)次）")
                if self.transTempVariant == 0 && (proto.kind == .canExt || proto.kind == .canStd) {
                    self.transTempVariant = 1
                } else if self.transTempFailCount >= 4 {
                    self.transTempSupported = false
                    self.log("变速箱油温判定不支持（广播+物理地址均无响应）")
                }
            }
        }
    }

    private static func findSeq(_ frame: [UInt8], _ seq: [UInt8]) -> Int? {
        guard frame.count >= seq.count else { return nil }
        for i in 0...(frame.count - seq.count) where Array(frame[i..<(i + seq.count)]) == seq { return i }
        return nil
    }

    /// 冻结帧探测（AD20）：连接后只探一次 Mode02 PID0C 帧00，
    /// 原始帧记诊断日志；帧结构未真机验证前不解析、不展示数值。
    private func probeFreezeFrameAD20(_ proto: AD20Protocol) {
        guard !freezeFrameProbeDone else { return }
        freezeFrameProbeDone = true
        diagAttempt("mode02")
        ad20EcuRaw(proto: proto, body: [0x02, 0x0C, 0x00], expect: [0x42, 0x0C],
                   target: nil, timeout: 0.5) { [weak self] frame in
            self?.log("冻结帧探测 020C00 原始帧：\(frame.map { Self.hex(Data($0)) } ?? "（无响应）")（帧结构未验证，不解析）")
            self?.diagResult("mode02", responded: frame != nil, parsed: false,
                             error: "BLOCKED：冻结帧帧结构未真机验证，仅探测记录原始响应")
        }
    }

    func ad20ClearDTCs() {
        guard initDone, elmReady, ad20ProtocolIndex >= 0, !clearingDTCs else {
            dtcStatusText = "清除失败：AD20 ECU 未就绪"
            log("AD20 清故障码被拒：elmReady=\(elmReady) protocol=\(ad20ProtocolIndex)")
            return
        }
        clearingDTCs = true
        dtcStatusText = "清除中…"
        log("AD20 发送 Mode04 清除故障码")
        ad20EcuRequest(proto: Self.ad20Protocols[ad20ProtocolIndex], mode: 0x04, pid: nil, timeout: 6) { [weak self] frame in
            guard let self else { return }
            self.clearingDTCs = false
            guard let frame, frame.contains(0x44) else {
                self.dtcStatusText = "清除失败：无响应/超时"
                self.log("AD20 Mode04 无 44 响应\(frame.map { "，帧：" + Self.hex(Data($0)) } ?? "")")
                return
            }
            self.log("AD20 Mode04 清除成功，响应帧：\(Self.hex(Data(frame)))")
            self.dtcStatusText = "已清除，重新读取确认…"
            let dtcSession = machine.sessionID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.machine.sessionID == dtcSession else { return }
                self.readDTCs()
            }
        }
    }

    /// 诊断链让出（AD20）：Mode 之间先入队挡位/转速/车速。
    private func enqueueFastPollAD20(_ proto: AD20Protocol) {
        enqueueGearAD20(proto)
        ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x0C, timeout: PollingTask.engineRPM.timeout) { [weak self] frame in
            if let frame, let b = Self.ad20PidBytes(frame, pid: 0x0C), b.count >= 2 {
                self?.rpm = (Int(b[0]) * 256 + Int(b[1])) / 4; self?.noteEcuData()
            }
        }
        ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x0D, timeout: PollingTask.vehicleSpeed.timeout) { [weak self] frame in
            if let frame, let b = Self.ad20PidBytes(frame, pid: 0x0D), let v = b.first {
                self?.speedKmh = Int(v); self?.noteEcuData()
            }
        }
    }

    func ad20ReadDTCs() {
        guard initDone, elmReady, ad20ProtocolIndex >= 0 else {
            dtcStatusText = "读取失败：AD20 ECU 未就绪"
            dtcChecked = false
            log("AD20 读故障码被拒：elmReady=\(elmReady) protocol=\(ad20ProtocolIndex)")
            return
        }
        dtcStatusText = "读取中…"
        let proto = Self.ad20Protocols[ad20ProtocolIndex]
        diagAttempt("mode03")
        ad20EcuRequest(proto: proto, mode: 0x03, pid: nil, timeout: 6) { [weak self] frame in
            guard let self else { return }
            self.log("AD20 Mode03 存贮码响应帧：\(frame.map { Self.hex(Data($0)) } ?? "（无响应）")")
            // frame = 600A 后的打包帧（CAN 头+ISO-TP 长度+43+数量+码+00填充），解析器按数量取码
            let stored = frame.flatMap { Self.parseDTCBytes($0, responseByte: 0x43) }
            self.diagResult("mode03", responded: frame != nil, parsed: stored != nil,
                            supported: frame.map { Self.findSeq($0, [0x7F, 0x03]) != nil } == true ? false : nil,
                            error: stored == nil ? "Mode03 无响应/解析失败" : nil)
            self.enqueueFastPollAD20(proto)
            self.diagAttempt("mode07")
            // 再读 Mode07 待定码（与存贮码分开保存，展示合并去重）
            self.ad20EcuRequest(proto: proto, mode: 0x07, pid: nil, timeout: 4) { [weak self] frame7 in
                guard let self else { return }
                self.log("AD20 Mode07 待定码响应帧：\(frame7.map { Self.hex(Data($0)) } ?? "（无响应）")")
                let pending = frame7.flatMap { Self.parseDTCBytes($0, responseByte: 0x47) }
                self.diagResult("mode07", responded: frame7 != nil, parsed: pending != nil,
                                supported: frame7.map { Self.findSeq($0, [0x7F, 0x07]) != nil } == true ? false : nil,
                                error: pending == nil ? "Mode07 无响应/解析失败" : nil)
                self.enqueueFastPollAD20(proto)
                self.diagAttempt("mode0A")
                // Mode0A 永久码（响应字节 0x4A），与当前/待定区分
                self.ad20EcuRequest(proto: proto, mode: 0x0A, pid: nil, timeout: 4) { [weak self] frameA in
                    guard let self else { return }
                    self.log("AD20 Mode0A 永久码响应帧：\(frameA.map { Self.hex(Data($0)) } ?? "（无响应）")")
                    let permanent = frameA.flatMap { Self.parseDTCBytes($0, responseByte: 0x4A) }
                    self.diagResult("mode0A", responded: frameA != nil, parsed: permanent != nil,
                                    supported: frameA.map { Self.findSeq($0, [0x7F, 0x0A]) != nil } == true ? false : nil,
                                    error: permanent == nil ? "Mode0A 无响应/解析失败" : nil)
                    self.enqueueFastPollAD20(proto)
                    self.diagAttempt("pid01")
                    // Mode01 PID01：MIL/故障码数量/排放就绪
                    self.ad20EcuRequest(proto: proto, mode: 0x01, pid: 0x01, timeout: 4) { [weak self] frame1 in
                        guard let self else { return }
                        self.log("AD20 0101 诊断状态响应帧：\(frame1.map { Self.hex(Data($0)) } ?? "（无响应）")")
                        let parsed01 = frame1.flatMap { Self.ad20PidBytes($0, pid: 0x01) }
                            .flatMap { $0.count >= 4 ? DiagnosticStatus.parse(bytes: Array($0.prefix(4))) : nil }
                        self.diagnosticStatus = parsed01 // 失败清旧值，不冒充当前
                        self.diagResult("pid01", responded: frame1 != nil, parsed: parsed01 != nil,
                                        error: parsed01 == nil ? "PID01 无响应/解析失败" : nil)
                        self.freezeFrameProbePending = true
                        self.applyDTCResult(stored: stored, pending: pending, permanent: permanent)
                    }
                }
            }
        }
    }
}


// MARK: - OBD 页面

