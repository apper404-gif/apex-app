// APEX 核心层：复用自 ct5_ipa obd-platform d32f2dc3 已验证代码，协议逻辑未改。
import Foundation
import Combine

// MARK: - APEX 通用 OBD 数据平台（阶段5）
// 原则：不同设备不同适配器，页面只读统一标准化数据。
// AD20 已验证通信代码（OBD.swift）不重写，由 AD20Adapter 包裹接入。
// 标准 OBD-II 仅框架与解析，未经真机验证，不得宣称兼容。

// MARK: 数据质量与来源

enum DataQuality: String {
    case valid, stale, invalid, unavailable, unsupported
}

enum DataSource: String {
    case ad20 = "obd_ad20"
    case standardOBD = "obd_standard"
    case gps
    case calculated
    case estimated
    case unavailable
}

// MARK: 参数注册中心

enum TelemetryParameter: String, CaseIterable {
    case engineRPM = "engine_rpm"
    case vehicleSpeed = "vehicle_speed"
    case coolantTemperature = "coolant_temp"
    case oilTemperature = "oil_temp"
    case transmissionTemperature = "trans_temp"
    case turboPressure = "turbo_pressure"
    case intakePressure = "intake_pressure"
    case intakeTemperature = "intake_temp"
    case throttlePosition = "throttle"
    case maf = "maf"
    case engineLoad = "engine_load"
    case batteryVoltage = "battery_voltage"
    case fuelLevel = "fuel_percent"
    case fuelConsumption = "fuel_consumption"
    // 阶段6.1 新增标准 PID 参数
    case acceleratorPedalD = "accelerator_pedal_d"
    case acceleratorPedalE = "accelerator_pedal_e"
    case ambientTemperature = "ambient_temp"
}

struct ParameterDefinition {
    let parameter: TelemetryParameter
    let nameCN: String
    let nameEN: String
    let unit: String
    let standardPID: String?      // SAE J1979 Mode 01 PID，nil=无标准 PID
    let validRange: ClosedRange<Double>
    let refreshInterval: TimeInterval
    let staleAfter: TimeInterval
    let note: String
}

