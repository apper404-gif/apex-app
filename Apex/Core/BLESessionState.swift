import Foundation

/// BLE 四层状态的单一事实源（R2.2）。
/// BLE_CONNECTED ≠ OBD_SESSION_READY ≠ VEHICLE_DATA_RECEIVING ≠ VEHICLE_DATA_VALID。
enum BLESessionState: String, CaseIterable {
    case disconnected
    case scanning
    case connecting
    case bleConnected
    case discoveringServices
    case subscribingNotifications
    case initializingOBD
    case sessionReady
    case receivingData
    case dataValid
    case reconnecting
    case failed

    var isBLEConnected: Bool {
        switch self {
        case .bleConnected, .discoveringServices, .subscribingNotifications,
             .initializingOBD, .sessionReady, .receivingData, .dataValid:
            return true
        case .disconnected, .scanning, .connecting, .reconnecting, .failed:
            return false
        }
    }
    var isSessionReady: Bool {
        self == .sessionReady || self == .receivingData || self == .dataValid
    }
    var isReceivingData: Bool { self == .receivingData || self == .dataValid }
    var isDataValid: Bool { self == .dataValid }

    var uiText: String {
        switch self {
        case .disconnected: return "未连接"
        case .scanning: return "扫描中"
        case .connecting: return "连接中"
        case .bleConnected: return "蓝牙已连接"
        case .discoveringServices, .subscribingNotifications, .initializingOBD:
            return "正在初始化"
        case .sessionReady: return "设备就绪"
        case .receivingData: return "正在读取"
        case .dataValid: return "实时数据正常"
        case .reconnecting: return "重新连接中"
        case .failed: return "连接失败"
        }
    }
}

enum VehicleDataState: String {
    case unavailable
    case receiving
    case valid
    case stale
}

/// 纯值类型状态机：不依赖 CoreBluetooth，可单测模拟事件。
/// 每次连接生成新 Session ID；断开/新连接递增 generation，
/// 旧 Session 的异步回调、队列与探测任务凭 ID/generation 被拒绝。
struct BLESessionMachine {
    private(set) var state: BLESessionState = .disconnected
    private(set) var dataState: VehicleDataState = .unavailable
    private(set) var sessionID: UUID?
    private(set) var peripheralID: UUID?
    private(set) var generation: Int = 0
    private(set) var probeToken: Int?
    private(set) var protocolSwitchCount: Int = 0
    private(set) var reconnectAttempts: Int = 0
    private(set) var reconnectGeneration: Int = 0
    private(set) var lastDataAt: Date?
    private(set) var lastValidDataAt: Date?
    private(set) var manualDisconnect: Bool = false
    /// 被新 Session 取代的旧外设：其迟到断开回调只消费一次，不清新 Session（R2.3）
    private(set) var staleDisconnectPeripheralIDs: [UUID] = []
    /// 字段级 freshness（R2.3）：单字段失效不清除其他字段；0 值采样同样有效
    private(set) var fieldValidAt: [String: Date] = [:]

    static let maxProtocolSwitches = 3
    static let maxReconnectAttempts = 10
    static let reconnectDelays: [Double] = [2, 5, 10, 20, 30]

    private static let legal: [BLESessionState: Set<BLESessionState>] = [
        .disconnected: [.scanning, .connecting, .reconnecting, .failed],
        .scanning: [.disconnected, .connecting, .failed],
        .connecting: [.bleConnected, .disconnected, .reconnecting, .failed],
        .bleConnected: [.discoveringServices, .initializingOBD, .disconnected, .reconnecting, .failed],
        .discoveringServices: [.subscribingNotifications, .initializingOBD, .disconnected, .reconnecting, .failed],
        .subscribingNotifications: [.initializingOBD, .disconnected, .reconnecting, .failed],
        .initializingOBD: [.sessionReady, .disconnected, .reconnecting, .failed],
        .sessionReady: [.receivingData, .initializingOBD, .disconnected, .reconnecting, .failed],
        .receivingData: [.dataValid, .sessionReady, .initializingOBD, .disconnected, .reconnecting, .failed],
        .dataValid: [.receivingData, .sessionReady, .initializingOBD, .disconnected, .reconnecting, .failed],
        .reconnecting: [.scanning, .connecting, .disconnected, .failed],
        .failed: [.scanning, .connecting, .reconnecting, .disconnected],
    ]

    mutating func startScanning() -> Bool {
        guard sessionID == nil else { return false }
        return transition(to: .scanning)
    }

