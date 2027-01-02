import SwiftUI

// APEX · 弯心 —— 全新 OBD 车辆信息 App
// 数据全部来自 TelemetryStore（AD20 已验证协议）与本地行程库，无数据显 --。
@main
struct ApexApp: App {
    init() {
        TelemetryStore.shared.start()
        TripAutoRefresh.shared.start() // 熄火转速归零延迟60秒自动刷新行程
        OBDManager.shared.appDidBecomeActive() // 打开自动连接上次 AD20
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: Int = {
        #if DEBUG
        if let v = ProcessInfo.processInfo.environment["SIM_TAB"],
           let i = Int(v), (0...5).contains(i) { return i }
        #endif
        return 0
    }()
    @State private var showSplash = true
    var body: some View {
        ZStack {
            tabView
            if showSplash {
                SplashView()
                    .transition(.opacity)
                    .zIndex(1)
                    .onAppear {
                        // 开屏约 1 秒淡出；首页在底下正常加载，不阻塞数据
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            withAnimation(.easeOut(duration: 0.3)) { showSplash = false }
                        }
                    }
            }
        }
    }
    // 自定义底栏：6 个 Tab 原生 TabView 会自动折叠成「更多」，老大要求删掉更多、六页直达
    private var tabView: some View {
        // 原生 TabView 液态玻璃（选中胶囊滑动/折射为系统行为）；5 个 Tab 上限，
        // 诊断/详细数据从首页快捷入口进，行程导航居中
        TabView(selection: $tab) {
            HomeView(tab: $tab)
                .tabItem { Label("首页", systemImage: "house") }.tag(0)
            CockpitView()
                .tabItem { Label("驾驶舱", systemImage: "speedometer") }.tag(1)
            NavigationStack { RideNavView() }
                .tabItem { Label("导航", systemImage: "paperplane.fill") }.tag(2)
            TripView()
                .tabItem { Label("行程", systemImage: "map") }.tag(3)
        }
        .tint(DT.accent)
        .onChange(of: tab) { _, newTab in
            // 轮询可见页：导航/行程页非可见参数降频（不改界面）。
            OBDManager.shared.visibleTab = newTab
        }
        .onChange(of: scenePhase) { _, phase in
            // 回前台检查：未连接自动重连，已连接检查 ECU 数据是否过期
            if phase == .active { OBDManager.shared.appDidBecomeActive() }
        }
    }
}