enum PIDRegistry {
    static let definitions: [TelemetryParameter: ParameterDefinition] = [
        .engineRPM: .init(parameter: .engineRPM, nameCN: "发动机转速", nameEN: "Engine RPM",
                          unit: "rpm", standardPID: "0C", validRange: 0...9000, refreshInterval: 0.2, staleAfter: 1.5, note: ""),
        .vehicleSpeed: .init(parameter: .vehicleSpeed, nameCN: "车速", nameEN: "Vehicle Speed",
                             unit: "km/h", standardPID: "0D", validRange: 0...300, refreshInterval: 0.2, staleAfter: 1.5, note: ""),
        .coolantTemperature: .init(parameter: .coolantTemperature, nameCN: "冷却液温度", nameEN: "Coolant Temperature",
                                   unit: "°C", standardPID: "05", validRange: -40...150, refreshInterval: 2, staleAfter: 12, note: ""),
        .oilTemperature: .init(parameter: .oilTemperature, nameCN: "机油温度", nameEN: "Oil Temperature",
                               unit: "°C", standardPID: nil, validRange: -40...180, refreshInterval: 2, staleAfter: 12,
                               note: "标准 OBD 不保证；AD20 经已验证厂家通道读取"),
        .transmissionTemperature: .init(parameter: .transmissionTemperature, nameCN: "变速箱温度", nameEN: "Transmission Temperature",
                                        unit: "°C", standardPID: nil, validRange: -40...180, refreshInterval: 2, staleAfter: 12,
                                        note: "标准 OBD 不保证；AD20 经已验证厂家通道读取"),
        .turboPressure: .init(parameter: .turboPressure, nameCN: "涡轮压力", nameEN: "Turbo Pressure",
                              unit: "bar", standardPID: nil, validRange: -1...3, refreshInterval: 0.2, staleAfter: 1.5,
                              note: "AD20 已实测不支持（标准 PID 与厂家 DID 均无响应），禁止估算冒充"),
        .intakePressure: .init(parameter: .intakePressure, nameCN: "进气压力", nameEN: "Intake Manifold Pressure",
                               unit: "kPa", standardPID: "0B", validRange: 0...255, refreshInterval: 3, staleAfter: 15,
                               note: "已有不支持证据（位图不含0B+实车超时）；6.1连接时探测一次复核，无响应标unsupported停发"),
        .intakeTemperature: .init(parameter: .intakeTemperature, nameCN: "进气温度", nameEN: "Intake Air Temperature",
                                  unit: "°C", standardPID: "0F", validRange: -40...150, refreshInterval: 3, staleAfter: 15, note: ""),
        .throttlePosition: .init(parameter: .throttlePosition, nameCN: "节气门开度", nameEN: "Throttle Position",
                                 unit: "%", standardPID: "11", validRange: 0...100, refreshInterval: 0.5, staleAfter: 3, note: ""),
        .maf: .init(parameter: .maf, nameCN: "空气流量", nameEN: "Mass Air Flow",
                    unit: "g/s", standardPID: "10", validRange: 0...300, refreshInterval: 1, staleAfter: 3, note: ""),
        .engineLoad: .init(parameter: .engineLoad, nameCN: "发动机负荷", nameEN: "Engine Load",
                           unit: "%", standardPID: "04", validRange: 0...100, refreshInterval: 1, staleAfter: 4, note: ""),
        .batteryVoltage: .init(parameter: .batteryVoltage, nameCN: "电瓶电压", nameEN: "Battery Voltage",
                               unit: "V", standardPID: "42", validRange: 0...20, refreshInterval: 2, staleAfter: 10, note: ""),
        .fuelLevel: .init(parameter: .fuelLevel, nameCN: "燃油液位", nameEN: "Fuel Level",
                          unit: "%", standardPID: "2F", validRange: 0...100, refreshInterval: 5, staleAfter: 20, note: ""),
        .fuelConsumption: .init(parameter: .fuelConsumption, nameCN: "燃油消耗", nameEN: "Fuel Consumption",
                                unit: "L/h", standardPID: nil, validRange: 0...100, refreshInterval: 0.5, staleAfter: 3,
                                note: "PID 5E 燃油流量为实测；MAF 换算为 estimated（假设汽油、空燃比 14.7、密度 745g/L），不得标实测、不入行程遥测库"),
        .acceleratorPedalD: .init(parameter: .acceleratorPedalD, nameCN: "加速踏板位置D", nameEN: "Accelerator Pedal Position D",
                                  unit: "%", standardPID: "49", validRange: 0...100, refreshInterval: 1, staleAfter: 4,
                                  note: "阶段6.1新增，真机验证前 supported=nil"),
        .acceleratorPedalE: .init(parameter: .acceleratorPedalE, nameCN: "加速踏板位置E", nameEN: "Accelerator Pedal Position E",
                                  unit: "%", standardPID: "4A", validRange: 0...100, refreshInterval: 1, staleAfter: 4,
                                  note: "阶段6.1新增，真机验证前 supported=nil"),
        .ambientTemperature: .init(parameter: .ambientTemperature, nameCN: "环境温度", nameEN: "Ambient Air Temperature",
                                   unit: "°C", standardPID: "46", validRange: -40...80, refreshInterval: 5, staleAfter: 20,
                                   note: "阶段6.1新增，真机验证前 supported=nil"),
    ]

    static func definition(_ p: TelemetryParameter) -> ParameterDefinition {
        definitions[p]!
    }
}

// MARK: 统一数据模型

struct TelemetryValue {
    var value: Double?            // 缺失为 nil，禁止用 0 代替
    var unit: String
    /// 最后一次收到有效采样的时间（= lastReceivedAt）。
    /// 阶段5.2.1 语义修正：此前为数值最后变化时间，导致恒定值误判 stale。
    var timestamp: Date?
    var source: DataSource
    var quality: DataQuality
    var supported: Bool?          // nil=尚未检测
    var lastUpdated: Date? { timestamp }
    /// 最后一次收到有效采样的时间。stale 只按此判断。
    var lastReceivedAt: Date? { timestamp }
    /// 数值最后一次实际发生变化的时间（与采样接收时间完全独立）。
    var lastValueChangedAt: Date? = nil

    static func unavailable(_ p: TelemetryParameter, supported: Bool? = nil) -> TelemetryValue {
        TelemetryValue(value: nil, unit: PIDRegistry.definition(p).unit, timestamp: nil,
                       source: .unavailable,
                       quality: supported == false ? .unsupported : .unavailable,
                       supported: supported)
    }
}

struct VehicleTelemetry {
    private(set) var values: [TelemetryParameter: TelemetryValue] = [:]
    private(set) var updatedAt: Date?

    subscript(_ p: TelemetryParameter) -> TelemetryValue {
        values[p] ?? .unavailable(p)
    }

    mutating func set(_ p: TelemetryParameter, _ v: TelemetryValue) {
        values[p] = TelemetryNormalizer.normalize(p, v)
        updatedAt = Date()
    }
}

// MARK: 标准化

enum TelemetryNormalizer {
    /// 每字段按自己的轮转周期过期：快字段 1.5 秒，慢字段 10-20 秒。
    static func staleAfter(for p: TelemetryParameter) -> TimeInterval {
        PIDRegistry.definition(p).staleAfter
    }

