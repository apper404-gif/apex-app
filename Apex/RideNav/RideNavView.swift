import SwiftUI

// RIDE_NAV 独立页面：V2 定版视觉（深空蓝/黄路线/大数字），数据全由 RideNavigationData 驱动。
// 红绿灯倒计时无数据源：显 --，不模拟。unavailable 显 --，不转 0。
struct RideNavView: View {
    @ObservedObject private var manager = RideNavigationManager.shared
    @ObservedObject private var orbit = OrbitStore.shared

    private var statusText: String {
        if manager.mode != .rideNav { return "未进入导航模式" }
        if orbit.state != .connected { return "圆屏未连接（BLE \(orbit.state.rawValue)）" }
        let d = manager.navData
        if d.currentSpeedKmh.availability == .unavailable { return "等待 GPS 定位" }
        if d.currentSpeedKmh.availability == .stale { return "GPS 信号弱，数据过期" }
        if d.remainingDistanceM.availability == .unavailable { return "已定位，等待导航路线" }
        return "导航中"
    }
    private var turnText: String {
        let f = manager.navData.distanceToNextTurnM
        guard f.availability != .unavailable, let v = f.value else { return "--" }
        let base = "距下个转向 \(Int(v.rounded())) m"
        return f.availability == .stale ? base + "（数据过期）" : base
    }
    private func text(_ f: RideField<Double>, _ fmt: String) -> String {
        guard f.availability != .unavailable, let v = f.value else { return "--" }
        return String(format: fmt, v)
    }
    var body: some View {
        ZStack {
            Color(red: 0.01, green: 0.04, blue: 0.10).ignoresSafeArea()
            VStack(spacing: 18) {
                Text(statusText).font(.headline).foregroundStyle(.cyan)
                HStack(alignment: .center, spacing: 16) {
                    ZStack {
                        Circle().fill(Color.gray.opacity(0.35)).frame(width: 92, height: 92)
                        Image(systemName: "arrow.up").font(.system(size: 40, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    Text("--").font(.system(size: 84, weight: .heavy)).foregroundStyle(.white)
                }
                Text("红绿灯倒计时暂无数据源").font(.caption).foregroundStyle(.gray)
                HStack(spacing: 28) {
                    VStack {
                        Text(text(manager.navData.currentSpeedKmh, "%.0f"))
                            .font(.system(size: 40, weight: .bold)).foregroundStyle(.white)
                        Text("km/h").font(.caption).foregroundStyle(.gray)
                    }
                    VStack {
                        Text(text(manager.navData.headingDeg, "%.0f°"))
                            .font(.system(size: 40, weight: .bold)).foregroundStyle(.white)
                        Text("航向").font(.caption).foregroundStyle(.gray)
                    }
                }
                Text(turnText)
                    .font(.title2.bold()).foregroundStyle(.white)
                Text("剩余 \(text(manager.navData.remainingDistanceM, "%.0f")) m")
                    .foregroundStyle(.gray)
                if manager.mode == .rideNav {
                    Button("结束导航", role: .destructive) { manager.switchMode(.idle) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("进入骑行导航") { manager.switchMode(.rideNav) }
                        .buttonStyle(.borderedProminent)
                }
            }.padding()
        }
        .navigationTitle("RIDE NAV")
    }
}
