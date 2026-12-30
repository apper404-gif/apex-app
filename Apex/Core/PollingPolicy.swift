import Foundation

/// OBD 串行链路调度策略（纯逻辑，可单测）。
///
/// AD20/ELM 都是“一问一答”的串行队列：把十来个慢 PID 塞进同一轮，
/// 会让转速/车速/挡位整拍跳过，慢字段还会先超过统一 stale 阈值变 `--`。
/// 本策略保留挡位首位，并用快/非快双服务槽 + WFQ 保证慢字段
/// 获得与目标频率成正比的长期份额，避免快字段永久饿死慢字段。
/// 细则见 PollingScheduler。
enum PollingTask: String, CaseIterable {
    case gear
    case engineRPM
    case vehicleSpeed
    case throttle
    case fuelRate
    case maf
    case engineLoad
    case acceleratorPedalD
    case acceleratorPedalE
    case batteryVoltage
    case coolantTemperature
    case oilTemperature
    case transmissionTemperature
    case intakeTemperature
    case intakePressure
    case ambientTemperature
    case barometricPressure
    case fuelLevel
    case probe

    enum Tier {
        case fast, medium, low, probe
    }

    var tier: Tier {
        switch self {
        case .gear, .engineRPM, .vehicleSpeed:
            return .fast
        case .throttle, .fuelRate, .maf, .engineLoad,
             .acceleratorPedalD, .acceleratorPedalE:
            return .medium
        case .probe:
            return .probe
        default:
            return .low
        }
    }

    /// 目标启动周期。串行链路响应慢时实际周期会顺延，但优先级不被慢字段反超。
    var interval: TimeInterval {
        switch self {
        case .gear:
            return 0.15
        case .engineRPM, .vehicleSpeed:
            return 0.2
        case .throttle, .fuelRate:
            return 0.4
        case .maf, .engineLoad, .acceleratorPedalD, .acceleratorPedalE:
            return 0.8
        case .batteryVoltage, .coolantTemperature, .oilTemperature,
             .transmissionTemperature:
            return 2
        case .intakeTemperature, .intakePressure:
            return 3
        case .ambientTemperature, .barometricPressure, .fuelLevel:
            return 5
        case .probe:
            return 10
        }
    }

    /// 已知支持/已知来源时的请求超时上限。未知来源探测可在调用层放宽到 0.5 秒，
    /// 但探测仍只占一个次要槽位或快槽位，不整批排队。
    var timeout: TimeInterval {
        switch tier {
        case .fast:
            return self == .gear ? 0.35 : 0.4
        case .medium:
            return 0.45
        case .low, .probe:
            return 0.5
        }
    }

    /// 字段级 stale 阈值：快字段及时失效，慢字段给足轮转时间，避免闪 `--`。
    var staleAfter: TimeInterval {
        switch self {
        case .gear:
            return 1.5
        case .engineRPM, .vehicleSpeed:
            return 1.5
        case .throttle, .fuelRate, .maf:
            return 3
        case .engineLoad, .acceleratorPedalD, .acceleratorPedalE:
            return 4
        case .batteryVoltage:
            return 10
        case .coolantTemperature, .oilTemperature, .transmissionTemperature:
            return 12
        case .intakeTemperature, .intakePressure:
            return 15
        case .ambientTemperature, .barometricPressure, .fuelLevel:
            return 20
        case .probe:
            return 30
        }
    }

    var priority: Int {
        switch self {
        case .gear: return 0
        case .engineRPM: return 1
        case .vehicleSpeed: return 2
        case .throttle: return 10
        case .fuelRate: return 11
        case .maf: return 12
        case .engineLoad: return 13
        case .acceleratorPedalD: return 14
        case .acceleratorPedalE: return 15
        case .batteryVoltage: return 20
        case .coolantTemperature: return 21
        case .oilTemperature: return 22
        case .transmissionTemperature: return 23
        case .intakeTemperature: return 24
        case .intakePressure: return 25
        case .ambientTemperature: return 26
        case .barometricPressure: return 27
        case .fuelLevel: return 28
        case .probe: return 90
        }
    }
}