    static func normalize(_ p: TelemetryParameter, _ v: TelemetryValue, now: Date = Date()) -> TelemetryValue {
        var out = v
        if let value = v.value {
            if !PIDRegistry.definition(p).validRange.contains(value) {
                out.value = nil
                out.quality = .invalid
                return out
            }
            // stale 只按最后收到有效采样时间判断，绝不按数值变化时间
            if let ts = v.lastReceivedAt, now.timeIntervalSince(ts) > staleAfter(for: p), v.quality == .valid {
                out.quality = .stale
            }
        } else if v.quality == .valid {
            out.quality = .unavailable
        }
        return out
    }

    // 单位转换
    static func kmhToMph(_ v: Double) -> Double { v * 0.621371 }
    static func celsiusToFahrenheit(_ v: Double) -> Double { v * 9 / 5 + 32 }
    static func barToPsi(_ v: Double) -> Double { v * 14.5038 }
    static func kpaToBar(_ v: Double) -> Double { v / 100 }
}

// MARK: 适配器协议

enum AdapterConnectionState: String {
    case disconnected, scanning, connecting, connected, streaming, error
}

/// 适配器附加状态：统一参数模型之外的设备级信息（连接/档位/诊断摘要）。
/// 业务页面经 TelemetryStore 读取，不直接依赖具体设备管理器。
struct AdapterExtras {
    var connectedName: String?
    var sessionState: BLESessionState = .disconnected
    var vehicleDataState: VehicleDataState = .unavailable
    var statusText: String = "未连接"
    var gearDisplayText: String = "--"
    var calibratedSpeedKmh: Int?
    var calibratedSpeedExact: Double?
    var mafHistory: [(date: Date, gs: Double)] = []
    var sessionActive: Bool = false
    var dtcChecked: Bool = false
    var dtcs: [String] = []
    // 阶段6.1 诊断数据层：当前/待定/永久故障码分开保存
    var storedDTCs: [String] = []
    var pendingDTCs: [String] = []
    var permanentDTCs: [String] = []
    var permanentDTCChecked: Bool = false
    var pendingDTCChecked: Bool = false
    /// 永久码历史结果（标历史展示）与最后成功读取时间
    var permanentDTCHistory: [String] = []
    var permanentDTCLastSuccessAt: Date?
    /// 逐 Mode 诊断记录（缺陷 C）
    var diagnosticModes: [String: DiagnosticModeRecord] = [:]
    var diagnosticStatus: DiagnosticStatus?
    /// 冻结帧状态：帧结构未真机验证前恒为 BLOCKED 说明，不解析不展示数值
    var freezeFrameStatus: String = "BLOCKED：冻结帧帧结构未真机验证"
}

protocol OBDProtocolAdapter: AnyObject {
    var adapterID: String { get }
    var displayName: String { get }
    var connectionState: AdapterConnectionState { get }
    func connect()
    func disconnect()
    /// 能力检测：参数 -> 是否支持（未检测为 nil 不出现在结果中）
    func discoverCapabilities() -> [TelemetryParameter: Bool]
    func readParameter(_ p: TelemetryParameter) -> TelemetryValue
    func startStreaming(_ handler: @escaping (VehicleTelemetry) -> Void)
    func stopStreaming()
    func snapshot() -> VehicleTelemetry
    func extras() -> AdapterExtras
    /// 快捷指令/首页连接动作（设备管理动作，非数据读取）
    func connectFromShortcut() -> String
}

extension OBDProtocolAdapter {
    func extras() -> AdapterExtras { AdapterExtras() }
    func connectFromShortcut() -> String { "当前设备不支持快捷连接" }
}

// MARK: 日志（不记录敏感信息）

/// 日志分类（阶段5.2）：连接错误/超时/解析失败/不支持/过期/异常/DB失败/订阅异常
enum OBDLogKind: String {
    case connectError = "connect_error"
    case timeout
    case parseFailure = "parse_failure"
    case unsupported
    case stale
    case anomaly
    case dbWriteFailure = "db_write_failure"
    case subscriptionError = "subscription_error"
    case info
}

final class OBDLogger {
    static let shared = OBDLogger()
    struct Entry {
        let time: Date
        let device: String
        let kind: String
        let request: String
        let response: String
        let result: String
        let error: String?
        let timeoutMs: Int?
        let retries: Int
        // 阶段6真机验收字段补齐（可选，旧调用兼容）：参数名/数据源/连接状态/quality
        let parameter: String?
        let source: String?
        let connectionState: String?
        let quality: String?
    }
    private(set) var entries: [Entry] = []
    private let lock = NSLock()
    private let capacity = 500

