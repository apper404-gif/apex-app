import Foundation

// 导航 BLE 发送：复用 OrbitTransport/OrbitPacket，不改 OBD 包定义。
// 模式切换走明确 modeCommand 命令，ESP32 不得凭数据包推断模式。
final class RideBLETransport {
    private let transport: OrbitTransport
    // seq 分区：导航包用 0x8000 起，避开 OrbitStore 从低位递增的 config seq
    private var seq: UInt16 = 0x8000
    private(set) var lastSentAt: Date?
    private(set) var connected = false
    var minInterval: TimeInterval = 0.5   // 2Hz
    var onReconnect: (() -> Void)?

    init(transport: OrbitTransport) {
        self.transport = transport
        // 不赋值 transport.onState：该回调归 OrbitStore 所有，抢占会互相覆盖。
        // 连接状态由持有方转发到 notifyState。
    }
    func notifyState(_ state: OrbitConnectionState) {
        let nowConnected = state == .connected
        if nowConnected && !connected { onReconnect?() }
        connected = nowConnected
    }

    private func nextSeq() -> UInt16 { seq &+= 1; return seq }

    private var modeRetry: DispatchWorkItem?
    // 无 ACK 协议：模式命令连发 3 次（0/0.3/0.9s），新命令取消旧重发
    func sendModeCommand(_ mode: ApexMode) {
        modeRetry?.cancel()
        let packet = { OrbitPacket(type: .modeCommand, seq: self.nextSeq(),
                                   payload: Data([mode.rawValue])) }
        transport.send(packet())
        for delay in [0.3, 0.9] {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.transport.send(packet())
            }
            modeRetry = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }
    func clearPending() { pending = nil }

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