/// 公平调度器（R3.1）：保留挡位及时性，同时给慢参数可量化的服务保证。
///
/// 算法：两级服务槽 + 槽内加权公平队列（WFQ）。
/// - 挡位到期时恒排在批次首位；正常成本下每轮另有 1 个快槽
///   （转速/车速）与 1 个非快槽（中/低/探测），非快任务不再与
///   转速/车速争抢同一陪跑槽，因此不可能被快任务永久饿死。
/// - 预测批次成本超过 0.45 秒（例如连续超时）时降为挡位 + 1 个
///   陪跑槽，快/非快轮流获得该槽，避免超时把挡位拖得更久；
///   非快槽至少每两轮出现一次，仍有下界保证。
/// - 槽内按虚拟完成时间选择：每次选中后
///   `virtualFinish += estimatedCost * interval`。权重为 1/interval，
///   长期服务份额与目标频率成正比；未被选中的任务虚拟时间不前进，
///   必然在有限轮次内成为最小者。estimatedCost 来自实际完成耗时
///   的 EMA（显式 recordCompletion，或由相邻两次 select 的批次
///   实际耗时推断），超时任务成本更高、虚拟时间前进更多，
///   不能靠慢响应无限占用份额。
/// - 显式记录连续超时 3 次的非快任务进入指数退避冷却（上限 30 秒），
///   成功后清零；已判定不支持的任务仍由调用层从 available 移除。
///   快任务不冷却，保留挡位/转速/车速及时性。
///
/// 量化保证（available 且到期时）：非快槽在正常轮次每轮 1 个、
/// 高成本轮次至少每 2 轮 1 个；WFQ 保证每个非快任务的长期
/// 服务份额与其权重成正比且大于零，不存在永久饥饿。
struct PollingScheduler {
    /// 预测批次成本上限；超过则减少陪跑槽，保护挡位延迟。
    static let maxPredictedRoundCost: TimeInterval = 0.45
    /// 正常轮次陪跑槽数：1 快 + 1 非快。
    static let companionSlotsPerRound = 2
    static let defaultEstimatedCost: TimeInterval = 0.2

    private(set) var lastStartedAt: [PollingTask: Date] = [:]
    private var firstSeenAt: [PollingTask: Date] = [:]
    private var virtualFinish: [PollingTask: Double] = [:]
    private var estimatedCost: [PollingTask: TimeInterval] = [:]
    private var timeoutStreak: [PollingTask: Int] = [:]
    private var nextEligibleAt: [PollingTask: Date] = [:]
    private var lastSelectAt: Date?
    private var lastBatch: [PollingTask] = []
    private var explicitlyRecorded: Set<PollingTask> = []
    /// 高成本单陪跑轮次时，下一轮是否优先把槽给非快任务。
    private var singleSlotNonFastNext = false

    mutating func reset() {
        lastStartedAt = [:]
        firstSeenAt = [:]
        virtualFinish = [:]
        estimatedCost = [:]
        timeoutStreak = [:]
        nextEligibleAt = [:]
        lastSelectAt = nil
        lastBatch = []
        explicitlyRecorded = []
        singleSlotNonFastNext = false
    }

    func dueDate(for task: PollingTask) -> Date? {
        lastStartedAt[task]?.addingTimeInterval(task.interval)
    }

    func isDue(_ task: PollingTask, now: Date) -> Bool {
        if let eligible = nextEligibleAt[task], now < eligible { return false }
        guard let due = dueDate(for: task) else { return true }
        return now >= due
    }

    func estimatedCost(for task: PollingTask) -> TimeInterval {
        estimatedCost[task] ?? Self.defaultEstimatedCost
    }

    /// 记录一次实际完成耗时（成功或超时）。生产路径未逐任务回调时，
    /// select 会用上一批次的实际总耗时推断每任务成本；两者都只更新
    /// 成本 EMA，不伪造数据、不改变字段有效性判定。
    mutating func recordCompletion(_ task: PollingTask,
                                   duration: TimeInterval,
                                   success: Bool,
                                   at date: Date) {
        updateCost(task, sample: duration)
        explicitlyRecorded.insert(task)
        if success {
            timeoutStreak[task] = 0
            nextEligibleAt[task] = nil
        } else if task.tier != .fast {
            let streak = (timeoutStreak[task] ?? 0) + 1
            timeoutStreak[task] = streak
            if streak >= 3 {
                let backoff = min(30, task.interval * pow(2, Double(streak - 3)))
                nextEligibleAt[task] = date.addingTimeInterval(backoff)
            }
        }
    }