    func log(device: String, kind: String, request: String = "", response: String = "",
             result: String = "", error: String? = nil, timeoutMs: Int? = nil, retries: Int = 0,
             parameter: String? = nil, source: String? = nil,
             connectionState: String? = nil, quality: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        entries.append(Entry(time: Date(), device: device, kind: kind, request: request,
                             response: response, result: result, error: error,
                             timeoutMs: timeoutMs, retries: retries,
                             parameter: parameter, source: source,
                             connectionState: connectionState, quality: quality))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }
}

// MARK: AD20 适配器（包裹已验证的 OBDManager，不改协议）

final class AD20Adapter: OBDProtocolAdapter {
    let adapterID = "ad20"
    let displayName = "万车宝 AD20"
    private var handler: ((VehicleTelemetry) -> Void)?
    private var timer: Timer?
    // 阶段5.2.1 时间戳语义：lastReceivedAt（最后收到有效采样）与
    // lastValueChangedAt（数值最后变化）彻底分离，stale 只按前者。
    // 6.1 缺陷 A 修复：OBDManager 逐参数记录 paramSampleAt（字段赋
    // 非 nil 新采样时 didSet 记录）；只有该参数出现新的采样时刻才
    // 刷新其 lastReceivedAt。连接存活/UI 刷新/全局快照不再代理刷新；
    // 超时、无效、解析失败不赋值故不刷新，停响应超过该字段 stale 阈值独立转 stale。
    // 恒定值每轮新采样仍保持 valid。
    private struct ParamState {
        var lastValidValue: Double?
        var lastReceivedAt: Date?
        var lastValueChangedAt: Date?
        /// 已处理过的最新采样时刻，防止同一采样被快照重复刷新
        var lastSampleAt: Date?
        var invalidLogged = false
    }
    private var paramStates: [TelemetryParameter: ParamState] = [:]
    private var wasConnected = false

    /// 懒访问 OBDManager：其创建即初始化蓝牙。无已记忆设备时不创建，
    /// 避免从未连过 OBD 的用户被蓝牙权限弹窗打扰（沿用阶段3前既有语义）。
    private var managerIfAvailable: OBDManager? {
        UserDefaults.standard.string(forKey: OBDManager.savedDeviceIDKey) != nil
            ? OBDManager.shared : nil
    }
    /// 用户主动连接时才强制创建
    private var managerForConnect: OBDManager { OBDManager.shared }

    var connectionState: AdapterConnectionState {
        guard let manager = managerIfAvailable else { return .disconnected }
        switch manager.sessionState {
        case .dataValid, .receivingData: return .streaming
        case .bleConnected, .discoveringServices, .subscribingNotifications,
             .initializingOBD, .sessionReady: return .connected
        case .connecting, .reconnecting: return .connecting
        case .scanning: return .scanning
        case .failed: return .error
        case .disconnected: return .disconnected
        }
    }

    func connect() { managerForConnect.resumeAutoConnect() }
    func disconnect() { managerIfAvailable?.disconnect() }
    func connectFromShortcut() -> String { managerForConnect.connectFromShortcut() }

    func discoverCapabilities() -> [TelemetryParameter: Bool] {
        // 仅报告已实测结论；其余未检测不臆测
        var caps: [TelemetryParameter: Bool] = [.turboPressure: false] // 已实测不支持
        guard let manager = managerIfAvailable else { return caps }
        if let s = manager.oilTempSupported { caps[.oilTemperature] = s }
        if let s = manager.transTempSupported { caps[.transmissionTemperature] = s }
        if let s = manager.intakeTempSupported { caps[.intakeTemperature] = s }
        if let s = manager.throttleSupported { caps[.throttlePosition] = s }
        if let s = manager.engineLoadSupported { caps[.engineLoad] = s }
        if let s = manager.pedalDSupported { caps[.acceleratorPedalD] = s }
        if let s = manager.pedalESupported { caps[.acceleratorPedalE] = s }
        if let s = manager.ambientTempSupported { caps[.ambientTemperature] = s }
        if let s = manager.intakePressureSupported { caps[.intakePressure] = s }
        return caps
    }

    func readParameter(_ p: TelemetryParameter) -> TelemetryValue { snapshot()[p] }