    mutating func stopScanning() {
        if state == .scanning { _ = transition(to: .disconnected) }
    }

    /// 新连接（含切换设备）：旧 Session 立即失效。
    @discardableResult
    mutating func beginConnection(peripheralID: UUID) -> UUID {
        if let old = self.peripheralID, sessionID != nil {
            staleDisconnectPeripheralIDs.append(old)
        }
        generation += 1
        reconnectGeneration += 1
        let id = UUID()
        sessionID = id
        self.peripheralID = peripheralID
        probeToken = nil
        protocolSwitchCount = 0
        dataState = .unavailable
        fieldValidAt = [:]
        lastDataAt = nil
        lastValidDataAt = nil
        fieldValidAt = [:]
        manualDisconnect = false
        state = .connecting
        return id
    }

    /// 状态恢复时外设已连接：同样建立全新 Session。
    @discardableResult
    mutating func restoreConnected(peripheralID: UUID) -> UUID {
        let id = beginConnection(peripheralID: peripheralID)
        state = .bleConnected
        return id
    }

    func isCurrentSession(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return sessionID == id
    }

    /// 旧 Session 迟到断开回调：命中则消费并返回 true，调用方直接忽略。
    mutating func consumeStaleDisconnect(peripheralID: UUID) -> Bool {
        guard let idx = staleDisconnectPeripheralIDs.firstIndex(of: peripheralID) else { return false }
        staleDisconnectPeripheralIDs.remove(at: idx)
        return true
    }

    func accepts(peripheralID: UUID, sessionID: UUID? = nil) -> Bool {
        guard self.peripheralID == peripheralID, self.sessionID != nil else { return false }
        if let sessionID { return self.sessionID == sessionID }
        return true
    }

    mutating func transition(to next: BLESessionState,
                             peripheralID: UUID? = nil,
                             sessionID: UUID? = nil) -> Bool {
        if let peripheralID {
            guard let sessionID, accepts(peripheralID: peripheralID, sessionID: sessionID) else {
                return false
            }
        }
        if state == next { return true }
        guard Self.legal[state]?.contains(next) == true else { return false }
        state = next
        if next == .sessionReady, dataState == .valid || dataState == .receiving {
            dataState = .stale
        }
        return true
    }

    /// 同一 Session 只允许一个探测任务；返回 token，旧 token 失效。
    mutating func beginProbe(sessionID: UUID) -> Int? {
        guard self.sessionID == sessionID, probeToken == nil,
              state.isBLEConnected, !state.isSessionReady else { return nil }
        generation += 1
        probeToken = generation
        return probeToken
    }

    func isProbeCurrent(_ token: Int, sessionID: UUID) -> Bool {
        probeToken == token && self.sessionID == sessionID
    }

    mutating func endProbe(token: Int) {
        if probeToken == token { probeToken = nil }
    }

    /// AD20↔ELM 互跳上限，防无限切换。
    mutating func registerProtocolSwitch() -> Bool {
        protocolSwitchCount += 1
        return protocolSwitchCount <= Self.maxProtocolSwitches
    }

    mutating func resetProtocolSwitches() { protocolSwitchCount = 0 }

    func canWrite(peripheralID: UUID, sessionID: UUID,
                  characteristicBelongsToPeripheral: Bool) -> Bool {
        guard characteristicBelongsToPeripheral,
              accepts(peripheralID: peripheralID, sessionID: sessionID) else { return false }
        switch state {
        case .initializingOBD, .sessionReady, .receivingData, .dataValid:
            return true
        default:
            return false
        }
    }

    func canAcceptNotification(peripheralID: UUID, sessionID: UUID,
                               characteristicMatchesExpected: Bool) -> Bool {
        characteristicMatchesExpected
            && accepts(peripheralID: peripheralID, sessionID: sessionID)
            && state.isBLEConnected
    }

    /// 收到协议有效响应；valid=true 还须字段通过有效性检查（调用方判定）。
    @discardableResult
    mutating func markDataReceived(valid: Bool, at date: Date = Date()) -> Bool {
        guard state.isSessionReady else { return false }
        lastDataAt = date
        if valid {
            lastValidDataAt = date
            dataState = .valid
            state = .dataValid
        } else {
            // 无效响应及时降级，不等 8 秒超时；仍有新鲜字段时保留 dataValid
            if hasFreshField(now: date) {
                // 其他字段仍有效，不清
            } else {
                dataState = .receiving
                if state == .sessionReady || state == .dataValid { state = .receivingData }
            }
        }
        return true
    }

