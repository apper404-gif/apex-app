import Foundation
import CoreBluetooth

// MARK: - 传输抽象：Mock 与真实 CoreBluetooth 无侵入替换
protocol OrbitTransport: AnyObject {
    var onState: ((OrbitConnectionState) -> Void)? { get set }
    var onPacket: ((OrbitPacket) -> Void)? { get set }
    var onDevices: (([OrbitDevice]) -> Void)? { get set }
    var onFailure: ((String) -> Void)? { get set }
    func startScan()
    func stopScan()
    func connect(_ device: OrbitDevice)
    func disconnect()
    func send(_ packet: OrbitPacket)
}

// MARK: - Mock Peripheral（硬件未到货；数据全程标注模拟）
final class OrbitMockPeripheral: OrbitTransport {
    var onState: ((OrbitConnectionState) -> Void)?
    var onPacket: ((OrbitPacket) -> Void)?
    var onDevices: (([OrbitDevice]) -> Void)?
    var onFailure: ((String) -> Void)?

    enum Scenario { case normal, timeout, errorVersion, dropConnection }
    var scenario: Scenario = .normal
    private(set) var deviceConfig = OrbitConfig()
    private var connected = false
    private var generation = 0 // 断开后迟到回调失效，防旧会话污染

    func startScan() {
        wantScan = true
        onState?(.scanning)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.onDevices?([OrbitDevice(id: "mock-orbit-1", name: "APEX ORBIT（模拟）",
                                           rssi: -52, isMock: true,
                                           protocolVersion: OrbitGATTProfile.protocolVersion,
                                           firmwareVersion: "0.0.0-mock")])
        }
    }
    func stopScan() {}
    func connect(_ device: OrbitDevice) {
        manualDisconnect = false
        generation += 1
        let gen = generation
        onState?(.connecting)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.generation == gen else { return }
            if self.scenario == .errorVersion {
                self.onFailure?("协议版本不匹配（模拟）")
                self.onState?(.failed)
                return
            }
            self.connected = true
            self.onState?(.connected)
            self.pushStatus()
            if self.scenario == .dropConnection {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.generation == gen else { return }
                    self.connected = false
                    self.onState?(.reconnecting)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        guard let self, self.generation == gen else { return }
                        self.connected = true
                        self.onState?(.connected)
                        self.pushStatus()
                    }
                }
            }
        }
    }
    func disconnect() { manualDisconnect = true; wantScan = false; generation += 1; connected = false; onState?(.offline) }

    /// 蓝牙状态模拟（第三轮恢复测试）：与真实管理器相同语义
    enum BluetoothState { case poweredOn, poweredOff, unauthorized, unsupported, resetting, unknown }
    private var wantScan = false
    private var manualDisconnect = false
    func simulateBluetoothState(_ state: BluetoothState) {
        switch state {
        case .poweredOn:
            if wantScan, !manualDisconnect, !connected { startScan() }
        case .poweredOff, .resetting:
            generation += 1; connected = false
            onFailure?(state == .poweredOff ? "蓝牙已关闭，请在系统设置中开启蓝牙" : "蓝牙正在重置，等待恢复")
            onState?(.offline)
        case .unauthorized:
            generation += 1; connected = false
            onFailure?("蓝牙权限未授权，请在系统设置中允许 APEX 使用蓝牙")
            onState?(.failed)
        case .unsupported:
            generation += 1; connected = false
            onFailure?("此设备不支持蓝牙 LE")
            onState?(.failed)
        case .unknown:
            onState?(.offline)
        }
    }

    func send(_ packet: OrbitPacket) {
        guard connected else { return }
        if scenario == .timeout { return } // 不回 ACK，触发上层超时
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.generation == gen, self.connected else { return }
            switch packet.type {
            case .configWrite:
                if let cfg = OrbitConfig.decoded(packet.payload) {
                    let code = cfg.validate()
                    if code == .ok { self.deviceConfig = cfg }
                    self.onPacket?(OrbitPacket(type: .configAck, seq: packet.seq,
                                               payload: Data([code.rawValue])))
                }
            case .configRead:
                self.onPacket?(OrbitPacket(type: .configAck, seq: packet.seq,
                                           payload: Data([OrbitErrorCode.ok.rawValue]) + self.deviceConfig.encoded()))
            default:
                self.onPacket?(OrbitPacket(type: .status, seq: packet.seq,
                                           payload: Data([OrbitErrorCode.ok.rawValue])))
            }
        }
    }

    private func pushStatus() {
        // 模拟状态包：电量76 USB供电 充电中 AD20已连接（模拟数据）
        onPacket?(OrbitPacket(type: .status, seq: 0, payload: Data([76, 1, 1, 1])))
    }
}

