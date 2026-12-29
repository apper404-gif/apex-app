import Foundation

/// OBD 串行链路调度策略（纯逻辑，可单测）。
///
/// AD20/ELM 都是“一问一答”的串行队列：把十来个慢 PID 塞进同一轮，
/// 会让转速/车速/挡位整拍跳过，慢字段还会先超过统一 stale 阈值变 `--`。
/// 本策略把请求拆成三级：快字段每轮优先，次要字段每轮最多 1 个，
/// 且在下一快字段到期前的保护窗内不启动次要请求，避免挡位被慢请求拖过 1 秒。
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

struct PollingScheduler {
    /// 挡位到期前 0.18 秒内不启动其他请求。
    /// 每轮最多挡位 + 1 个其他请求；其他请求最长 0.5 秒、挡位最长 0.35 秒，
    /// 两者都超时时挡位采样间隔上限约 0.85 秒，正常响应时目标 0.15-0.3 秒。
    static let fastProtectionWindow: TimeInterval = 0.18
    static let maxSecondaryPerRound = 1
    static let maxOtherPerGearRound = 1

    private(set) var lastStartedAt: [PollingTask: Date] = [:]

    mutating func reset() {
        lastStartedAt = [:]
    }

    func dueDate(for task: PollingTask) -> Date? {
        lastStartedAt[task]?.addingTimeInterval(task.interval)
    }

    func isDue(_ task: PollingTask, now: Date) -> Bool {
        guard let due = dueDate(for: task) else { return true }
        return now >= due
    }

    /// 选择本轮要启动的任务并记录启动时刻。
    /// 挡位绝对优先：挡位到期时只带最多 1 个其他请求，避免转速、车速、
    /// 次要参数三者串行排在下一次挡位前面。次要参数逾期达到 2 个周期时
    /// 可抢占转速/车速的陪跑槽位，避免慢字段饿死。
    mutating func select(now: Date, available: Set<PollingTask>) -> [PollingTask] {
        let due = available.filter { isDue($0, now: now) }
        let gearDue = available.contains(.gear) && isDue(.gear, now: now)
        let others = due.filter { $0 != .gear }.sorted { lhs, rhs in
            let lRatio = overdueRatio(lhs, now: now)
            let rRatio = overdueRatio(rhs, now: now)
            let lStarved = lhs.tier != .fast && lRatio >= 2
            let rStarved = rhs.tier != .fast && rRatio >= 2
            if lStarved != rStarved { return lStarved }
            if lhs.tier == .fast, rhs.tier != .fast, !rStarved { return true }
            if lhs.tier != .fast, rhs.tier == .fast, !lStarved { return false }
            if abs(lRatio - rRatio) > 0.000_001 { return lRatio > rRatio }
            return lhs.priority < rhs.priority
        }

        var selected: [PollingTask]
        if gearDue {
            selected = [.gear] + Array(others.prefix(Self.maxOtherPerGearRound))
        } else {
            if let gearDueDate = dueDate(for: .gear),
               available.contains(.gear),
               gearDueDate.timeIntervalSince(now) <= Self.fastProtectionWindow {
                return []
            }
            selected = Array(others.prefix(Self.maxOtherPerGearRound))
        }

        for task in selected {
            lastStartedAt[task] = now
        }
        return selected
    }

    private func overdueRatio(_ task: PollingTask, now: Date) -> Double {
        guard let due = dueDate(for: task) else {
            // 从未启动的任务按已逾期一个周期计，再用优先级打破平局。
            return 1
        }
        return max(0, now.timeIntervalSince(due)) / task.interval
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
