import Foundation

// RIDE NAV 数据模型：每字段带有效性，无法获得一律 unavailable，禁止伪造数值。
enum RideAvailability: Equatable { case available, stale, unavailable }

struct RideField<T: Equatable>: Equatable {
    var value: T?
    var availability: RideAvailability
    static var unavailable: RideField { RideField(value: nil, availability: .unavailable) }
    static func of(_ v: T) -> RideField { RideField(value: v, availability: .available) }
}

enum RideTurnDirection: UInt8, Equatable {
    case unknown = 0, straight = 1, left = 2, right = 3, slightLeft = 4, slightRight = 5
    case sharpLeft = 6, sharpRight = 7, uTurn = 8, arrive = 9
}

struct RideNavigationData: Equatable {
    var navigationActive = false
    var currentSpeedKmh: RideField<Double> = .unavailable
    var headingDeg: RideField<Double> = .unavailable
    var nextTurnDirection: RideField<RideTurnDirection> = .unavailable
    var distanceToNextTurnM: RideField<Double> = .unavailable
    var remainingDistanceM: RideField<Double> = .unavailable
    var estimatedArrivalTime: RideField<Date> = .unavailable
    var routeProgress: RideField<Double> = .unavailable   // 0...1
    // 红绿灯倒计时：无官方接口开放，恒 unavailable，禁止模拟/估算冒充
    var trafficLightCountdownSec: RideField<Int> = .unavailable
    var dataTimestamp = Date(timeIntervalSince1970: 0)

    // 旧数据不覆盖新数据
    func isNewer(than other: RideNavigationData) -> Bool {
        dataTimestamp > other.dataTimestamp
    }
}

enum ApexMode: UInt8, Equatable { case idle = 0, obd = 1, rideNav = 2 }