// MARK: - 真实 CoreBluetooth 管理器骨架（与 DIRECT OBD 完全分离，独立 CBCentralManager）
final class OrbitBLEManager: NSObject, OrbitTransport {
    var onState: ((OrbitConnectionState) -> Void)?
    var onPacket: ((OrbitPacket) -> Void)?
    var onDevices: (([OrbitDevice]) -> Void)?
    var onFailure: ((String) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var discovered: [UUID: (CBPeripheral, Int)] = [:]
    private var connectTimeout: DispatchWorkItem?
    var autoReconnect = true
    private var manualDisconnect = false
    private var wantScan = false      // 用户进入 ORBIT 页请求扫描，蓝牙恢复后自动续扫
    private var isScanning = false    // 防重复扫描任务
    private var isConnectingOrConnected = false // 防重复创建连接
    /// 状态恢复标识预留（启用需 App 入口配合，见 docs/08，未擅改公共入口）
    static let restoreIdentifier = "com.afu.apex.orbit-central"
    private(set) var lastConnectedAt: Date?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func startScan() {
        wantScan = true
        guard central.state == .poweredOn else {
            // 蓝牙未就绪：保留 wantScan，poweredOn 时自动恢复扫描
            onFailure?(Self.stateMessage(central.state))
            onState?(.offline)
            return
        }
        guard !isScanning, !isConnectingOrConnected else { return } // 防重复扫描/连接中扫描
        isScanning = true
        onState?(.scanning)
        // 身份靠服务 UUID 识别，不只凭广播名称
        central.scanForPeripherals(withServices: [OrbitGATTProfile.service])
    }
    func stopScan() { wantScan = false; isScanning = false; central.stopScan() }

    static func stateMessage(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOff: return "蓝牙已关闭，请在系统设置中开启蓝牙"
        case .unauthorized: return "蓝牙权限未授权，请在系统设置中允许 APEX 使用蓝牙"
        case .unsupported: return "此设备不支持蓝牙 LE"
        case .resetting: return "蓝牙正在重置，等待恢复"
        case .unknown: return "蓝牙状态未知，等待系统确认"
        case .poweredOn: return "蓝牙已开启"
        @unknown default: return "蓝牙状态未知，等待系统确认"
        }
    }

    /// 蓝牙状态变化统一处理（第三轮恢复机制）
    private func handleCentralState(_ state: CBManagerState) {
        switch state {
        case .poweredOn:
            // 恢复扫描：用户此前请求过扫描、未主动断开、当前无连接时才续扫
            if wantScan, !manualDisconnect, !isConnectingOrConnected { startScan() }
        case .poweredOff, .resetting:
            // 清理无效/临时连接状态，等待恢复；保留 wantScan 以便 poweredOn 续扫
            connectTimeout?.cancel(); connectTimeout = nil
            isScanning = false
            isConnectingOrConnected = false
            peripheral = nil; characteristics = [:]; discovered = [:]
            onFailure?(Self.stateMessage(state))
            onState?(.offline)
        case .unauthorized, .unsupported:
            connectTimeout?.cancel(); connectTimeout = nil
            isScanning = false
            isConnectingOrConnected = false
            peripheral = nil; characteristics = [:]
            onFailure?(Self.stateMessage(state))
            onState?(.failed)
        case .unknown:
            // 不显示虚假连接成功
            onState?(.offline)
        @unknown default:
            onState?(.offline)
        }
    }