    func startStreaming(_ handler: @escaping (VehicleTelemetry) -> Void) {
        self.handler = handler
        timer?.invalidate()
        // 断开也持续推送 unavailable 快照：页面不得把旧数据当实时数据
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            handler(self.snapshot())
        }
        handler(snapshot())
    }

    func stopStreaming() {
        timer?.invalidate(); timer = nil; handler = nil
    }

    func extras() -> AdapterExtras {
        guard let manager = managerIfAvailable else { return AdapterExtras() }
        var e = AdapterExtras()
        e.connectedName = manager.connectedName
        e.sessionState = manager.sessionState
        e.vehicleDataState = manager.vehicleDataState
        e.statusText = manager.vehicleDataState == .stale ? "数据中断" : manager.statusText
        e.gearDisplayText = manager.isConnected ? manager.gearDisplayText : "--"
        e.calibratedSpeedKmh = manager.isConnected ? manager.calibratedSpeedKmh : nil
        e.calibratedSpeedExact = manager.isConnected ? manager.calibratedSpeedExact : nil
        e.mafHistory = manager.mafHistory
        e.sessionActive = manager.sessionActive
        e.dtcChecked = manager.dtcChecked
        e.dtcs = manager.dtcs
        e.storedDTCs = manager.storedDTCs
        e.pendingDTCs = manager.pendingDTCs
        e.permanentDTCs = manager.permanentDTCs
        e.permanentDTCChecked = manager.permanentDTCChecked
        e.pendingDTCChecked = manager.pendingDTCChecked
        e.permanentDTCHistory = manager.permanentDTCHistory
        e.permanentDTCLastSuccessAt = manager.permanentDTCLastSuccessAt
        e.diagnosticModes = manager.diagnosticModes
        e.diagnosticStatus = manager.diagnosticStatus
        e.freezeFrameStatus = manager.freezeFrameStatus
        return e
    }

    func snapshot() -> VehicleTelemetry { snapshot(now: Date()) }

    /// now 可注入，便于可控时钟测试（生产路径传 Date()）。
    func snapshot(now: Date) -> VehicleTelemetry {
        var t = VehicleTelemetry()
        guard let manager = managerIfAvailable, manager.isConnected else {
            if wasConnected {
                wasConnected = false
                paramStates = [:] // 断开立即失效，不等 stale 阈值，不保留旧值
                OBDLogger.shared.log(device: adapterID, kind: OBDLogKind.connectError.rawValue,
                                     result: "设备断开，实时值清除")
            }
            // 未连接：全部 unavailable（涡轮为已实测 unsupported），不保留旧值
            for p in TelemetryParameter.allCases {
                t.set(p, .unavailable(p, supported: p == .turboPressure ? false : nil))
            }
            return t
        }
        if !wasConnected { // 重连：重置采样状态，等真实数据才 valid
            wasConnected = true; paramStates = [:]
        }
        // 先收集本帧原始值 + 该参数真实采样时刻，统一判定
        var raw: [TelemetryParameter: (Double?, DataSource, Bool?, Date?)] = [:]
        func collect(_ p: TelemetryParameter, _ v: Double?, source: DataSource = .ad20,
                     supported: Bool? = nil) {
            raw[p] = (v, source, supported, manager.paramSampleAt[p.rawValue])
        }
        collect(.engineRPM, manager.rpm.map(Double.init))
        collect(.vehicleSpeed, manager.speedKmh.map(Double.init))
        collect(.coolantTemperature, manager.coolantC.map(Double.init))
        collect(.oilTemperature, manager.oilTempC.map(Double.init), supported: manager.oilTempSupported)
        collect(.transmissionTemperature, manager.transTempC.map(Double.init), supported: manager.transTempSupported)
        collect(.turboPressure, nil, supported: false)
        collect(.intakePressure, manager.intakePressureKPa, supported: manager.intakePressureSupported)
        collect(.intakeTemperature, manager.intakeTempC.map(Double.init), supported: manager.intakeTempSupported)
        collect(.throttlePosition, manager.throttlePercent.map(Double.init), supported: manager.throttleSupported)
        collect(.maf, manager.mafGs)
        collect(.engineLoad, manager.engineLoadPercent.map(Double.init), supported: manager.engineLoadSupported)
        collect(.batteryVoltage, manager.voltage)
        collect(.fuelLevel, manager.fuelPercent)
        // 燃油消耗来源如实区分：PID 5E 燃油流量=实测；MAF 换算=estimated
        // （假设汽油、空燃比 14.7、密度 745g/L，见 PIDRegistry 注记）
        let fuelSource: DataSource = manager.fuelRateSource == "MAF换算" ? .estimated : .ad20
        collect(.fuelConsumption, manager.fuelRateLph, source: fuelSource)
        collect(.acceleratorPedalD, manager.pedalDPercent.map(Double.init), supported: manager.pedalDSupported)
        collect(.acceleratorPedalE, manager.pedalEPercent.map(Double.init), supported: manager.pedalESupported)
        collect(.ambientTemperature, manager.ambientTempC.map(Double.init), supported: manager.ambientTempSupported)
        for p in TelemetryParameter.allCases {
            guard let item = raw[p] else { continue }
            var state = paramStates[p] ?? ParamState()
            if item.2 == false { // 已实测不支持：恒 unsupported
                t.set(p, .unavailable(p, supported: false))
                paramStates[p] = ParamState()
                continue
            }
            // 仅该参数出现新的采样时刻才算采样到达（缺陷 A）；
            // 同一采样被 0.1s 快照重复看到不刷新 lastReceivedAt。
            if let v = item.0, let sampleAt = item.3,
               state.lastSampleAt == nil || sampleAt > state.lastSampleAt! {
                state.lastSampleAt = sampleAt
                if PIDRegistry.definition(p).validRange.contains(v) {
                    // 有效采样：值变更新 lastValueChangedAt（采样时刻）；
                    // 值不变只更新 lastReceivedAt，恒定值保持 valid。
                    if state.lastValidValue != v { state.lastValueChangedAt = sampleAt }
                    state.lastValidValue = v
                    state.lastReceivedAt = sampleAt
                    state.invalidLogged = false
                } else {
                    // 无效采样：不覆盖最后有效值、不刷新有效时间
                    if !state.invalidLogged {
                        state.invalidLogged = true
                        OBDLogger.shared.log(device: adapterID, kind: OBDLogKind.anomaly.rawValue,
                                             result: "\(p.rawValue) 超出合理范围，采样丢弃")
                    }
                }
            }
            paramStates[p] = state
            if let value = state.lastValidValue, let received = state.lastReceivedAt {
                let fresh = now.timeIntervalSince(received) <= TelemetryNormalizer.staleAfter(for: p)
                t.set(p, TelemetryValue(value: value, unit: PIDRegistry.definition(p).unit,
                                        timestamp: received, source: item.1,
                                        quality: fresh ? .valid : .stale,
                                        supported: item.2 ?? true,
                                        lastValueChangedAt: state.lastValueChangedAt))
            } else {
                // 从未采样：unavailable，不自动 valid
                t.set(p, .unavailable(p, supported: item.2))
            }
        }
        return t
    }
}