    func hasFreshField(now: Date = Date(), threshold: TimeInterval = 5) -> Bool {
        fieldValidAt.values.contains { now.timeIntervalSince($0) <= threshold }
    }

    func isFieldFresh(_ key: String, now: Date = Date(), threshold: TimeInterval = 5) -> Bool {
        guard let at = fieldValidAt[key] else { return false }
        return now.timeIntervalSince(at) <= threshold
    }

    /// 字段有效采样（含 RPM=0/车速=0：静止/熄火不等于无效）。
    mutating func markFieldValid(_ key: String, at date: Date = Date()) {
        fieldValidAt[key] = date
    }

    /// 字段无效/超时：只降级该字段；无其他新鲜字段时整体退出 dataValid。
    mutating func markFieldInvalid(_ key: String, at date: Date = Date()) {
        fieldValidAt.removeValue(forKey: key)
        guard state == .dataValid, !hasFreshField(now: date) else { return }
        state = .receivingData
        dataState = .stale
    }

    /// 数据超时：实时标识清除，回到设备就绪（历史数据由上层区分）。
    @discardableResult
    mutating func checkDataTimeout(now: Date = Date(), threshold: TimeInterval = 8) -> Bool {
        guard state.isReceivingData, let last = lastValidDataAt ?? lastDataAt,
              now.timeIntervalSince(last) >= threshold else { return false }
        state = .sessionReady
        dataState = .stale
        return true
    }

    /// 断开/失败：Session 失效，旧队列与回调全部作废。
    mutating func disconnect(manual: Bool, willReconnect: Bool) {
        generation += 1
        reconnectGeneration += 1
        sessionID = nil
        peripheralID = nil
        probeToken = nil
        dataState = .unavailable
        fieldValidAt = [:]
        lastDataAt = nil
        lastValidDataAt = nil
        manualDisconnect = manual
        state = willReconnect && !manual ? .reconnecting : .disconnected
    }

    mutating func fail() {
        generation += 1
        reconnectGeneration += 1
        sessionID = nil
        peripheralID = nil
        probeToken = nil
        dataState = .unavailable
        fieldValidAt = [:]
        state = .failed
    }

    /// 蓝牙关/权限收回/不支持/重置：Session 与全部旧任务失效，保留手动断开意图。
    mutating func invalidateForBluetoothUnavailable() {
        generation += 1
        reconnectGeneration += 1
        sessionID = nil
        peripheralID = nil
        probeToken = nil
        dataState = .unavailable
        fieldValidAt = [:]
        lastDataAt = nil
        lastValidDataAt = nil
        state = .disconnected
    }

    /// 安排一次重连：只发 generation 不计数，取消不消耗次数（R2.3）。
    mutating func scheduleReconnect() -> (delay: Double, generation: Int)? {
        guard !manualDisconnect, reconnectAttempts < Self.maxReconnectAttempts else { return nil }
        reconnectGeneration += 1
        if sessionID == nil { state = .reconnecting }
        let delay = Self.reconnectDelays[min(reconnectAttempts, Self.reconnectDelays.count - 1)]
        return (delay, reconnectGeneration)
    }

    func isReconnectCurrent(_ generation: Int) -> Bool {
        generation == reconnectGeneration && !manualDisconnect
    }

    /// 重连任务真正执行时才计数；旧 generation 直接拒绝。
    mutating func noteReconnectFired(generation: Int) -> Bool {
        guard isReconnectCurrent(generation),
              reconnectAttempts < Self.maxReconnectAttempts else { return false }
        reconnectAttempts += 1
        return true
    }

    mutating func cancelReconnect() { reconnectGeneration += 1 }

    /// 退避延迟；手动断开或超上限返回 nil（停止重连）。
    mutating func nextReconnectDelay() -> Double? {
        guard !manualDisconnect, reconnectAttempts < Self.maxReconnectAttempts else { return nil }
        let delay = Self.reconnectDelays[min(reconnectAttempts, Self.reconnectDelays.count - 1)]
        reconnectAttempts += 1
        if sessionID == nil { state = .reconnecting }
        return delay
    }

    mutating func resetReconnect() { reconnectAttempts = 0; reconnectGeneration += 1 }
    mutating func setManualDisconnect(_ value: Bool) { manualDisconnect = value }
}
