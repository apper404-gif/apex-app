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

    func startScan() {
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
        onState?(.connecting)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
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
                    self?.connected = false
                    self?.onState?(.reconnecting)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        self?.connected = true
                        self?.onState?(.connected)
                        self?.pushStatus()
                    }
                }
            }
        }
    }
    func disconnect() { connected = false; onState?(.offline) }

    func send(_ packet: OrbitPacket) {
        guard connected else { return }
        if scenario == .timeout { return } // 不回 ACK，触发上层超时
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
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
    private(set) var lastConnectedAt: Date?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func startScan() {
        guard central.state == .poweredOn else { onFailure?("蓝牙未开启"); return }
        onState?(.scanning)
        // 身份靠服务 UUID 识别，不只凭广播名称
        central.scanForPeripherals(withServices: [OrbitGATTProfile.service])
    }
    func stopScan() { central.stopScan() }

    func connect(_ device: OrbitDevice) {
        guard let entry = discovered.first(where: { $0.key.uuidString == device.id }) else {
            onFailure?("设备不在扫描结果中"); onState?(.failed); return
        }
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
        autoReconnect = false
        if let p = peripheral { central.cancelPeripheralConnection(p) }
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
        if central.state != .poweredOn { onState?(.offline) }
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
        connectTimeout?.cancel()
        onState?(.verifying)
        peripheral.discoverServices([OrbitGATTProfile.service])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        onFailure?(error?.localizedDescription ?? "连接失败")
        onState?(.failed)
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        characteristics = [:]
        if autoReconnect {
            onState?(.reconnecting)
            central.connect(peripheral) // pending connect，等设备回来
        } else {
            onState?(.offline)
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = peripheral.services?.first(where: { $0.uuid == OrbitGATTProfile.service }) else {
            onFailure?("未找到 ORBIT 服务，身份验证失败")
            onState?(.failed)
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics(OrbitGATTProfile.allCharacteristics, for: svc)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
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
        guard let data = characteristic.value else { return }
        switch OrbitPacket.decode(data) {
        case .success(let packet):
            if characteristic.uuid == OrbitGATTProfile.deviceInfo {
                lastConnectedAt = Date()
                onState?(.connected)
            }
            onPacket?(packet)
        case .failure(let code):
            onFailure?("数据包校验失败：\(code)")
        }
    }
}
