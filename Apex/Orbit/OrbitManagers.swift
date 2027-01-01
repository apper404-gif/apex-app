import Foundation
import Combine

// MARK: - ORBIT 状态中枢（独立于 DIRECT OBD，不共享可变状态）
@MainActor
final class OrbitStore: ObservableObject {
    static let shared = OrbitStore()

    @Published var state: OrbitConnectionState = .offline
    @Published var devices: [OrbitDevice] = []
    @Published var connectedDevice: OrbitDevice?
    @Published var status = OrbitStatus()
    @Published var telemetry = OrbitTelemetry()
    @Published var config = OrbitConfig()
    @Published var syncState: OrbitSyncState = .idle
    @Published var failureReason: String?
    @Published var lastConnectedAt: Date?
    @Published var useMock: Bool = true   // 硬件未到货默认 Mock，全程标注模拟
    @Published var autoReconnect: Bool = true
    @Published var logLines: [String] = []

    private var transport: OrbitTransport?
    private var transportGeneration = 0 // 切换 Mock/真实后旧传输回调失效
    private var seq: UInt16 = 0
    private var pendingAck: (seq: UInt16, timeout: DispatchWorkItem)?
    private var pendingReadSeq: UInt16?
    private var pendingWriteConfig: OrbitConfig?
    /// 最近一次设备确认的配置（同步失败回滚基准）
    private(set) var lastSyncedConfig = OrbitConfig()

    private func nextSeq() -> UInt16 {
        seq &+= 1
        if seq == 0 { seq = 1 } // 0 保留给设备主动上报，避免回绕撞号
        return seq
    }

    var isMockActive: Bool { useMock }

    private func makeTransport() -> OrbitTransport {
        if useMock { return OrbitMockPeripheral() }
        let ble = OrbitBLEManager()
        ble.autoReconnect = autoReconnect
        return ble
    }

    private func wire(_ t: OrbitTransport, generation: Int) {
        // RIDE NAV 接线：导航传输层挂同一 transport，状态由下方 onState 转发（不抢占回调）
        let rideBLE = RideBLETransport(transport: t)
        RideNavigationManager.shared.attachBLE(rideBLE)
        t.onState = { [weak self] s in
            Task { @MainActor in
                guard let self, self.transportGeneration == generation else { return }
                self.state = s
                rideBLE.notifyState(s)
                self.log("状态 → \(s.rawValue)")
                if s == .connected {
                    self.lastConnectedAt = Date()
                    self.readDeviceConfig() // 恢复后读设备实际配置，防状态不一致
                }
                if s == .offline || s == .failed {
                    self.status = OrbitStatus(isMock: self.useMock)
                    self.connectedDevice = nil
                    self.pendingAck?.timeout.cancel(); self.pendingAck = nil
                    self.pendingReadSeq = nil
                }
                if s == .reconnecting {
                    // 断连期间旧状态不得冒充实时
                    self.status = OrbitStatus(isMock: self.useMock)
                    self.telemetry.dataReceiving = false
                    self.telemetry.lastDisconnectAt = Date()
                    self.telemetry.disconnectLog.append("断连 \(Date())")
                    if self.telemetry.disconnectLog.count > 50 {
                        self.telemetry.disconnectLog.removeFirst(self.telemetry.disconnectLog.count - 50)
                    }
                    self.pendingAck?.timeout.cancel(); self.pendingAck = nil
                    self.pendingReadSeq = nil
                }
            }
        }
        t.onDevices = { [weak self] list in
            Task { @MainActor in
                guard let self, self.transportGeneration == generation else { return }
                self.devices = list
            }
        }
        t.onFailure = { [weak self] msg in
            Task { @MainActor in
                guard let self, self.transportGeneration == generation else { return }
                self.failureReason = msg; self.log("失败：\(msg)")
            }
        }
        t.onPacket = { [weak self] packet in
            Task { @MainActor in
                guard let self, self.transportGeneration == generation else { return }
                self.handle(packet)
            }
        }
    }

    func startScan() {
        failureReason = nil
        // 切换传输前先断旧连接并摘回调，Mock/真实不串话
        transportGeneration += 1
        if let old = transport {
            old.onState = nil; old.onPacket = nil; old.onDevices = nil; old.onFailure = nil
            old.disconnect()
        }
        devices = []; connectedDevice = nil
        status = OrbitStatus(isMock: useMock)
        let t = makeTransport()
        transport = t
        wire(t, generation: transportGeneration)
        t.startScan()
    }

    func connect(_ device: OrbitDevice) {
        if transport == nil { startScan() }
        connectedDevice = device
        transport?.connect(device)
    }

    func disconnect() {
        transport?.disconnect()
        connectedDevice = nil
        status = OrbitStatus(isMock: useMock)
    }