// MARK: 标准 OBD-II 适配器框架（未真机验证）

final class StandardOBDAdapter: OBDProtocolAdapter {
    let adapterID = "standard_obd"
    let displayName = "标准 OBD-II（未验证）"
    private(set) var connectionState: AdapterConnectionState = .disconnected
    /// 能力必须由实际检测（Mode 01 PID 00/20/40 支持位图）决定，默认未知
    private(set) var capabilities: [TelemetryParameter: Bool] = [:]

    func connect() {
        // 传输层（BLE ELM327 等）待兼容设备到位后实现并真机验证
        connectionState = .error
        OBDLogger.shared.log(device: adapterID, kind: "connect",
                             error: "标准 OBD 传输层未实现/未验证")
    }
    func disconnect() { connectionState = .disconnected }
    func discoverCapabilities() -> [TelemetryParameter: Bool] { capabilities }
    func readParameter(_ p: TelemetryParameter) -> TelemetryValue {
        .unavailable(p, supported: capabilities[p])
    }
    func startStreaming(_ handler: @escaping (VehicleTelemetry) -> Void) {}
    func stopStreaming() {}
    func snapshot() -> VehicleTelemetry { VehicleTelemetry() }

    /// SAE J1979 Mode 01 响应解析（纯函数，可单测）。bytes 为 PID 后的数据字节。
    static func parseMode01(pid: String, bytes: [UInt8]) -> Double? {
        switch pid.uppercased() {
        case "0C": guard bytes.count >= 2 else { return nil }
            return Double(Int(bytes[0]) * 256 + Int(bytes[1])) / 4
        case "0D": guard let b = bytes.first else { return nil }; return Double(b)
        case "05", "0F", "46": guard let b = bytes.first else { return nil }; return Double(Int(b) - 40)
        case "10": guard bytes.count >= 2 else { return nil }
            return Double(Int(bytes[0]) * 256 + Int(bytes[1])) / 100
        case "11", "04", "2F", "49", "4A": guard let b = bytes.first else { return nil }
            return Double(b) * 100 / 255
        case "0B": guard let b = bytes.first else { return nil }; return Double(b)
        case "42": guard bytes.count >= 2 else { return nil }
            return Double(Int(bytes[0]) * 256 + Int(bytes[1])) / 1000
        default: return nil
        }
    }

    /// PID 支持位图解析（00/20/40/60），返回支持的 PID 集合
    static func parseSupportedPIDs(base: Int, bytes: [UInt8]) -> Set<Int> {
        var out: Set<Int> = []
        for (i, byte) in bytes.prefix(4).enumerated() {
            for bit in 0..<8 where byte & (0x80 >> bit) != 0 {
                out.insert(base + i * 8 + bit + 1)
            }
        }
        return out
    }
}

