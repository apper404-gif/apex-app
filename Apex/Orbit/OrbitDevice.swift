import Foundation

// MARK: - ORBIT 数据模型（与 DIRECT OBD 完全分离，不共享可变状态）

enum OrbitConnectionState: String {
    case offline = "离线"
    case scanning = "扫描中"
    case connecting = "连接中"
    case verifying = "身份验证中"
    case connected = "已连接"
    case reconnecting = "重连中"
    case failed = "连接失败"
}

struct OrbitDevice: Identifiable, Equatable {
    var id: String
    var name: String
    var rssi: Int?
    var isMock: Bool
    var protocolVersion: UInt8?
    var firmwareVersion: String?
}

enum OrbitDisplayMode: String, CaseIterable, Codable {
    case daily = "日常模式"
    case performance = "性能模式"
    case track = "赛道模式"
}

enum OrbitDriveMode: String, CaseIterable, Codable {
    case comfort = "舒适"
    case sport = "运动"
    case track = "赛道"
}

struct OrbitConfig: Equatable, Codable {
    var displayMode: OrbitDisplayMode = .daily
    var brightness: Int = 70          // 10...100
    var autoSleepSeconds: Int = 60    // 0=不息屏, 15...600
    var showParameters: [String] = ["转速", "车速", "挡位"]
    var shiftAlertEnabled: Bool = true
    var driveMode: OrbitDriveMode = .sport
    var shiftRPMThreshold: Int = 5500 // 2000...8000
    var soundEnabled: Bool = true
    var soundVolume: Int = 60         // 0...100

    /// 参数校验：未经校验的配置禁止发送
    func validate() -> OrbitErrorCode {
        guard (10...100).contains(brightness) else { return .invalidParameter }
        guard autoSleepSeconds == 0 || (15...600).contains(autoSleepSeconds) else { return .invalidParameter }
        guard (2000...8000).contains(shiftRPMThreshold) else { return .invalidParameter }
        guard (0...100).contains(soundVolume) else { return .invalidParameter }
        guard !showParameters.isEmpty, showParameters.count <= 6 else { return .invalidParameter }
        guard Set(showParameters).count == showParameters.count else { return .invalidParameter }
        guard showParameters.allSatisfy({ OrbitParameterCatalog.all.contains($0) }) else { return .invalidParameter }
        return .ok
    }

    func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
    static func decoded(_ d: Data) -> OrbitConfig? { try? JSONDecoder().decode(OrbitConfig.self, from: d) }
}

/// 圆屏可显示参数目录（多选编辑与配置校验共用单一来源）
enum OrbitParameterCatalog {
    static let all = ["转速", "车速", "挡位", "油温", "水温", "变速箱温",
                      "节气门", "负荷", "踏板", "空气流量", "电压", "油量"]
}

struct OrbitStatus: Equatable {
    var ad20Connected: Bool?
    var batteryPercent: Int?
    var usbPowered: Bool?
    var charging: Bool?
    var firmwareVersion: String?
    var lastSyncAt: Date?
    var isMock: Bool = false
}

struct OrbitTelemetry: Equatable {
    var packetLossPercent: Double?
    var latencyMs: Double?
    var dataReceiving: Bool?
    var lastDisconnectAt: Date?
    var disconnectLog: [String] = []
    var faultLog: [String] = []
    var isMock: Bool = false
}

enum OrbitSyncState: String {
    case idle = "未同步"
    case syncing = "同步中"
    case synced = "已同步"
    case failed = "同步失败"
    case timeout = "同步超时"
}
