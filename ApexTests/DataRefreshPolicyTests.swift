import XCTest

/// 数据刷新修复单测：调度优先级、次要请求限流、字段 stale、挡位周期与显示边界。
final class DataRefreshPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func testFastTasksFirstAndOnlyOneSecondaryPerRound() {
        var scheduler = PollingScheduler()
        let selected = scheduler.select(now: t0, available: Set(PollingTask.allCases))
        XCTAssertEqual(Array(selected.prefix(3)), [.gear, .engineRPM, .vehicleSpeed])
        XCTAssertEqual(selected.count, 4)
        XCTAssertEqual(selected.filter { $0.tier != .fast }.count,
                       PollingScheduler.maxSecondaryPerRound)
    }

    func testSecondaryDoesNotStartInsideFastProtectionWindow() {
        var scheduler = PollingScheduler()
        _ = scheduler.select(now: t0, available: Set(PollingTask.allCases))
        // 快字段在 t0+0.2 到期；t0+0.1 已进入 0.12 秒保护窗，不启动次要请求。
        XCTAssertTrue(scheduler.select(now: t0.addingTimeInterval(0.1),
                                       available: Set(PollingTask.allCases)).isEmpty)
        // t0+0.05 在保护窗外，可补一个次要请求，且不重复快字段。
        var scheduler2 = PollingScheduler()
        _ = scheduler2.select(now: t0, available: Set(PollingTask.allCases))
        let between = scheduler2.select(now: t0.addingTimeInterval(0.05),
                                        available: Set(PollingTask.allCases))
        XCTAssertEqual(between.count, 1)
        XCTAssertTrue(between.allSatisfy { $0.tier != .fast })
    }

    func testGearIntervalAndTimeoutFitOneSecondTarget() {
        XCTAssertEqual(PollingTask.gear.interval, 0.2, accuracy: 0.000_001)
        XCTAssertLessThanOrEqual(PollingTask.gear.timeout, 0.45)
        // 次要请求即使在保护窗外启动，超时对挡位的最坏额外延迟也受保护窗约束。
        let worstSecondaryDelay = PollingTask.coolantTemperature.timeout
            - PollingScheduler.fastProtectionWindow
        XCTAssertLessThanOrEqual(worstSecondaryDelay + PollingTask.gear.timeout, 1.0)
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
        let available: Set<PollingTask> = [.gear, .engineRPM, .vehicleSpeed, .coolantTemperature]
        let selected = scheduler.select(now: t0, available: available)
        XCTAssertFalse(selected.contains(.engineLoad))
        XCTAssertFalse(selected.contains(.acceleratorPedalD))
        XCTAssertTrue(selected.contains(.coolantTemperature))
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
