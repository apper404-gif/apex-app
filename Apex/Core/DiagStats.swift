import Foundation

/// R3.0 诊断结构化统计（只观测，不参与调度）。
///
/// 统计只来自真实请求事件钩子：请求入队记 request，字段解析出
/// 有效值记 success（STALE 不计有效刷新），无响应/解析失败记
/// failure/timeout，UNAVAILABLE 永不伪装成功。轻量计数 + NSLock，
/// 内存累计、按需导出，不写磁盘、不刷新 UI、不改变队列顺序。
final class DiagStats {
    struct PIDStat: Codable {
        var name: String
        var requests = 0
        var successes = 0
        var timeouts = 0
        var failures = 0
        var retries = 0
        var lastRequestAt: Date?
        var lastResponseAt: Date?
        var lastValidAt: Date?
        var lastDuration: TimeInterval?
        var totalDuration: TimeInterval = 0
        var maxDuration: TimeInterval = 0
        var refreshCount = 0
        var totalRefreshInterval: TimeInterval = 0
        var maxRefreshInterval: TimeInterval = 0
        var consecutiveFailures = 0
        var maxWait: TimeInterval = 0
        var state: String = "UNAVAILABLE"

        var averageDuration: TimeInterval? {
            successes > 0 ? totalDuration / Double(successes) : nil
        }
        var averageRefreshInterval: TimeInterval? {
            refreshCount > 0 ? totalRefreshInterval / Double(refreshCount) : nil
        }
        var successRate: Double? {
            requests > 0 ? Double(successes) / Double(requests) : nil
        }
    }

    struct QueueStat: Codable {
        var currentLength = 0
        var maxLength = 0
        var enqueued = 0
        var dequeued = 0
        var cancelled = 0
        var timeouts = 0
        var maxWait: TimeInterval = 0
    }

    struct GearStat: Codable {
        var lastRequestAt: Date?
        var lastResponseAt: Date?
        var lastParsedAt: Date?
        var lastChangeAt: Date?
        var changeCount = 0
        var consecutiveLost = 0
        var lastValue: Int?
    }

    struct BLEEvent: Codable {
        var at: Date
        var event: String
    }

    private let lock = NSLock()
    private var pids: [String: PIDStat] = [:]
    private var queue = QueueStat()
    private var gear = GearStat()
    private var bleEvents: [BLEEvent] = []
    let startedAt: Date

