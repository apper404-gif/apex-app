import XCTest

// ORBIT 协议/Mock 单测：源码与 App 共用（project.yml 测试 Target 直接引用）。

final class OrbitProtocolTests: XCTestCase {
    func testPacketRoundTrip() {
        let p = OrbitPacket(type: .configWrite, seq: 42, payload: Data([1, 2, 3]))
        guard case .success(let decoded) = OrbitPacket.decode(p.encode()) else {
            return XCTFail("decode failed")
        }
        XCTAssertEqual(decoded, p)
    }
    func testWrongVersionRejected() {
        var p = OrbitPacket(type: .status, seq: 1)
        p.version = 99
        guard case .failure(let code) = OrbitPacket.decode(p.encode()) else {
            return XCTFail("should reject")
        }
        XCTAssertEqual(code, .invalidVersion)
    }
    func testChecksumRejected() {
        var data = OrbitPacket(type: .status, seq: 1, payload: Data([9])).encode()
        data[6] ^= 0xFF
        guard case .failure(let code) = OrbitPacket.decode(data) else {
            return XCTFail("should reject")
        }
        XCTAssertEqual(code, .checksum)
    }
    func testConfigValidation() {
        var cfg = OrbitConfig()
        XCTAssertEqual(cfg.validate(), .ok)
        cfg.brightness = 5
        XCTAssertEqual(cfg.validate(), .invalidParameter)
        cfg.brightness = 70; cfg.shiftRPMThreshold = 9000
        XCTAssertEqual(cfg.validate(), .invalidParameter)
        cfg.shiftRPMThreshold = 5500; cfg.soundVolume = 101
        XCTAssertEqual(cfg.validate(), .invalidParameter)
    }
    func testConfigCodecRoundTrip() {
        let cfg = OrbitConfig()
        XCTAssertEqual(OrbitConfig.decoded(cfg.encoded()), cfg)
    }
    func testMockAckFlow() {
        let mock = OrbitMockPeripheral()
        let exp = expectation(description: "ack")
        mock.onPacket = { packet in
            if packet.type == .configAck { exp.fulfill() }
        }
        mock.connect(OrbitDevice(id: "mock-orbit-1", name: "mock", isMock: true))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            mock.send(OrbitPacket(type: .configWrite, seq: 7, payload: OrbitConfig().encoded()))
        }
        wait(for: [exp], timeout: 3)
    }
    func testMockTimeoutNoAck() {
        let mock = OrbitMockPeripheral()
        mock.scenario = .timeout
        var gotAck = false
        mock.onPacket = { if $0.type == .configAck { gotAck = true } }
        mock.connect(OrbitDevice(id: "mock-orbit-1", name: "mock", isMock: true))
        let exp = expectation(description: "wait")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            mock.send(OrbitPacket(type: .configWrite, seq: 1, payload: OrbitConfig().encoded()))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { exp.fulfill() }
        }
        wait(for: [exp], timeout: 3)
        XCTAssertFalse(gotAck)
    }
    func testCRC16KnownVector() {
        // CRC-16/CCITT-FALSE: "123456789" -> 0x29B1
        XCTAssertEqual(OrbitPacket.crc16(Data("123456789".utf8)), 0x29B1)
        XCTAssertEqual(OrbitPacket.crc16(Data()), 0xFFFF)
    }
    func testShowParametersValidation() {
        var cfg = OrbitConfig()
        cfg.showParameters = []
        XCTAssertEqual(cfg.validate(), .invalidParameter)
        cfg.showParameters = ["转速", "转速"]
        XCTAssertEqual(cfg.validate(), .invalidParameter)
        cfg.showParameters = ["不存在的参数"]
        XCTAssertEqual(cfg.validate(), .invalidParameter)
        cfg.showParameters = OrbitParameterCatalog.all
        XCTAssertEqual(cfg.validate(), .invalidParameter) // 超过 6 个
        cfg.showParameters = ["挡位", "转速", "车速"]
        XCTAssertEqual(cfg.validate(), .ok)
    }
    func testMockErrorVersionFails() {
        let mock = OrbitMockPeripheral()
        mock.scenario = .errorVersion
        let exp = expectation(description: "fail")
        mock.onState = { if $0 == .failed { exp.fulfill() } }
        mock.connect(OrbitDevice(id: "mock-orbit-1", name: "mock", isMock: true))
        wait(for: [exp], timeout: 3)
    }
}
