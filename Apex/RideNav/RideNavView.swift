import SwiftUI

// RIDE_NAV 手机控制页：导航画面在圆屏显示，手机只管进/出模式与状态，
// 不在手机上重复显示箭头/倒计时/车速大数字。
struct RideNavView: View {
    @ObservedObject private var manager = RideNavigationManager.shared
    @ObservedObject private var orbit = OrbitStore.shared

    private var statusText: String {
        if manager.mode != .rideNav { return "未进入导航模式" }
        if orbit.state != .connected { return "导航中 · 圆屏未连接" }
        return "导航中 · 已推送圆屏"
    }
    var body: some View {
        ZStack {
            Color(red: 0.01, green: 0.04, blue: 0.10).ignoresSafeArea()
            VStack(spacing: 20) {
                Spacer()
                Image(systemName: "location.north.line.fill")
                    .font(.system(size: 56)).foregroundStyle(.cyan)
                Text(statusText).font(.headline).foregroundStyle(.white)
                Text("导航画面在圆屏上显示\n手机负责定位与推送")
                    .font(.subheadline).foregroundStyle(.gray)
                    .multilineTextAlignment(.center)
                if manager.mode == .rideNav {
                    Button("结束导航", role: .destructive) { manager.switchMode(.idle) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("进入骑行导航") { manager.switchMode(.rideNav) }
                        .buttonStyle(.borderedProminent).tint(.yellow)
                        .foregroundStyle(.black)
                }
                Spacer()
            }
            .padding()
        }
        .navigationTitle("RIDE NAV")
    }
}
