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
        case .gear, .engineRPM, .vehicleSpeed:
            return 0.2
        case .throttle, .fuelRate:
            return 0.5
        case .maf, .engineLoad, .acceleratorPedalD, .acceleratorPedalE:
            return 1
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

    /// 已知支持/已知来源时的请求超时上限。未知来源探测可在调用层放宽到 0.65 秒，
    /// 但探测仍只占一个次要槽位或快槽位，不整批排队。
    var timeout: TimeInterval {
        switch tier {
        case .fast:
            return self == .gear ? 0.45 : 0.5
        case .medium:
            return 0.6
        case .low, .probe:
            return 0.65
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
    /// 下一快字段到期前 0.12 秒内不启动次要请求。
    /// 次要请求最长 0.65 秒超时，因此它对挡位的额外延迟被限制在约 0.53 秒内，
    /// 再加挡位自身 0.45 秒超时上限，仍以 1 秒为验收边界。
    static let fastProtectionWindow: TimeInterval = 0.12
    static let maxSecondaryPerRound = 1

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
    /// 返回顺序即入队顺序：挡位、转速、车速、最多 1 个次要任务。
    mutating func select(now: Date, available: Set<PollingTask>) -> [PollingTask] {
        let fast = PollingTask.allCases
            .filter { $0.tier == .fast && available.contains($0) && isDue($0, now: now) }
            .sorted { $0.priority < $1.priority }

        let secondary = available
            .filter { $0.tier != .fast && isDue($0, now: now) }
            .sorted { lhs, rhs in
                let lRatio = overdueRatio(lhs, now: now)
                let rRatio = overdueRatio(rhs, now: now)
                if abs(lRatio - rRatio) > 0.000_001 { return lRatio > rRatio }
                return lhs.priority < rhs.priority
            }

        var selected: [PollingTask]
        if !fast.isEmpty {
            selected = fast + Array(secondary.prefix(Self.maxSecondaryPerRound))
        } else {
            // 快字段未到期时，只在保护窗外补一个次要请求。
            let nextFastDue = PollingTask.allCases
                .filter { $0.tier == .fast && available.contains($0) }
                .compactMap { dueDate(for: $0) }
                .min()
            if let nextFastDue,
               nextFastDue.timeIntervalSince(now) <= Self.fastProtectionWindow {
                return []
            }
            selected = Array(secondary.prefix(Self.maxSecondaryPerRound))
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
