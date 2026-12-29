import XCTest

/// 数据刷新修复单测：调度优先级、次要请求限流、字段 stale、挡位周期与显示边界。
final class DataRefreshPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func testGearFirstWithFastAndNonFastFairSlots() {
        var scheduler = PollingScheduler()
        let selected = scheduler.select(now: t0, available: Set(PollingTask.allCases))
        // 挡位首位 + 1 快槽 + 1 非快槽：慢参数不再与转速争抢同一陪跑槽。
        XCTAssertEqual(selected, [.gear, .engineRPM, .throttle])
        XCTAssertEqual(selected.filter { $0.tier != .fast }.count, 1)
    }

    func testNoIdleProtectionWindowAndGearReturnsFirstWhenDue() {
        var scheduler = PollingScheduler()
        _ = scheduler.select(now: t0, available: Set(PollingTask.allCases))
        // 旧 0.18 秒保护窗会整拍空转；新策略在挡位未到期时继续公平服务，
        // 挡位到期后仍恒排批次首位。
        XCTAssertFalse(scheduler.select(now: t0.addingTimeInterval(0.1),
                                        available: Set(PollingTask.allCases)).isEmpty)
        let next = scheduler.select(now: t0.addingTimeInterval(0.15),
                                    available: Set(PollingTask.allCases))
        XCTAssertEqual(next.first, .gear)
        XCTAssertEqual(next.count, 3)
    }

    func testGearIntervalAndTimeoutFitCompressedTarget() {
        XCTAssertEqual(PollingTask.gear.interval, 0.15, accuracy: 0.000_001)
        XCTAssertLessThanOrEqual(PollingTask.gear.timeout, 0.35)
        // 高成本时降为挡位 + 1 陪跑；两者都超时时单轮上限约 0.85 秒。
        XCTAssertLessThanOrEqual(PollingTask.coolantTemperature.timeout
                                 + PollingTask.gear.timeout, 0.85)
    }

    func testFieldStaleThresholdsAreTiered() {
        XCTAssertEqual(PollingTask.engineRPM.staleAfter, 1.5, accuracy: 0.000_001)
        XCTAssertEqual(PollingTask.throttle.staleAfter, 3, accuracy: 0.000_001)
        XCTAssertEqual(PollingTask.engineLoad.staleAfter, 4, accuracy: 0.000_001)
        XCTAssertGreaterThanOrEqual(PollingTask.coolantTemperature.staleAfter, 12)
        XCTAssertGreaterThanOrEqual(PollingTask.fuelLevel.staleAfter, 20)
        // 慢字段 stale 必须明显大于其目标轮转周期，避免正常轮转时闪 --。
        for task in [PollingTask.coolantTemperature, .oilTemperature,
                     .transmissionTemperature, .batteryVoltage, .fuelLevel] {
            XCTAssertGreaterThan(task.staleAfter, task.interval * 3, "\(task)")
        }
    }

    func testUnavailableTasksAreNeverSelected() {
        var scheduler = PollingScheduler()
        let available: Set<PollingTask> = [.gear, .coolantTemperature]
        let selected = scheduler.select(now: t0, available: available)
        XCTAssertFalse(selected.contains(.engineLoad))
        XCTAssertFalse(selected.contains(.acceleratorPedalD))
        XCTAssertEqual(selected, [.gear, .coolantTemperature])
    }

    func testGearDisplayUsesSelectorThenActualAndNeverInfersPark() {
        XCTAssertEqual(GearDisplay.text(selectorValue: 2, selectorFresh: true,
                                        actualGear: 0, actualFresh: true,
                                        manualMode: false), "P")
        XCTAssertEqual(GearDisplay.text(selectorValue: 4, selectorFresh: true,
                                        actualGear: 1, actualFresh: true,
                                        manualMode: false), "D1")
        XCTAssertEqual(GearDisplay.text(selectorValue: 3, selectorFresh: true,
                                        actualGear: 0, actualFresh: true,
                                        manualMode: false), "R")
        XCTAssertEqual(GearDisplay.text(selectorValue: 1, selectorFresh: true,
                                        actualGear: 0, actualFresh: true,
                                        manualMode: false), "N")
        // 选择器过期时回退新鲜实际挡位；两者都无时 --，不按静止推断 P。
        XCTAssertEqual(GearDisplay.text(selectorValue: 2, selectorFresh: false,
                                        actualGear: 1, actualFresh: true,
                                        manualMode: true), "M1")
        XCTAssertEqual(GearDisplay.text(selectorValue: nil, selectorFresh: false,
                                        actualGear: 0, actualFresh: true,
                                        manualMode: false), "--")
        XCTAssertEqual(GearDisplay.text(selectorValue: 99, selectorFresh: true,
                                        actualGear: nil, actualFresh: false,
                                        manualMode: false), "--")
    }
}