    // MARK: 配置管理（写入等 ACK、失败码、超时）
    func writeConfig(_ cfg: OrbitConfig) {
        let code = cfg.validate()
        guard code == .ok else {
            syncState = .failed
            failureReason = "参数校验失败，未发送"
            return
        }
        guard state == .connected, transport != nil else {
            syncState = .failed
            failureReason = "未连接，配置未发送（不排队冒充已同步）"
            return
        }
        pendingAck?.timeout.cancel() // 新写入取代旧等待，旧超时失效
        let mySeq = nextSeq()
        syncState = .syncing
        pendingWriteConfig = cfg
        transport?.send(OrbitPacket(type: .configWrite, seq: mySeq, payload: cfg.encoded()))
        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.pendingAck?.seq == mySeq else { return }
                self.pendingAck = nil
                self.syncState = .timeout
                self.log("配置 ACK 超时 seq=\(mySeq)")
            }
        }
        pendingAck = (mySeq, timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
    }

    func readDeviceConfig() {
        let s = nextSeq()
        pendingReadSeq = s
        transport?.send(OrbitPacket(type: .configRead, seq: s))
    }

    private func handle(_ packet: OrbitPacket) {
        switch packet.type {
        case .configAck:
            guard let first = packet.payload.first else { return }
            let code = OrbitErrorCode(rawValue: first) ?? .unknown
            let isWriteAck = pendingAck?.seq == packet.seq
            let isReadAck = pendingReadSeq == packet.seq
            guard isWriteAck || isReadAck else {
                log("忽略迟到/重复 ACK seq=\(packet.seq)")
                return
            }
            if isWriteAck {
                pendingAck?.timeout.cancel()
                pendingAck = nil
                syncState = code == .ok ? .synced : .failed
                if code == .ok, let written = pendingWriteConfig {
                    config = written
                    lastSyncedConfig = written
                    status.lastSyncAt = Date()
                }
                pendingWriteConfig = nil
                if code != .ok {
                    failureReason = "设备拒绝配置：\(code)，已回滚到上次同步配置"
                    config = lastSyncedConfig
                }
            }
            if isReadAck {
                pendingReadSeq = nil
                if code == .ok, packet.payload.count > 1,
                   let cfg = OrbitConfig.decoded(Data(packet.payload.dropFirst())) {
                    config = cfg
                    lastSyncedConfig = cfg
                    status.lastSyncAt = Date()
                    log("已读取设备实际配置")
                }
            }
        case .status:
            let b = [UInt8](packet.payload)
            if b.count >= 4 {
                status.batteryPercent = Int(b[0])
                status.usbPowered = b[1] == 1
                status.charging = b[2] == 1
                status.ad20Connected = b[3] == 1
                status.isMock = useMock
                status.firmwareVersion = connectedDevice?.firmwareVersion
                status.lastSyncAt = Date()
            }
        case .telemetry:
            telemetry.isMock = useMock
            telemetry.dataReceiving = true
        default:
            break
        }
    }

    func log(_ msg: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        logLines.append("[\(f.string(from: Date()))] \(msg)")
        if logLines.count > 200 { logLines.removeFirst(logLines.count - 200) }
    }
}

// MARK: - 配置/遥测/固件管理器（任务书模块划分）
@MainActor
final class OrbitConfigManager: ObservableObject {
    @Published var draft = OrbitConfig()
    func submit(to store: OrbitStore) { store.writeConfig(draft) }
}

@MainActor
final class OrbitTelemetryManager: ObservableObject {
    @Published var telemetry = OrbitTelemetry()
    func refresh(from store: OrbitStore) { telemetry = store.telemetry }
}

/// OTA 状态机：只做界面与状态，不实施真实升级，不模拟成功
enum OrbitOTAState: String {
    case idle = "未开始"
    case checking = "检查升级包"
    case ready = "升级包就绪"
    case transferring = "传输中"
    case verifying = "校验中"
    case success = "升级成功"
    case failed = "升级失败"
    case resumable = "可断点恢复"
}

@MainActor
final class OrbitFirmwareManager: ObservableObject {
    @Published var currentVersion: String?
    @Published var availableVersion: String?   // 无真实升级包时为 nil，界面显 UNKNOWN
    @Published var state: OrbitOTAState = .idle
    @Published var progress: Double = 0
    @Published var failureReason: String?

    func checkForUpdate() {
        state = .checking
        // 当前阶段无真实 OTA 通道：如实回到 idle 并标 UNKNOWN，不模拟有包/成功
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.state = .idle
            self?.availableVersion = nil
            self?.failureReason = "OTA 通道未实施（硬件未到货）"
        }
    }
}
