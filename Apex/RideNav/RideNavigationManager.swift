import Foundation

// 统一模式状态机 IDLE / OBD / RIDE_NAV。手动切换优先，自动识别未启用。
// 禁止 BLE 数据包抢占模式：模式只由 switchMode 改变。
@MainActor
final class RideNavigationManager: ObservableObject {
    static let shared = RideNavigationManager()
    @Published private(set) var mode: ApexMode = .idle
    @Published private(set) var navData = RideNavigationData()

    let locationManager = RideLocationManager()
    private var provider: RideNavigationProvider
    private var ble: RideBLETransport?
    private var sessionEnteredAt = Date(timeIntervalSince1970: 0)

    init(provider: RideNavigationProvider = AppleRouteProvider()) {
        self.provider = provider
        provider.onData = { [weak self] data in self?.receive(data) }
        locationManager.onUpdate = { [weak self] in
            guard let self, self.mode == .rideNav,
                  let loc = self.locationManager.location else { return }
            self.provider.updateLocation(loc)
        }
    }
    func attachBLE(_ transport: RideBLETransport) {
        ble = transport
        transport.onReconnect = { [weak self] in
            guard let self else { return }
            // ESP32 重启/重连：先发明确模式命令，再发全量导航状态
            transport.sendModeCommand(self.mode)
            if self.mode == .rideNav { transport.sendNavState(self.navData, force: true) }
        }
    }

    func switchMode(_ target: ApexMode) {
        guard target != mode else { return }
        if mode == .rideNav {
            locationManager.stop()
            provider.stop()
            navData = RideNavigationData()
        }
        mode = target
        sessionEnteredAt = Date()
        ble?.clearPending()
        ble?.sendModeCommand(target)
        if target == .rideNav { locationManager.start() }
    }

    // 只接受比当前更新的数据；非 RIDE_NAV 模式不处理导航数据、不向圆屏发送
    func receive(_ data: RideNavigationData) {
        guard mode == .rideNav else { return }
        // 上一轮会话的迟到数据（时间戳早于本轮进入时刻）丢弃
        guard data.dataTimestamp >= sessionEnteredAt else { return }
        guard data.isNewer(than: navData) || navData.dataTimestamp.timeIntervalSince1970 == 0
        else { return }
        navData = data
        ble?.sendNavState(data)
    }
}
