import SwiftUI

// APEX · 弯心 —— 全新 OBD 车辆信息 App
// 数据全部来自 TelemetryStore（AD20 已验证协议）与本地行程库，无数据显 --。
@main
struct ApexApp: App {
    init() {
        TelemetryStore.shared.start()
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

struct ContentView: View {
    @State private var tab: Int = {
        #if DEBUG
        if let v = ProcessInfo.processInfo.environment["SIM_TAB"],
           let i = Int(v), (0...4).contains(i) { return i }
        #endif
        return 0
    }()
    var body: some View {
        // 原生 TabView：iOS 26 系统自动液态玻璃悬浮胶囊栏
        TabView(selection: $tab) {
            HomeView(tab: $tab)
                .tabItem { Label("首页", systemImage: "house") }.tag(0)
            CockpitView()
                .tabItem { Label("驾驶舱", systemImage: "speedometer") }.tag(1)
            DataView()
                .tabItem { Label("数据", systemImage: "chart.bar") }.tag(2)
            DiagnosticsView()
                .tabItem { Label("诊断", systemImage: "wrench.and.screwdriver") }.tag(3)
            TripView()
                .tabItem { Label("行程", systemImage: "map") }.tag(4)
        }
        .tint(DT.accent)
        .environment(\.font, .system(size: 11, weight: .medium))
    }
}
