import XCTest

/// R3.0 诊断结构化统计测试。本地无 Xcode 时未执行，记 NOT VERIFIED。
final class DiagStatsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func testRequestSuccessCountsAndDuration() {
        let s = DiagStats(startedAt: t0)
        s.noteRequest("throttle", at: t0)
        s.noteSuccess("throttle", at: t0.addingTimeInterval(0.2))
        s.noteRequest("throttle", at: t0.addingTimeInterval(1))
        s.noteSuccess("throttle", at: t0.addingTimeInterval(1.4))
        let stat = s.pidSnapshot().first { $0.name == "throttle" }
        XCTAssertEqual(stat?.requests, 2)
        XCTAssertEqual(stat?.successes, 2)
        XCTAssertEqual(stat?.state, "AVAILABLE")
        XCTAssertEqual(stat?.maxDuration ?? 0, 0.4, accuracy: 0.001)
        XCTAssertEqual(stat?.averageDuration ?? 0, 0.3, accuracy: 0.001)
        XCTAssertEqual(stat?.maxRefreshInterval ?? 0, 1.2, accuracy: 0.001)
        XCTAssertEqual(stat?.successRate ?? 0, 1, accuracy: 0.001)
    }

    func testTimeoutFailureRetryAndState() {
        let s = DiagStats(startedAt: t0)
        s.noteRequest("maf", at: t0)
        s.noteTimeout("maf", at: t0.addingTimeInterval(0.5))
        var stat = s.pidSnapshot().first { $0.name == "maf" }
        XCTAssertEqual(stat?.timeouts, 1)
        XCTAssertEqual(stat?.failures, 1)
        XCTAssertEqual(stat?.state, "UNAVAILABLE")
        s.noteRequest("maf", at: t0.addingTimeInterval(1))
        s.noteSuccess("maf", at: t0.addingTimeInterval(1.2))
        s.noteRetry("maf")
        s.noteFailure("maf", at: t0.addingTimeInterval(2))
        stat = s.pidSnapshot().first { $0.name == "maf" }
        XCTAssertEqual(stat?.retries, 1)
        XCTAssertEqual(stat?.state, "STALE")
        XCTAssertEqual(stat?.consecutiveFailures, 1)
        XCTAssertEqual(stat?.successes, 1)
    }

    func testMaxWaitTracksStarvationGap() {
        let s = DiagStats(startedAt: t0)
        s.noteRequest("oilTemperature", at: t0)
        s.noteSuccess("oilTemperature", at: t0.addingTimeInterval(0.2))
        s.noteRequest("oilTemperature", at: t0.addingTimeInterval(30))
        let stat = s.pidSnapshot().first { $0.name == "oilTemperature" }
        XCTAssertEqual(stat?.maxWait ?? 0, 29.8, accuracy: 0.001)
    }

    func testQueueStats() {
        let s = DiagStats(startedAt: t0)
        s.noteEnqueue(length: 1)
        s.noteEnqueue(length: 3)
        s.noteDequeue(length: 2, wait: 0.7)
        s.noteQueueTimeout()
        s.noteCancel(count: 2)
        let q = s.queueSnapshot()
        XCTAssertEqual(q.enqueued, 2)
        XCTAssertEqual(q.dequeued, 1)
        XCTAssertEqual(q.maxLength, 3)
        XCTAssertEqual(q.currentLength, 0)
        XCTAssertEqual(q.timeouts, 1)
        XCTAssertEqual(q.cancelled, 2)
        XCTAssertEqual(q.maxWait, 0.7, accuracy: 0.001)
    }

    func testGearChangeAndLost() {
        let s = DiagStats(startedAt: t0)
        s.noteRequest("gear", at: t0)
        s.noteGearParsed(value: 2, at: t0.addingTimeInterval(0.1))
        s.noteGearParsed(value: 2, at: t0.addingTimeInterval(0.3))
        s.noteGearParsed(value: 5, at: t0.addingTimeInterval(1))
        s.noteGearLost()
        let g = s.gearSnapshot()
        XCTAssertEqual(g.changeCount, 2)
        XCTAssertEqual(g.lastValue, 5)
        XCTAssertEqual(g.consecutiveLost, 1)
        XCTAssertNotNil(g.lastParsedAt)
        XCTAssertNotNil(g.lastChangeAt)
    }

    func testConcurrentCounting() {
        let s = DiagStats(startedAt: t0)
        let group = DispatchGroup()
        for _ in 0..<8 {
            DispatchQueue.global().async(group: group) {
                for i in 0..<500 {
                    s.noteRequest("engineRPM", at: self.t0.addingTimeInterval(Double(i)))
                    s.noteSuccess("engineRPM", at: self.t0.addingTimeInterval(Double(i)))
                }
            }
        }
        group.wait()
        let stat = s.pidSnapshot().first { $0.name == "engineRPM" }
        XCTAssertEqual(stat?.requests, 4000)
        XCTAssertEqual(stat?.successes, 4000)
    }

    func testExportJSONCompleteAndNoSecrets() {
        let s = DiagStats(startedAt: t0)
        s.noteRequest("vehicleSpeed", at: t0)
        s.noteSuccess("vehicleSpeed", at: t0.addingTimeInterval(0.1))
        s.noteBLEEvent("connected", at: t0)
        let json = s.exportJSON(appVersion: "1.0.6", now: t0.addingTimeInterval(60))
        XCTAssertTrue(json.contains("\"appVersion\""))
        XCTAssertTrue(json.contains("\"vehicleSpeed\""))
        XCTAssertTrue(json.contains("\"queue\""))
        XCTAssertTrue(json.contains("\"gear\""))
        XCTAssertTrue(json.contains("\"bleEvents\""))
        XCTAssertTrue(json.contains("\"validity\""))
        XCTAssertFalse(json.lowercased().contains("token"))
        let data = Data(json.utf8)
        XCTAssertNotNil(try? JSONSerialization.jsonObject(with: data))
    }

    func testBLEEventsCapped() {
        let s = DiagStats(startedAt: t0)
        for i in 0..<150 { s.noteBLEEvent("e\(i)", at: t0) }
        XCTAssertEqual(s.bleSnapshot().count, 100)
    }
}