    func connect(_ device: OrbitDevice) {
        guard let entry = discovered.first(where: { $0.key.uuidString == device.id }) else {
            onFailure?("设备不在扫描结果中"); onState?(.failed); return
        }
        guard !isConnectingOrConnected else { return } // 防重复创建连接
        manualDisconnect = false
        isConnectingOrConnected = true
        isScanning = false
        central.stopScan()
        onState?(.connecting)
        peripheral = entry.value.0
        peripheral?.delegate = self
        central.connect(entry.value.0)
        let timeout = DispatchWorkItem { [weak self] in
            self?.onFailure?("连接超时")
            self?.onState?(.failed)
            if let p = self?.peripheral { self?.central.cancelPeripheralConnection(p) }
        }
        connectTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)
    }

    func disconnect() {
        manualDisconnect = true
        wantScan = false // 用户主动断开后不得自动重连/续扫
        isConnectingOrConnected = false
        connectTimeout?.cancel(); connectTimeout = nil
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil; characteristics = [:]
        onState?(.offline)
    }

    func send(_ packet: OrbitPacket) {
        guard let p = peripheral else { return }
        let target: CBUUID = packet.type == .configWrite || packet.type == .configRead
            ? OrbitGATTProfile.configWrite : OrbitGATTProfile.commandWrite
        guard let ch = characteristics[target] else { onFailure?("特征未就绪"); return }
        p.writeValue(packet.encode(), for: ch, type: .withResponse)
    }
}

extension OrbitBLEManager: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        handleCentralState(central.state)
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        discovered[peripheral.identifier] = (peripheral, RSSI.intValue)
        let list = discovered.map { id, v in
            OrbitDevice(id: id.uuidString, name: v.0.name ?? "ORBIT", rssi: v.1, isMock: false)
        }
        onDevices?(list)
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return } // 旧会话回调不污染
        connectTimeout?.cancel(); connectTimeout = nil
        onState?(.verifying)
        peripheral.discoverServices([OrbitGATTProfile.service])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        connectTimeout?.cancel(); connectTimeout = nil
        isConnectingOrConnected = false
        onFailure?(error?.localizedDescription ?? "连接失败")
        onState?(.failed)
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        connectTimeout?.cancel(); connectTimeout = nil
        characteristics = [:]
        if autoReconnect && !manualDisconnect {
            onState?(.reconnecting)
            central.connect(peripheral) // pending connect，等设备回来
        } else {
            isConnectingOrConnected = false
            onState?(.offline)
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard let svc = peripheral.services?.first(where: { $0.uuid == OrbitGATTProfile.service }) else {
            onFailure?("未找到 ORBIT 服务，身份验证失败")
            onState?(.failed)
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics(OrbitGATTProfile.allCharacteristics, for: svc)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral else { return }
        for ch in service.characteristics ?? [] {
            characteristics[ch.uuid] = ch
            if ch.properties.contains(.notify) { peripheral.setNotifyValue(true, for: ch) }
        }
        // 读取 Device Information 验证协议版本后才算连接成功
        if let ch = characteristics[OrbitGATTProfile.deviceInfo] {
            peripheral.readValue(for: ch)
        } else {
            onFailure?("缺少 Device Information 特征")
            onState?(.failed)
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if let error { onFailure?("特征读取失败：\(error.localizedDescription)"); return }
        guard let data = characteristic.value else { return }
        switch OrbitPacket.decode(data) {
        case .success(let packet):
            if characteristic.uuid == OrbitGATTProfile.deviceInfo {
                guard packet.type == .deviceInfo else {
                    onFailure?("Device Information 类型不符，身份验证失败")
                    onState?(.failed)
                    central.cancelPeripheralConnection(peripheral)
                    return
                }
                lastConnectedAt = Date()
                onState?(.connected)
            }
            onPacket?(packet)
        case .failure(let code):
            onFailure?("数据包校验失败：\(code)")
        }
    }
}

extension OrbitBLEManager {
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if let error { onFailure?("写入失败：\(error.localizedDescription)") }
    }
}