    init(startedAt: Date = Date()) {
        self.startedAt = startedAt
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func stat(_ name: String) -> PIDStat {
        pids[name] ?? PIDStat(name: name)
    }

    // MARK: PID 事件

    func noteRequest(_ name: String, at date: Date = Date()) {
        withLock {
            var s = stat(name)
            if let last = s.lastValidAt {
                s.maxWait = max(s.maxWait, date.timeIntervalSince(last))
            }
            s.requests += 1
            s.lastRequestAt = date
            pids[name] = s
            if name == "gear" { gear.lastRequestAt = date }
        }
    }

    func noteResponse(_ name: String, at date: Date = Date()) {
        withLock {
            var s = stat(name)
            s.lastResponseAt = date
            pids[name] = s
            if name == "gear" { gear.lastResponseAt = date }
        }
    }

    /// 解析出有效值才调用；STALE 保留旧值不走这里。
    func noteSuccess(_ name: String, at date: Date = Date()) {
        withLock {
            var s = stat(name)
            s.successes += 1
            s.consecutiveFailures = 0
            s.state = "AVAILABLE"
            s.lastResponseAt = date
            if let req = s.lastRequestAt {
                let d = max(0, date.timeIntervalSince(req))
                s.lastDuration = d
                s.totalDuration += d
                s.maxDuration = max(s.maxDuration, d)
            }
            if let last = s.lastValidAt {
                let gap = max(0, date.timeIntervalSince(last))
                s.refreshCount += 1
                s.totalRefreshInterval += gap
                s.maxRefreshInterval = max(s.maxRefreshInterval, gap)
                s.maxWait = max(s.maxWait, gap)
            }
            s.lastValidAt = date
            pids[name] = s
        }
    }

    func noteTimeout(_ name: String, at date: Date = Date()) {
        withLock {
            var s = stat(name)
            s.timeouts += 1
            s.failures += 1
            s.consecutiveFailures += 1
            s.state = s.lastValidAt == nil ? "UNAVAILABLE" : "STALE"
            pids[name] = s
        }
    }

    func noteFailure(_ name: String, at date: Date = Date()) {
        withLock {
            var s = stat(name)
            s.failures += 1
            s.consecutiveFailures += 1
            s.state = s.lastValidAt == nil ? "UNAVAILABLE" : "STALE"
            pids[name] = s
        }
    }

    func noteRetry(_ name: String) {
        withLock {
            var s = stat(name)
            s.retries += 1
            pids[name] = s
        }
    }

    // MARK: 队列事件（只读观测，不改顺序）

    func noteEnqueue(length: Int) {
        withLock {
            queue.enqueued += 1
            queue.currentLength = length
            queue.maxLength = max(queue.maxLength, length)
        }
    }

    func noteDequeue(length: Int, wait: TimeInterval = 0) {
        withLock {
            queue.dequeued += 1
            queue.currentLength = length
            queue.maxWait = max(queue.maxWait, wait)
        }
    }

    func noteCancel(count: Int) {
        withLock {
            queue.cancelled += count
            queue.currentLength = 0
        }
    }

    func noteQueueTimeout() {
        withLock { queue.timeouts += 1 }
    }

    // MARK: 挡位事件

    /// 解析完成时刻与状态变化时刻分开记；UI 显示时间不冒充响应时间。
    func noteGearParsed(value: Int, at date: Date = Date()) {
        withLock {
            gear.lastResponseAt = date
            gear.lastParsedAt = date
            gear.consecutiveLost = 0
            if gear.lastValue != value {
                gear.lastValue = value
                gear.lastChangeAt = date
                gear.changeCount += 1
            }
        }
    }

    func noteGearLost() {
        withLock { gear.consecutiveLost += 1 }
    }

    // MARK: BLE 事件（上限 100 条，防无限增长）

    func noteBLEEvent(_ event: String, at date: Date = Date()) {
        withLock {
            bleEvents.append(BLEEvent(at: date, event: event))
            if bleEvents.count > 100 {
                bleEvents.removeFirst(bleEvents.count - 100)
            }
        }
    }

    // MARK: 快照与导出

    func pidSnapshot() -> [PIDStat] {
        withLock { pids.values.sorted { $0.name < $1.name } }
    }

    func queueSnapshot() -> QueueStat { withLock { queue } }
    func gearSnapshot() -> GearStat { withLock { gear } }
    func bleSnapshot() -> [BLEEvent] { withLock { bleEvents } }

    private struct Export: Codable {
        var exportedAt: Date
        var runtimeSeconds: TimeInterval
        var appVersion: String
        var statsStartedAt: Date
        var pids: [PIDExport]
        var queue: QueueStat
        var gear: GearStat
        var bleEvents: [BLEEvent]
        var validity: [String: Int]
    }

    private struct PIDExport: Codable {
        var name: String
        var requests: Int
        var successes: Int
        var timeouts: Int
        var failures: Int
        var retries: Int
        var successRate: Double?
        var lastRequestAt: Date?
        var lastResponseAt: Date?
        var lastValidAt: Date?
        var lastDuration: TimeInterval?
        var averageDuration: TimeInterval?
        var maxDuration: TimeInterval
        var averageRefreshInterval: TimeInterval?
        var maxRefreshInterval: TimeInterval
        var maxWait: TimeInterval
        var consecutiveFailures: Int
        var state: String
    }

    /// JSON 导出：不含 Token/Key/隐私/设备标识。
    func exportJSON(appVersion: String, now: Date = Date()) -> String {
        let snapshot = pidSnapshot()
        var validity: [String: Int] = ["AVAILABLE": 0, "STALE": 0, "UNAVAILABLE": 0]
        for s in snapshot { validity[s.state, default: 0] += 1 }
        let export = Export(
            exportedAt: now,
            runtimeSeconds: max(0, now.timeIntervalSince(startedAt)),
            appVersion: appVersion,
            statsStartedAt: startedAt,
            pids: snapshot.map {
                PIDExport(name: $0.name, requests: $0.requests,
                          successes: $0.successes, timeouts: $0.timeouts,
                          failures: $0.failures, retries: $0.retries,
                          successRate: $0.successRate,
                          lastRequestAt: $0.lastRequestAt,
                          lastResponseAt: $0.lastResponseAt,
                          lastValidAt: $0.lastValidAt,
                          lastDuration: $0.lastDuration,
                          averageDuration: $0.averageDuration,
                          maxDuration: $0.maxDuration,
                          averageRefreshInterval: $0.averageRefreshInterval,
                          maxRefreshInterval: $0.maxRefreshInterval,
                          maxWait: $0.maxWait,
                          consecutiveFailures: $0.consecutiveFailures,
                          state: $0.state)
            },
            queue: queueSnapshot(),
            gear: gearSnapshot(),
            bleEvents: bleSnapshot(),
            validity: validity)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(export),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"error\":\"encode_failed\"}"
        }
        return text
    }
}
