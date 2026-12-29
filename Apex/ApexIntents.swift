import AppIntents
import UIKit

/// 快捷指令动作「连接OBD」（老大定：CarPlay 连接唤醒，不打开 App 界面）。
///
/// 用法：快捷指令 → 自动化 → CarPlay 连接时 → 运行含本动作的快捷指令。
/// openAppWhenRun = false，系统在后台拉起 APEX 进程执行，不弹界面；
/// 即使 App 被上滑杀掉，意图也能后台启动进程（这点比蓝牙状态恢复强）。
/// 连接走 OBDManager.connectFromShortcut()：挂 pending connect，
/// AD20 未通电时请求由系统挂起，通电广播后自动连上；
/// 连上后 bluetooth-central 后台模式 + 状态恢复标识保持连接与轮询，
/// 熄火转速归零的 TripAutoRefresh 在后台延迟 60 秒刷新行程。
struct ConnectOBDIntent: AppIntent {
    static var title: LocalizedStringResource = "连接OBD"
    static var description = IntentDescription(
        "后台连接上次的 OBD 设备（AD20），不打开 APEX 界面。适合放在「CarPlay 连接时」自动化里，上车自动连。")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // 后台保活断言：给连接等待留时间，系统回收前尽量完成
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "apex.connect-obd") {
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
        }
        defer {
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
        }

        // 确保数据链与熄火自动刷新已启动（后台拉起时 App init 已跑，这里幂等补启）
        TelemetryStore.shared.start()
        TripAutoRefresh.shared.start()

        let obd = OBDManager.shared
        let first = obd.connectFromShortcut()
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "apex.obdLastIntentAt")

        // 已连接直接回报；未连接等最多约 20 秒看能不能连上并读到转速，
        // 等不到也如实回报 pending 状态（通电后系统会自动连，不用再触发）
        if obd.connectedName == nil {
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if obd.connectedName != nil { break }
            }
        }
        let result: String
        if let name = obd.connectedName {
            result = obd.rpm != nil
                ? "OBD 已连接：\(name)，转速 \(obd.rpm!) rpm"
                : "OBD 已连接：\(name)，等待发动机数据"
        } else {
            result = first
        }
        UserDefaults.standard.set(result, forKey: "apex.obdLastIntentResult")
        return .result(dialog: IntentDialog(stringLiteral: result))
    }
}

/// 让「连接OBD」出现在快捷指令 App 的 APEX 动作列表与 Siri 建议里
struct ApexShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ConnectOBDIntent(),
            phrases: [
                "用 \(.applicationName) 连接OBD",
                "\(.applicationName) 连接OBD"
            ],
            shortTitle: "连接OBD",
            systemImageName: "antenna.radiowaves.left.and.right"
        )
    }
}
