import Foundation

// 导航 BLE 发送：复用 OrbitTransport/OrbitPacket，不改 OBD 包定义。
// 模式切换走明确 modeCommand 命令，ESP32 不得凭数据包推断模式。
final class RideBLETransport {
    private let transport: OrbitTransport
    private var seq: UInt16 = 0
    private(set) var lastSentAt: Date?
    private(set) var connected = false
    var minInterval: TimeInterval = 0.5   // 2Hz
    var onReconnect: (() -> Void)?

    init(transport: OrbitTransport) {
        self.transport = transport
        let prev = transport.onState
        transport.onState = { [weak self] state in
            prev?(state)
            guard let self else { return }
            let nowConnected = state == .connected
            if nowConnected && !self.connected { self.onReconnect?() }
            self.connected = nowConnected
        }
    }

    private func nextSeq() -> UInt16 { seq &+= 1; return seq }

    func sendModeCommand(_ mode: ApexMode) {
        transport.send(OrbitPacket(type: .modeCommand, seq: nextSeq(),
                                   payload: Data([mode.rawValue])))
    }

    // 频率控制：间隔内只保留最新一份，force 用于重连全量恢复
    private var pending: RideNavigationData?
    func sendNavState(_ data: RideNavigationData, force: Bool = false) {
        if !force, let last = lastSentAt, Date().timeIntervalSince(last) < minInterval {
            pending = data; return
        }
        pending = nil
        lastSentAt = Date()
        transport.send(OrbitPacket(type: .navState, seq: nextSeq(),
                                   payload: Self.encode(data)))
    }
    func flushPending() {
        if let pending { sendNavState(pending, force: true) }
    }

    // payload: mode(1) flags(1) speedKmh*10(2LE) heading*10(2LE) turn(1)
    // distToTurnM(4LE) remainingM(4LE) etaEpoch(4LE) progressPermille(2LE)
    // trafficLightSec(2LE, 0xFFFF=unavailable) timestamp(4LE)
    static func encode(_ d: RideNavigationData) -> Data {
        var flags: UInt8 = 0
        func bit(_ i: Int, _ ok: Bool) { if ok { flags |= 1 << i } }
        bit(0, d.currentSpeedKmh.availability == .available)
        bit(1, d.headingDeg.availability == .available)
        bit(2, d.nextTurnDirection.availability == .available)
        bit(3, d.distanceToNextTurnM.availability == .available)
        bit(4, d.remainingDistanceM.availability == .available)
        bit(5, d.estimatedArrivalTime.availability == .available)
        bit(6, d.routeProgress.availability == .available)
        bit(7, d.trafficLightCountdownSec.availability == .available)
        var out = Data([ApexMode.rideNav.rawValue, flags])
        func u16(_ v: UInt16) { out.append(UInt8(v & 0xFF)); out.append(UInt8(v >> 8)) }
        func u32(_ v: UInt32) { for i in 0..<4 { out.append(UInt8((v >> (8 * i)) & 0xFF)) } }
        u16(UInt16(clamping: Int((d.currentSpeedKmh.value ?? 0) * 10)))
        u16(UInt16(clamping: Int((d.headingDeg.value ?? 0) * 10)))
        out.append((d.nextTurnDirection.value ?? .unknown).rawValue)
        u32(UInt32(clamping: Int(d.distanceToNextTurnM.value ?? 0)))
        u32(UInt32(clamping: Int(d.remainingDistanceM.value ?? 0)))
        u32(UInt32(clamping: Int(d.estimatedArrivalTime.value?.timeIntervalSince1970 ?? 0)))
        u16(UInt16(clamping: Int((d.routeProgress.value ?? 0) * 1000)))
        u16(d.trafficLightCountdownSec.value.map { UInt16(clamping: $0) } ?? 0xFFFF)
        u32(UInt32(clamping: Int(d.dataTimestamp.timeIntervalSince1970)))
        return out
    }
}