    /// 选择本轮批次（串行队列按返回顺序执行）并记录启动时刻。
    mutating func select(now: Date, available: Set<PollingTask>) -> [PollingTask] {
        inferPreviousBatchCost(now: now)
        for task in available where firstSeenAt[task] == nil {
            firstSeenAt[task] = now
        }
        let due = available.filter { isDue($0, now: now) }
        guard !due.isEmpty else { return [] }

        let gearDue = due.contains(.gear)
        let fastPool = Array(due.filter { $0.tier == .fast && $0 != .gear })
        let nonFastPool = Array(due.filter { $0.tier != .fast })

        var slots = Self.companionSlotsPerRound
        let predicted = (gearDue ? estimatedCost(for: .gear) : 0)
            + (pick(fastPool, now: now).map { estimatedCost(for: $0) } ?? 0)
            + (pick(nonFastPool, now: now).map { estimatedCost(for: $0) } ?? 0)
        if predicted > Self.maxPredictedRoundCost {
            slots = 1
        } else if !gearDue, available.contains(.gear),
                  let gearDueDate = dueDate(for: .gear),
                  gearDueDate.timeIntervalSince(now) < 0.05 {
            // 挡位马上到期时只带 1 个陪跑，限制其额外延迟；
            // 不再整拍空转等待，避免旧保护窗造成的吞吐浪费。
            slots = 1
        }

        let poolOrder: [[PollingTask]]
        if slots == 2 {
            poolOrder = [fastPool, nonFastPool]
        } else {
            poolOrder = singleSlotNonFastNext ? [nonFastPool, fastPool]
                                              : [fastPool, nonFastPool]
        }

        var companions: [PollingTask] = []
        for pool in poolOrder {
            let candidates = pool.filter { !companions.contains($0) }
            let fallback = Array(due.filter { $0 != .gear && !companions.contains($0) })
            if let chosen = pick(candidates.isEmpty ? fallback : candidates, now: now) {
                companions.append(chosen)
            }
        }
        if slots == 1, let only = companions.first {
            singleSlotNonFastNext = only.tier == .fast
        }

        let selected = (gearDue ? [PollingTask.gear] : []) + companions
        for task in selected {
            lastStartedAt[task] = now
            virtualFinish[task, default: 0] += estimatedCost(for: task) * task.interval
        }
        lastSelectAt = now
        lastBatch = selected
        explicitlyRecorded = []
        return selected
    }

    /// WFQ 选择：虚拟完成时间最小者优先；平局时逾期比例大者优先，
    /// 再按静态优先级。未启动任务的逾期比例随等待时间增长，
    /// 不再恒为 1。
    private func pick(_ pool: [PollingTask], now: Date) -> PollingTask? {
        pool.min { lhs, rhs in
            let lFinish = virtualFinish[lhs] ?? 0
            let rFinish = virtualFinish[rhs] ?? 0
            if abs(lFinish - rFinish) > 0.000_000_1 { return lFinish < rFinish }
            let lRatio = overdueRatio(lhs, now: now)
            let rRatio = overdueRatio(rhs, now: now)
            if abs(lRatio - rRatio) > 0.000_001 { return lRatio > rRatio }
            return lhs.priority < rhs.priority
        }
    }

    private func overdueRatio(_ task: PollingTask, now: Date) -> Double {
        if let due = dueDate(for: task) {
            return max(0, now.timeIntervalSince(due)) / task.interval
        }
        guard let firstSeen = firstSeenAt[task] else { return 1 }
        return 1 + max(0, now.timeIntervalSince(firstSeen)) / task.interval
    }

    private mutating func updateCost(_ task: PollingTask, sample: TimeInterval) {
        let clamped = min(max(sample, 0.01), task.timeout)
        if let old = estimatedCost[task] {
            estimatedCost[task] = old * 0.7 + clamped * 0.3
        } else {
            estimatedCost[task] = clamped
        }
    }

    /// 上一批次在队列排空后才再次 select，因此相邻 select 间隔
    /// 近似上一批次实际执行耗时（含至多一拍 Timer 量化）。
    /// 已显式记录的任务不重复推断。
    private mutating func inferPreviousBatchCost(now: Date) {
        guard let lastSelectAt, !lastBatch.isEmpty else { return }
        let elapsed = now.timeIntervalSince(lastSelectAt)
        guard elapsed > 0 else { return }
        let perTask = elapsed / Double(lastBatch.count)
        for task in lastBatch where !explicitlyRecorded.contains(task) {
            updateCost(task, sample: perTask)
        }
        self.lastBatch = []
    }
}

/// 挡位显示纯逻辑。
///
/// `selectorValue` 来自 GM 厂家 DID 22 1B30 的社区映射：
/// 1=N、2=P、3=R、4...13=D1...D10。它必须经本车真机验证；
/// 未读到或已过期时只回退到实际挡位 1...10，绝不按车速推断 P/D。
enum GearDisplay {
    static func text(selectorValue: Int?,
                     selectorFresh: Bool,
                     actualGear: Int?,
                     actualFresh: Bool,
                     manualMode: Bool?) -> String {
        if selectorFresh, let selectorValue {
            switch selectorValue {
            case 1: return "N"
            case 2: return "P"
            case 3: return "R"
            case 4...13:
                return "\(manualMode == true ? "M" : "D")\(selectorValue - 3)"
            default:
                break
            }
        }
        if actualFresh, let actualGear, (1...10).contains(actualGear) {
            return "\(manualMode == true ? "M" : "D")\(actualGear)"
        }
        return "--"
    }
}