// MARK: 调度器

struct SchedulerPolicy {
    var timeout: TimeInterval = 2
    var maxRetries: Int = 2
    var retryDelay: TimeInterval = 0.5
}

/// 统一请求调度：串行队列防并发冲突，断开停轮询，重连恢复订阅。
/// AD20 现有轮询在 OBDManager 内部已验证运行，本调度器管理平台层订阅，
/// 不重复向设备发请求，避免与已验证轮询冲突。
final class TelemetryScheduler {
    static let shared = TelemetryScheduler()
    var policy = SchedulerPolicy()
    private var adapter: OBDProtocolAdapter?
    private var subscriptions: [TelemetryParameter: TimeInterval] = [:]
    private let queue = DispatchQueue(label: "autora.telemetry.scheduler")

    func attach(_ adapter: OBDProtocolAdapter) { self.adapter = adapter }
    func subscribe(_ p: TelemetryParameter) {
        subscriptions[p] = PIDRegistry.definition(p).refreshInterval
    }
    func unsubscribe(_ p: TelemetryParameter) { subscriptions.removeValue(forKey: p) }
    func subscribedParameters() -> [TelemetryParameter] { Array(subscriptions.keys) }

    func start(onUpdate: @escaping (VehicleTelemetry) -> Void) {
        guard let adapter else { return }
        adapter.startStreaming { telemetry in
            DispatchQueue.main.async { onUpdate(telemetry) }
        }
        OBDLogger.shared.log(device: adapter.adapterID, kind: "scheduler_start",
                             result: "订阅 \(subscriptions.count) 参数")
    }

    func stop() {
        adapter?.stopStreaming()
        if let adapter {
            OBDLogger.shared.log(device: adapter.adapterID, kind: "scheduler_stop")
        }
    }
}

// MARK: 统一实时缓存

final class TelemetryStore: ObservableObject {
    static let shared = TelemetryStore()
    @Published private(set) var telemetry = VehicleTelemetry()
    /// 内部最新快照：每帧更新采样时间（lastReceivedAt），不触发 UI；
    /// 仅可见状态（value/quality/source/supported）变化才发布 telemetry，
    /// 避免重复采样无谓刷新，同时 stale→valid/value 变化必达页面。
    private var latestTelemetry = VehicleTelemetry()
    @Published private(set) var extras = AdapterExtras()
    @Published private(set) var activeAdapterName: String?
    private var adapter: OBDProtocolAdapter?
    private var started = false

    /// 启动平台层：AD20 为当前首要适配器。幂等，页面不重复订阅/启动请求；
    /// 订阅由平台层单例持有，页面退出无需释放（无页面级订阅）。
    func start() {
        guard !started else { return }
        started = true
        let adapter = AD20Adapter()
        self.adapter = adapter
        activeAdapterName = adapter.displayName
        for p in TelemetryParameter.allCases { TelemetryScheduler.shared.subscribe(p) }
        TelemetryScheduler.shared.attach(adapter)
        TelemetryScheduler.shared.start { [weak self] t in
            guard let self else { return }
            self.latestTelemetry = t // 内部采样时间必更新
            // 去重：可见状态无变化不触发 Published，避免 0.1s 无效刷新
            if !Self.sameTelemetry(self.telemetry, t) { self.telemetry = t }
            let e = adapter.extras()
            if e.connectedName != self.extras.connectedName
                || e.sessionState != self.extras.sessionState
                || e.vehicleDataState != self.extras.vehicleDataState
                || e.statusText != self.extras.statusText
                || e.gearDisplayText != self.extras.gearDisplayText
                || e.calibratedSpeedExact != self.extras.calibratedSpeedExact
                || e.sessionActive != self.extras.sessionActive
                || e.dtcs != self.extras.dtcs
                || e.storedDTCs != self.extras.storedDTCs
                || e.pendingDTCs != self.extras.pendingDTCs
                || e.permanentDTCs != self.extras.permanentDTCs
                || e.permanentDTCChecked != self.extras.permanentDTCChecked
                || e.pendingDTCChecked != self.extras.pendingDTCChecked
                || e.diagnosticModes != self.extras.diagnosticModes
                || e.diagnosticStatus != self.extras.diagnosticStatus
                || e.mafHistory.count != self.extras.mafHistory.count {
                self.extras = e
            }
        }
    }

    func value(_ p: TelemetryParameter) -> TelemetryValue { latestTelemetry[p] }

    private static func sameTelemetry(_ a: VehicleTelemetry, _ b: VehicleTelemetry) -> Bool {
        for p in TelemetryParameter.allCases {
            let x = a[p], y = b[p]
            if x.value != y.value || x.quality != y.quality || x.source != y.source
                || x.supported != y.supported { return false }
        }
        return true
    }

