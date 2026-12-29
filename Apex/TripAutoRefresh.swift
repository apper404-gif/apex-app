import Foundation
import Combine

/// 行程自动刷新（老大定）：发动机转速从 >0 变 0（熄火）后延迟约 60 秒
/// 自动刷新安吉星行程一次，等安吉星把本趟行程上传完再拉。
/// 防重复：一次熄火只触发一次，必须再次打火（转速 >0）后下次熄火才再触发；
/// 延迟期间重新打火取消本次。手动按钮/下拉刷新不受影响。
final class TripAutoRefresh: ObservableObject {
    static let shared = TripAutoRefresh()
    private var cancellable: AnyCancellable?
    private var pendingTask: Task<Void, Never>?
    /// 是否处于「已打火」状态：见过转速 >0 才允许下一次熄火触发
    private var engineWasRunning = false
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        cancellable = TelemetryStore.shared.$telemetry
            .map { t -> Double? in let v = t[.engineRPM]; return v.quality == .valid ? v.value : nil }
            .removeDuplicates()
            .sink { [weak self] rpm in
                self?.handle(rpm: rpm)
            }
    }

    private func handle(rpm: Double?) {
        guard let rpm else { return } // 无数据（断连等）不判定熄火
        if rpm > 0 {
            engineWasRunning = true
            // 延迟期间重新打火：取消待执行的自动刷新
            pendingTask?.cancel()
            pendingTask = nil
        } else if rpm == 0, engineWasRunning {
            engineWasRunning = false // 一次熄火只触发一次
            pendingTask?.cancel()
            pendingTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 60_000_000_000) // 等安吉星上传
                guard !Task.isCancelled else { return }
                await self?.refreshOnce()
            }
        }
    }

    @MainActor
    private func refreshOnce() async {
        pendingTask = nil
        guard TrailCredentials.load() != nil else { return }
        let migration = TripMigrationService.shared
        guard !migration.migrating else { return }
        await migration.migrateIfNeeded(force: true)
        if migration.statusText?.contains("迁移完成") == true {
            UserDefaults.standard.set(Date().timeIntervalSince1970,
                                      forKey: "apex.trailLastSuccessAt")
        }
    }
}
