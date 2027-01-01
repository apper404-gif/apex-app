import Foundation
import CoreLocation

// 导航数据来源接口。能力必须逐项声明，没有可靠来源标 unavailable。
// 区分：GPS定位 / 路线规划 / 路线步骤 / 实时逐向导航 / 偏航检测与重规划。
struct RideProviderCapabilities: Equatable {
    var routePlanning = false
    var routeSteps = false
    var turnByTurn = false
    var offRouteDetection = false
    var rerouting = false
    var trafficLightCountdown = false
}

protocol RideNavigationProvider: AnyObject {
    var capabilities: RideProviderCapabilities { get }
    var onData: ((RideNavigationData) -> Void)? { get set }
    func planRoute(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) async -> Bool
    func updateLocation(_ location: CLLocation)
    func stop()
}
