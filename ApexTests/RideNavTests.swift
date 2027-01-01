import XCTest
import CoreLocation

final class FakeTransport: OrbitTransport {
    var onState: ((OrbitConnectionState) -> Void)?
    var onPacket: ((OrbitPacket) -> Void)?
    var onDevices: (([OrbitDevice]) -> Void)?
    var onFailure: ((String) -> Void)?
    var sent: [OrbitPacket] = []
    func startScan() {}
    func stopScan() {}
    func connect(_ device: OrbitDevice) {}
    func disconnect() {}
    func send(_ packet: OrbitPacket) { sent.append(packet) }
}

@MainActor
final class RideNavTests: XCTestCase {
    func testModeIsolationNavDataIgnoredInOBDMode() {
        let m = RideNavigationManager()
        m.switchMode(.obd)
        var d = RideNavigationData(); d.dataTimestamp = Date()
        d.currentSpeedKmh = .of(30)
        m.receive(d)
        XCTAssertEqual(m.navData.currentSpeedKmh.availability, .unavailable)
    }
    func testOldDataDoesNotOverwriteNew() {
        let m = RideNavigationManager()
        m.switchMode(.rideNav)
        var newer = RideNavigationData()
        newer.dataTimestamp = Date().addingTimeInterval(10)
        newer.currentSpeedKmh = .of(40)
        var older = RideNavigationData()
        older.dataTimestamp = Date().addingTimeInterval(5)
        older.currentSpeedKmh = .of(10)
        m.receive(newer); m.receive(older)
        XCTAssertEqual(m.navData.currentSpeedKmh.value, 40)
    }
    func testTrafficLightAlwaysUnavailableByDefault() {
        let d = RideNavigationData()
        XCTAssertEqual(d.trafficLightCountdownSec.availability, .unavailable)
        let payload = RideBLETransport.encode(d)
        // trafficLightSec 位于 payload 偏移 21..22，0xFFFF
        XCTAssertEqual(payload[21], 0xFF); XCTAssertEqual(payload[22], 0xFF)
        XCTAssertEqual(payload[1] & 0x80, 0)   // 有效性位为 0
    }
    func testModeCommandSentOnSwitch() {
        let fake = FakeTransport()
        let m = RideNavigationManager()
        m.attachBLE(RideBLETransport(transport: fake))
        m.switchMode(.rideNav)
        XCTAssertEqual(fake.sent.last?.type, .modeCommand)
        XCTAssertEqual(fake.sent.last?.payload.first, ApexMode.rideNav.rawValue)
    }
    func testReconnectResendsModeAndFullState() {
        let fake = FakeTransport()
        let m = RideNavigationManager()
        let ble = RideBLETransport(transport: fake)
        m.attachBLE(ble)
        m.switchMode(.rideNav)
        fake.sent.removeAll()
        ble.notifyState(.connected)
        XCTAssertEqual(fake.sent.first?.type, .modeCommand)
        XCTAssertEqual(fake.sent.last?.type, .navState)
    }
    func testNavStateNotSentInOBDMode() {
        let fake = FakeTransport()
        let m = RideNavigationManager()
        m.attachBLE(RideBLETransport(transport: fake))
        m.switchMode(.obd)
        fake.sent.removeAll()
        var d = RideNavigationData(); d.dataTimestamp = Date()
        m.receive(d)
        XCTAssertTrue(fake.sent.isEmpty)
    }
    func testAppleProviderCapabilitiesHonest() {
        let p = AppleRouteProvider()
        XCTAssertTrue(p.capabilities.routePlanning)
        XCTAssertFalse(p.capabilities.turnByTurn)
        XCTAssertFalse(p.capabilities.trafficLightCountdown)
        XCTAssertFalse(p.capabilities.rerouting)
    }
    func testDirectionParsing() {
        XCTAssertEqual(AppleRouteProvider.direction(from: "前方路口左转"), .left)
        XCTAssertEqual(AppleRouteProvider.direction(from: "掉头行驶"), .uTurn)
        XCTAssertEqual(AppleRouteProvider.direction(from: "继续直行"), .straight)
    }
    func testLocationFreshnessDegrades() {
        let lm = RideLocationManager()
        lm.refreshFreshness(now: Date())   // 无定位不崩溃
        XCTAssertEqual(lm.speedKmh.availability, .unavailable)
    }
    func testPreviousSessionDataDropped() {
        let m = RideNavigationManager()
        m.switchMode(.rideNav)
        var stale = RideNavigationData()
        stale.dataTimestamp = Date().addingTimeInterval(-60)
        stale.currentSpeedKmh = .of(99)
        m.receive(stale)
        XCTAssertEqual(m.navData.currentSpeedKmh.availability, .unavailable)
    }
    func testNavSeqPartition() {
        let fake = FakeTransport()
        let ble = RideBLETransport(transport: fake)
        ble.sendModeCommand(.rideNav)
        XCTAssertGreaterThanOrEqual(fake.sent.first?.seq ?? 0, 0x8000)
    }
    func testBLEStateForwardingLifecycle() {
        let fake = FakeTransport()
        let ble = RideBLETransport(transport: fake)
        let m = RideNavigationManager()
        m.attachBLE(ble)
        m.switchMode(.rideNav)
        fake.sent.removeAll()
        ble.notifyState(.connected)          // 已连接→模式命令+全量状态
        XCTAssertTrue(fake.sent.contains { $0.type == .modeCommand })
        XCTAssertTrue(fake.sent.contains { $0.type == .navState })
        ble.notifyState(.reconnecting)       // 断开不误发
        let countAfterDrop = fake.sent.count
        ble.notifyState(.connected)          // 重连恢复
        XCTAssertGreaterThan(fake.sent.count, countAfterDrop)
    }
    func testExitNavigationClearsData() {
        let m = RideNavigationManager()
        m.switchMode(.rideNav)
        var d = RideNavigationData()
        d.dataTimestamp = Date().addingTimeInterval(1)
        d.currentSpeedKmh = .of(25)
        m.receive(d)
        XCTAssertEqual(m.navData.currentSpeedKmh.value, 25)
        m.switchMode(.idle)
        XCTAssertEqual(m.navData.currentSpeedKmh.availability, .unavailable)
    }
    func testEncodeFlagsAndMode() {
        var d = RideNavigationData()
        d.currentSpeedKmh = .of(36.5)
        d.dataTimestamp = Date(timeIntervalSince1970: 1700000000)
        let payload = RideBLETransport.encode(d)
        XCTAssertEqual(payload.count, 27)
        XCTAssertEqual(payload[0], ApexMode.rideNav.rawValue)
        XCTAssertEqual(payload[1] & 0x01, 1)
    }
}
