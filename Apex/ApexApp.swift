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
    private func tabButton(_ i: Int, _ title: String, _ icon: String) -> some View {
        Button { tab = i } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 19))
                Text(title).font(.system(size: 10))
            }
            .foregroundStyle(tab == i ? DT.accent : .gray)
            .frame(maxWidth: .infinity)
        }
    }
    private var tabView: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch tab {
                case 0: HomeView(tab: $tab)
                case 1: CockpitView()
                case 2: TripView()
                case 3: NavigationStack { RideNavView() }
                case 4: DataView()
                default: DiagnosticsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 0) {
                tabButton(0, "首页", "house")
                tabButton(1, "驾驶舱", "speedometer")
                tabButton(2, "行程", "map")
                tabButton(3, "导航", "location.north.line")
                tabButton(4, "数据", "chart.bar")
                tabButton(5, "诊断", "wrench.and.screwdriver")
            }
            .padding(.horizontal, 6).padding(.vertical, 8)
            .modifier(LiquidGlassBar())
            .padding(.horizontal, 12).padding(.bottom, 6)
        }
        .tint(DT.accent)
        .onChange(of: scenePhase) { _, phase in
            // 回前台检查：未连接自动重连，已连接检查 ECU 数据是否过期
            if phase == .active { OBDManager.shared.appDidBecomeActive() }
        }
    }
}


// iOS 26 原生 Liquid Glass 底栏；iOS 18-25 回退毛玻璃
struct LiquidGlassBar: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
        }
        #else
        content.background(.ultraThinMaterial, in: Capsule())
        #endif
    }
}
