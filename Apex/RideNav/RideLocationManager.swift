import Foundation
import CoreLocation

// GPS 定位/速度/方向。定位失效（无权限、超时、精度差）明确报 unavailable。
@MainActor
final class RideLocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var speedKmh: RideField<Double> = .unavailable
    @Published private(set) var headingDeg: RideField<Double> = .unavailable
    @Published private(set) var location: CLLocation?
    @Published private(set) var authorized = false
    var onUpdate: (() -> Void)?

    private let manager = CLLocationManager()
    private var lastFixAt: Date?
    private var freshnessTimer: Timer?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .otherNavigation
    }
    func start() {
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
        manager.startUpdatingHeading()
        freshnessTimer?.invalidate()
        freshnessTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let before = self.speedKmh.availability
                self.refreshFreshness()
                if self.speedKmh.availability != before { self.onUpdate?() }
            }
        }
    }
    func stop() {
        freshnessTimer?.invalidate(); freshnessTimer = nil
        manager.stopUpdatingLocation()
        manager.stopUpdatingHeading()
        speedKmh = .unavailable; headingDeg = .unavailable; location = nil
    }
    // 超过 5 秒没新定位，速度/方向降级 stale；超过 15 秒 unavailable
    func refreshFreshness(now: Date = Date()) {
        guard let lastFixAt else { return }
        let age = now.timeIntervalSince(lastFixAt)
        if age > 15 { speedKmh = .unavailable; headingDeg = .unavailable }
        else if age > 5 {
            if speedKmh.availability == .available { speedKmh.availability = .stale }
            if headingDeg.availability == .available { headingDeg.availability = .stale }
        }
    }
    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        Task { @MainActor in self.handleLocations(locs) }
    }
    private func handleLocations(_ locs: [CLLocation]) {
        guard let loc = locs.last, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy < 65 else { return }
        location = loc; lastFixAt = Date()
        speedKmh = loc.speed >= 0 ? .of(loc.speed * 3.6) : .unavailable
        if loc.course >= 0 { headingDeg = .of(loc.course) }
        onUpdate?()
    }
    nonisolated func locationManager(_ m: CLLocationManager, didUpdateHeading h: CLHeading) {
        Task { @MainActor in self.handleHeading(h) }
    }
    private func handleHeading(_ h: CLHeading) {
        if h.trueHeading >= 0, location?.course ?? -1 < 0 { headingDeg = .of(h.trueHeading) }
    }
    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        Task { @MainActor in self.handleAuthorization(m) }
    }
    private func handleAuthorization(_ m: CLLocationManager) {
        authorized = m.authorizationStatus == .authorizedWhenInUse
            || m.authorizationStatus == .authorizedAlways
        if !authorized { speedKmh = .unavailable; headingDeg = .unavailable }
    }
}
