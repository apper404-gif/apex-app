import Foundation
import MapKit

// 第一阶段验证方案：MapKit 路线规划 + 路线步骤几何投影。
// 不是完整实时导航：无实时路况、无车道级、无红绿灯；偏航只检测不自动重规划。
final class AppleRouteProvider: RideNavigationProvider {
    let capabilities = RideProviderCapabilities(
        routePlanning: true, routeSteps: true, turnByTurn: false,
        offRouteDetection: true, rerouting: false, trafficLightCountdown: false)
    var onData: ((RideNavigationData) -> Void)?

    private(set) var route: MKRoute?
    private var destination: CLLocationCoordinate2D?
    private var planGeneration = 0

    func planRoute(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) async -> Bool {
        planGeneration += 1
        let gen = planGeneration
        destination = to
        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
        req.transportType = .automobile
        guard let resp = try? await MKDirections(request: req).calculate(),
              let r = resp.routes.first else {
            if gen == planGeneration { route = nil }
            return false
        }
        guard gen == planGeneration else { return false }   // 旧算路结果不回写
        route = r
        return true
    }

    func updateLocation(_ location: CLLocation) {
        var data = RideNavigationData()
        data.dataTimestamp = Date()
        data.currentSpeedKmh = location.speed >= 0 ? .of(location.speed * 3.6) : .unavailable
        data.headingDeg = location.course >= 0 ? .of(location.course) : .unavailable
        guard let route else { onData?(data); return }
        data.navigationActive = true
        let dest = CLLocation(latitude: destination?.latitude ?? 0,
                              longitude: destination?.longitude ?? 0)
        let remaining = location.distance(from: dest)
        data.remainingDistanceM = .of(remaining)
        if route.distance > 0 {
            data.routeProgress = .of(min(1, max(0, 1 - remaining / route.distance)))
        }
        // 下一步骤：找第一个尚未到达的步骤终点（几何投影，精度有限，属验证级）
        for step in route.steps where step.distance > 0 {
            let pts = step.polyline.points()
            guard step.polyline.pointCount > 0 else { continue }
            let end = pts[step.polyline.pointCount - 1].coordinate
            let d = location.distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
            if d > 25 {
                data.distanceToNextTurnM = .of(d)
                data.nextTurnDirection = .of(Self.direction(from: step.instructions))
                break
            }
        }
        if route.expectedTravelTime > 0, route.distance > 0 {
            let eta = Date().addingTimeInterval(route.expectedTravelTime * remaining / route.distance)
            data.estimatedArrivalTime = .of(eta)
        }
        onData?(data)
    }

    func stop() { planGeneration += 1; route = nil }

    static func direction(from instruction: String) -> RideTurnDirection {
        if instruction.contains("掉头") { return .uTurn }
        if instruction.contains("左转") { return .left }
        if instruction.contains("右转") { return .right }
        if instruction.contains("靠左") { return .slightLeft }
        if instruction.contains("靠右") { return .slightRight }
        if instruction.contains("到达") || instruction.contains("目的地") { return .arrive }
        if instruction.contains("直行") { return .straight }
        return .unknown
    }
}