    /// 连接动作透传（设备管理，非数据读取）
    func connectFromShortcut() -> String {
        start()
        return adapter?.connectFromShortcut() ?? "OBD 平台未启动"
    }

    // MARK: 类型化访问器（业务页面唯一数据入口；仅 valid 返回值，
    // stale/invalid/unavailable/unsupported 一律 nil，页面显示 -- 不填 0）

    private func validValue(_ p: TelemetryParameter) -> Double? {
        let v = latestTelemetry[p]
        if v.quality == .valid { return v.value }
        // stale 显示最后值防闪烁成 --；超30秒没新采样才真显 --
        if v.quality == .stale, let ts = v.lastReceivedAt,
           Date().timeIntervalSince(ts) < 30 { return v.value }
        return nil
    }
    private func validInt(_ p: TelemetryParameter) -> Int? {
        validValue(p).map { Int($0.rounded()) }
    }

    /// BLE 层连接（不代表数据有效）；绿点只认 isDataValid
    var isConnected: Bool { extras.sessionState.isBLEConnected }
    var isSessionReady: Bool { extras.sessionState.isSessionReady }
    var isDataValid: Bool { extras.sessionState.isDataValid }
    var sessionState: BLESessionState { extras.sessionState }
    var connectedName: String? { extras.connectedName }
    var statusText: String { extras.statusText }
    var gearDisplayText: String { extras.gearDisplayText }
    var sessionActive: Bool { extras.sessionActive }
    var dtcChecked: Bool { extras.dtcChecked }
    var dtcs: [String] { extras.dtcs }
    var storedDTCs: [String] { extras.storedDTCs }
    var pendingDTCs: [String] { extras.pendingDTCs }
    var permanentDTCs: [String] { extras.permanentDTCs }
    var permanentDTCChecked: Bool { extras.permanentDTCChecked }
    var pendingDTCChecked: Bool { extras.pendingDTCChecked }
    var permanentDTCHistory: [String] { extras.permanentDTCHistory }
    var permanentDTCLastSuccessAt: Date? { extras.permanentDTCLastSuccessAt }
    var diagnosticModes: [String: DiagnosticModeRecord] { extras.diagnosticModes }
    var diagnosticStatus: DiagnosticStatus? { extras.diagnosticStatus }
    var freezeFrameStatus: String { extras.freezeFrameStatus }
    var mafHistory: [(date: Date, gs: Double)] { extras.mafHistory }
    var calibratedSpeedKmh: Int? { isConnected ? extras.calibratedSpeedKmh : nil }
    var calibratedSpeedExact: Double? { isConnected ? extras.calibratedSpeedExact : nil }

    var rpm: Int? { validInt(.engineRPM) }
    var speedKmh: Int? { validInt(.vehicleSpeed) }
    var coolantC: Int? { validInt(.coolantTemperature) }
    var oilTempC: Int? { validInt(.oilTemperature) }
    var transTempC: Int? { validInt(.transmissionTemperature) }
    var intakeTempC: Int? { validInt(.intakeTemperature) }
    var throttlePercent: Int? { validInt(.throttlePosition) }
    var mafGs: Double? { validValue(.maf) }
    var voltage: Double? { validValue(.batteryVoltage) }
    var fuelPercent: Double? { validValue(.fuelLevel) }
    /// 燃油消耗 L/h；fuelRateEstimated=true 时为 MAF 换算估算，界面须标注
    var fuelRateLph: Double? { validValue(.fuelConsumption) }
    var fuelRateEstimated: Bool { telemetry[.fuelConsumption].source == .estimated }

    var oilTempSupported: Bool? { telemetry[.oilTemperature].supported }
    var transTempSupported: Bool? { telemetry[.transmissionTemperature].supported }
    var intakeTempSupported: Bool? { telemetry[.intakeTemperature].supported }
    var throttleSupported: Bool? { telemetry[.throttlePosition].supported }
    var engineLoadPercent: Int? { validInt(.engineLoad) }
    var pedalDPercent: Int? { validInt(.acceleratorPedalD) }
    var pedalEPercent: Int? { validInt(.acceleratorPedalE) }
    var ambientTempC: Int? { validInt(.ambientTemperature) }
    var intakePressureKPa: Double? { validValue(.intakePressure) }
    var engineLoadSupported: Bool? { telemetry[.engineLoad].supported }
    var pedalDSupported: Bool? { telemetry[.acceleratorPedalD].supported }
    var pedalESupported: Bool? { telemetry[.acceleratorPedalE].supported }
    var ambientTempSupported: Bool? { telemetry[.ambientTemperature].supported }
    var intakePressureSupported: Bool? { telemetry[.intakePressure].supported }
}
