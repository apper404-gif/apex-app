import Foundation
import Combine
import UIKit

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

    private var offCandidateTask: Task<Void, Never>?
    private func handle(rpm: Double?) {
        guard let rpm else {
            // 熄火时 AD20 常先断连、等不到转速=0 的采样：已打火状态下数据消失，
            // 10秒内没恢复转速>0 就判定熄火（停车记录+行程拉取）
            if engineWasRunning, offCandidateTask == nil {
                offCandidateTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard !Task.isCancelled, let self, self.engineWasRunning else { return }
                    self.offCandidateTask = nil
                    self.handle(rpm: 0)
                }
            }
            return
        }
        if rpm > 0 { offCandidateTask?.cancel(); offCandidateTask = nil }
        if rpm > 0 {
            engineWasRunning = true
            // 延迟期间重新打火：取消待执行的自动刷新
            pendingTask?.cancel()
            pendingTask = nil
        } else if rpm == 0, engineWasRunning {
            engineWasRunning = false // 一次熄火只触发一次
            // 停车记录（老大定）：以熄火为准，立即记 GPS 位置+时间
            Task { @MainActor in ParkingStore.shared.recordOnEngineOff() }
            pendingTask?.cancel()
            pendingTask = Task { [weak self] in
                // 后台保活断言：熄火时 App 多在后台（CarPlay 意图唤醒连接），
                // 申请后台时间把 60 秒等待 + 刷新跑完；系统仍可能回收，
                // 回收后下次打开/下次熄火会再刷，不丢数据（行程在安吉星侧）。
                var bgTask: UIBackgroundTaskIdentifier = .invalid
                await MainActor.run {
                    bgTask = UIApplication.shared.beginBackgroundTask(withName: "apex.trip-auto-refresh") {
                        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
                    }
                }
                defer {
                    if bgTask != .invalid {
                        Task { @MainActor in UIApplication.shared.endBackgroundTask(bgTask) }
                    }
                }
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
