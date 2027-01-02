import XCTest

/// R3.1 PollingScheduler 长程公平性测试。
///
/// 不是只看 select 返回列表：harness 按串行队列逐个执行批次内请求，
/// 计入每请求实际耗时/超时、0.05 秒 Timer 量化（队列排空后下一拍
/// 才再次 select），并统计执行次数、超时次数、跳过拍数、最长间隔。
/// 本地 Linux 无 Xcode 时本文件未执行，结果以等价仿真脚本为准，
/// XCTest 本身记 UNKNOWN，不得虚报 PASS。
final class PollingFairnessTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private struct Metrics {
        var counts: [PollingTask: Int] = [:]
        var timeouts: [PollingTask: Int] = [:]
        var maxGap: [PollingTask: TimeInterval] = [:]
        var skippedTicks = 0
        var rounds = 0
        func count(_ task: PollingTask) -> Int { counts[task] ?? 0 }
        func hz(_ task: PollingTask, seconds: TimeInterval) -> Double {
            Double(count(task)) / seconds
        }
    }

    /// 虚拟时间仿真。duration 返回 (实际耗时, 是否成功)。
    private func simulate(seconds: TimeInterval,
                          available: Set<PollingTask> = Set(PollingTask.allCases),
                          visible: Set<PollingTask>? = nil,
                          unsupported: Set<PollingTask> = [],
                          explicitRecord: Bool = true,
                          duration: (PollingTask, Int) -> (TimeInterval, Bool)) -> Metrics {
        var scheduler = PollingScheduler()
        for task in unsupported { scheduler.markUnsupported(task) }
        var metrics = Metrics()
        var lastStart: [PollingTask: TimeInterval] = [:]
        var attempt: [PollingTask: Int] = [:]
        var now: TimeInterval = 0
        while now < seconds {
            let batch = scheduler.select(now: t0.addingTimeInterval(now),
                                         available: available, visible: visible)
            guard !batch.isEmpty else {
                metrics.skippedTicks += 1
                now += 0.05
                continue
            }
            metrics.rounds += 1
            var cursor = now
            for task in batch {
                attempt[task, default: 0] += 1
                let (elapsed, success) = duration(task, attempt[task] ?? 1)
                metrics.counts[task, default: 0] += 1
                if !success { metrics.timeouts[task, default: 0] += 1 }
                let gap = cursor - (lastStart[task] ?? 0)
                metrics.maxGap[task] = max(metrics.maxGap[task] ?? 0, gap)
                lastStart[task] = cursor
                cursor += elapsed
                if explicitRecord {
                    scheduler.recordCompletion(
                        task, duration: elapsed, success: success,
                        at: t0.addingTimeInterval(cursor))
                }
            }
            // 队列排空后等下一拍 0.05 秒 Timer。
            now = (cursor / 0.05).rounded(.down) * 0.05 + 0.05
        }
        return metrics
    }

    private func assertNoStarvation(_ metrics: Metrics,
                                    available: Set<PollingTask> = Set(PollingTask.allCases),
                                    file: StaticString = #filePath,
                                    line: UInt = #line) {
        for task in available {
            XCTAssertGreaterThan(metrics.count(task), 0,
                                 "\(task) 永久饥饿", file: file, line: line)
        }
    }

    // A. 单请求 0.08 秒，120 秒。
    func testA_Request80ms_NoStarvationAndFastKept() {
        let m = simulate(seconds: 120) { _, _ in (0.08, true) }
        assertNoStarvation(m)
        XCTAssertGreaterThanOrEqual(m.count(.gear), 280)
        XCTAssertGreaterThanOrEqual(m.count(.engineRPM), 150)
        XCTAssertGreaterThanOrEqual(m.count(.vehicleSpeed), 150)
        XCTAssertGreaterThanOrEqual(m.count(.throttle), 100)
        XCTAssertGreaterThanOrEqual(m.count(.coolantTemperature), 14)
        XCTAssertGreaterThanOrEqual(m.count(.fuelLevel), 10)
        XCTAssertGreaterThanOrEqual(m.count(.probe), 3)
        XCTAssertLessThanOrEqual(m.maxGap[.gear] ?? 99, 0.75)
        XCTAssertLessThanOrEqual(m.maxGap[.engineRPM] ?? 99, 0.9)
    }

    // B. 单请求 0.12 秒，120 秒。
    func testB_Request120ms_NoStarvation() {
        let m = simulate(seconds: 120) { _, _ in (0.12, true) }
        assertNoStarvation(m)
        XCTAssertGreaterThanOrEqual(m.count(.gear), 200)
        XCTAssertGreaterThanOrEqual(m.count(.engineRPM), 100)
        XCTAssertGreaterThanOrEqual(m.count(.vehicleSpeed), 100)
        XCTAssertGreaterThanOrEqual(m.count(.throttle), 65)
        XCTAssertGreaterThanOrEqual(m.count(.coolantTemperature), 10)
        XCTAssertGreaterThanOrEqual(m.count(.probe), 3)
        XCTAssertLessThanOrEqual(m.maxGap[.gear] ?? 99, 0.65)
    }

    // C. 全部请求超时（耗时 = 各任务 timeout），120 秒。
    func testC_AllTimeout_EveryTaskStillAttempted() {
        let m = simulate(seconds: 120) { task, _ in (task.timeout, false) }
        assertNoStarvation(m)
        XCTAssertGreaterThanOrEqual(m.count(.gear), 60)
        XCTAssertGreaterThanOrEqual(m.count(.engineRPM), 40)
        XCTAssertGreaterThanOrEqual(m.count(.vehicleSpeed), 40)
        for task in PollingTask.allCases {
            XCTAssertEqual(m.timeouts[task] ?? 0, m.count(task), "\(task)")
        }
    }

    // D. 快参数持续有响应（0.06 秒），慢参数 0.12 秒。
    func testD_FastSustainedResponse_NotDegraded() {
        let m = simulate(seconds: 120) { task, _ in
            task.tier == .fast ? (0.06, true) : (0.12, true)
        }
        assertNoStarvation(m)
        XCTAssertGreaterThanOrEqual(m.hz(.gear, seconds: 120), 2.2)
        XCTAssertGreaterThanOrEqual(m.hz(.engineRPM, seconds: 120), 1.2)
        XCTAssertGreaterThanOrEqual(m.hz(.vehicleSpeed, seconds: 120), 1.2)
    }

    // E. 慢参数连续超时，快参数正常：超时退避后快参数不被拖死，
    //    慢参数仍被周期性重试（不无限占用、也不永久放弃）。
    func testE_SlowContinuousTimeout_FastProtectedAndSlowRetried() {
        let m = simulate(seconds: 120) { task, _ in
            task.tier == .fast ? (0.08, true) : (task.timeout, false)
        }
        assertNoStarvation(m)
        XCTAssertGreaterThanOrEqual(m.count(.gear), 170)
        XCTAssertGreaterThanOrEqual(m.count(.engineRPM), 150)
        for task in PollingTask.allCases where task.tier != .fast {
            XCTAssertGreaterThanOrEqual(m.count(task), 1, "\(task)")
            XCTAssertEqual(m.timeouts[task] ?? 0, m.count(task), "\(task)")
        }
    }

    // F. 快慢混合：中速参数隔次超时，低速正常，快正常。
    func testF_MixedResponse_NoStarvation() {
        let m = simulate(seconds: 120) { task, attempt in
            switch task.tier {
            case .fast: return (0.07, true)
            case .medium: return attempt % 2 == 0 ? (task.timeout, false) : (0.1, true)
            case .low, .probe: return (0.15, true)
            }
        }
        assertNoStarvation(m)
        XCTAssertGreaterThanOrEqual(m.count(.gear), 170)
        XCTAssertGreaterThanOrEqual(m.count(.throttle), 50)
    }

    // G. 参数数量增加：全量 19 个任务时仍无饥饿，挡位退化有界。
    //    （PollingTask 为固定枚举，以子集 vs 全量对比。）
    func testG_MoreParameters_GearDegradationBounded() {
        let subset: Set<PollingTask> = [.gear, .engineRPM, .vehicleSpeed,
                                        .throttle, .coolantTemperature, .fuelLevel]
        let small = simulate(seconds: 120, available: subset) { _, _ in (0.1, true) }
        let full = simulate(seconds: 120) { _, _ in (0.1, true) }
        assertNoStarvation(small, available: subset)
        assertNoStarvation(full)
        XCTAssertGreaterThanOrEqual(Double(full.count(.gear)),
                                    Double(small.count(.gear)) * 0.6)
    }

    // H. 部分参数不支持：调用层从 available 移除后永不被选中，
    //    其余任务份额不受影响且无饥饿。
    func testH_PartiallyUnsupported_NeverSelectedOthersServed() {
        var available = Set(PollingTask.allCases)
        let unsupported: Set<PollingTask> = [.engineLoad, .acceleratorPedalD,
                                             .acceleratorPedalE, .intakePressure]
        available.subtract(unsupported)
        let m = simulate(seconds: 120, available: available) { _, _ in (0.1, true) }
        assertNoStarvation(m, available: available)
        for task in unsupported {
            XCTAssertEqual(m.count(task), 0, "\(task)")
        }
    }

    // I. 180 秒长程虚拟调度 + 归一化服务公平性（Jain 指数）。
    func testI_LongRun180s_FairnessIndex() {
        let seconds: TimeInterval = 180
        let m = simulate(seconds: seconds) { _, _ in (0.1, true) }
        assertNoStarvation(m)
        // 归一化服务 = 实际次数 / 目标次数；WFQ 下各非快任务应接近。
        let normalized = PollingTask.allCases
            .filter { $0.tier != .fast }
            .map { Double(m.count($0)) * $0.interval / seconds }
        let sum = normalized.reduce(0, +)
        let sumSq = normalized.map { $0 * $0 }.reduce(0, +)
        let jain = (sum * sum) / (Double(normalized.count) * sumSq)
        XCTAssertGreaterThan(jain, 0.7, "Jain=\(jain) normalized=\(normalized)")
    }

    // J. 挡位与转速优先级：挡位恒批次首位，转速首轮即服务，
    //    长程下挡位最长间隔有界。
    func testJ_GearAndRpmPriorityKept() {
        var scheduler = PollingScheduler()
        let first = scheduler.select(now: t0, available: Set(PollingTask.allCases))
        XCTAssertEqual(first.first, .gear)
        XCTAssertTrue(first.contains(.engineRPM))
        let m = simulate(seconds: 120) { _, _ in (0.12, true) }
        XCTAssertLessThanOrEqual(m.maxGap[.gear] ?? 99, 0.65)
        XCTAssertGreaterThanOrEqual(m.count(.engineRPM), 100)
    }

    // 生产路径：不显式 recordCompletion，靠 select 推断批次实际成本，
    // 仍须无饥饿（验证 OBDCore 现有接线下公平保证成立）。
    func testProductionInferencePath_NoStarvation() {
        let m = simulate(seconds: 120, explicitRecord: false) { _, _ in (0.08, true) }
        assertNoStarvation(m)
        XCTAssertGreaterThanOrEqual(m.count(.gear), 280)
        XCTAssertGreaterThanOrEqual(m.count(.throttle), 100)
    }

    // K. 已确认不支持（大气压/进气压力/probe）本连接内永不选中，
    //    即使调用层仍放入 available；reset 后恢复可探测。
    func testK_ConfirmedUnsupported_NeverSelectedUntilReset() {
        let unsupported: Set<PollingTask> = [.barometricPressure, .intakePressure, .probe]
        let m = simulate(seconds: 120, unsupported: unsupported) { _, _ in (0.1, true) }
        for task in unsupported {
            XCTAssertEqual(m.count(task), 0, "\(task)")
        }
        var scheduler = PollingScheduler()
        scheduler.markUnsupported(.barometricPressure)
        let batch = scheduler.select(now: t0, available: Set(PollingTask.allCases))
        XCTAssertFalse(batch.contains(.barometricPressure))
        scheduler.reset()
        let afterReset = scheduler.select(now: t0, available: [.barometricPressure])
        XCTAssertEqual(afterReset, [.barometricPressure])
    }

    // L. 非当前页可见参数降频：导航页可见集下油温次数显著少于全量可见，
    //    可见的油量/水温/电压保底间隔有界。
    func testL_NonVisibleTasksDowngraded() {
        let available = Set(PollingTask.allCases)
            .subtracting([.barometricPressure, .intakePressure, .probe])
        let navVisible: Set<PollingTask> = [.gear, .engineRPM, .vehicleSpeed,
                                            .fuelLevel, .coolantTemperature, .batteryVoltage]
        let realistic: (PollingTask, Int) -> (TimeInterval, Bool) = { task, _ in
            switch task {
            case .gear: return (0.12, true)
            case .engineRPM, .vehicleSpeed: return (0.29, true)
            default: return (0.35, true)
            }
        }
        let nav = simulate(seconds: 300, available: available,
                           visible: navVisible, duration: realistic)
        let all = simulate(seconds: 300, available: available, duration: realistic)
        XCTAssertLessThan(nav.count(.oilTemperature) * 2, all.count(.oilTemperature))
        XCTAssertLessThanOrEqual(nav.maxGap[.fuelLevel] ?? 99, 12)
        XCTAssertLessThanOrEqual(nav.maxGap[.coolantTemperature] ?? 99, 12)
        XCTAssertLessThanOrEqual(nav.maxGap[.batteryVoltage] ?? 99, 12)
    }

    // M. 真实吞吐（挡位 0.12/转速车速 0.29/其余 0.35 秒）慢参数保底：
    //    低速任务最长间隔约 ≤12 秒（实车曾 51 秒），挡位间隔 ≤1.3 秒。
    func testM_RealisticThroughput_SlowGuarantee() {
        let available = Set(PollingTask.allCases)
            .subtracting([.barometricPressure, .intakePressure, .probe])
        let m = simulate(seconds: 600, available: available) { task, _ in
            switch task {
            case .gear: return (0.12, true)
            case .engineRPM, .vehicleSpeed: return (0.29, true)
            default: return (0.35, true)
            }
        }
        for task in available where task.tier == .low {
            XCTAssertLessThanOrEqual(m.maxGap[task] ?? 99, 12, "\(task)")
        }
        XCTAssertLessThanOrEqual(m.maxGap[.gear] ?? 99, 1.3)
        XCTAssertGreaterThan(m.count(.fuelLevel), 40)
    }

    // N. 车速显示校准：+3 且静止保持 0；精确值不受 +3 影响。
    func testN_SpeedDisplayCalibration() {
        XCTAssertEqual(SpeedCalibration.displayKmh(raw: 0), 0)
        XCTAssertEqual(SpeedCalibration.displayKmh(raw: 77), 83)
        XCTAssertEqual(SpeedCalibration.displayKmh(raw: 100), 107)
        XCTAssertEqual(SpeedCalibration.exactKmh(raw: 100), 103.9, accuracy: 0.001)
    }
}
