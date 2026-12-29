import XCTest

/// R2.2 状态机单测：模拟 CoreBluetooth 事件只进测试，不进正式数据链路。
/// 状态机源码与 App 共用同一文件（project.yml 测试 Target 直接引用）。
final class BLESessionMachineTests: XCTestCase {
    private let deviceA = UUID()
    private let deviceB = UUID()

    private func connectedMachine() -> (BLESessionMachine, UUID) {
        var m = BLESessionMachine()
        let sid = m.beginConnection(peripheralID: deviceA)
        XCTAssertTrue(m.transition(to: .bleConnected, peripheralID: deviceA, sessionID: sid))
        XCTAssertTrue(m.transition(to: .discoveringServices, peripheralID: deviceA, sessionID: sid))
        XCTAssertTrue(m.transition(to: .subscribingNotifications, peripheralID: deviceA, sessionID: sid))
        XCTAssertTrue(m.transition(to: .initializingOBD, peripheralID: deviceA, sessionID: sid))
        return (m, sid)
    }

    private func readyMachine() -> (BLESessionMachine, UUID) {
        var (m, sid) = connectedMachine()
        XCTAssertTrue(m.transition(to: .sessionReady, peripheralID: deviceA, sessionID: sid))
        return (m, sid)
    }

    // 1. BLE 四层状态转换
    func testFourLayerTransitions() {
        var (m, _) = readyMachine()
        XCTAssertTrue(m.state.isBLEConnected)
        XCTAssertTrue(m.state.isSessionReady)
        XCTAssertFalse(m.state.isReceivingData)
        XCTAssertFalse(m.state.isDataValid)
        XCTAssertTrue(m.markDataReceived(valid: false))
        XCTAssertEqual(m.state, .receivingData)
        XCTAssertTrue(m.markDataReceived(valid: true))
        XCTAssertEqual(m.state, .dataValid)
        XCTAssertEqual(m.dataState, .valid)
    }

    // 2. 非法状态转换
    func testIllegalTransitionsRejected() {
        var m = BLESessionMachine()
        XCTAssertFalse(m.transition(to: .dataValid))
        XCTAssertFalse(m.transition(to: .sessionReady))
        XCTAssertEqual(m.state, .disconnected)
        _ = m.beginConnection(peripheralID: deviceA)
        XCTAssertFalse(m.transition(to: .dataValid, peripheralID: deviceA))
        XCTAssertEqual(m.state, .connecting)
    }

    // 3. 旧设备断开回调不清除新连接
    func testOldDeviceDisconnectIgnored() {
        var m = BLESessionMachine()
        _ = m.beginConnection(peripheralID: deviceA)
        let sidB = m.beginConnection(peripheralID: deviceB)
        XCTAssertFalse(m.accepts(peripheralID: deviceA))
        XCTAssertTrue(m.accepts(peripheralID: deviceB, sessionID: sidB))
        XCTAssertEqual(m.sessionID, sidB)
    }

    // 4. 旧 Session 异步回调被拒
    func testOldSessionCallbackRejected() {
        var m = BLESessionMachine()
        let sidA = m.beginConnection(peripheralID: deviceA)
        _ = m.beginConnection(peripheralID: deviceA)
        XCTAssertFalse(m.accepts(peripheralID: deviceA, sessionID: sidA))
        XCTAssertFalse(m.transition(to: .bleConnected, peripheralID: deviceA, sessionID: sidA))
    }

    // 5. 重复前台恢复不重复探测
    func testRepeatedForegroundProbeGuard() {
        var (m, sid) = connectedMachine()
        XCTAssertNotNil(m.beginProbe(sessionID: sid))
        XCTAssertNil(m.beginProbe(sessionID: sid))
    }

    // 6. 重复探测任务与协议互跳上限
    func testProbeAndProtocolSwitchLimits() {
        var (m, sid) = connectedMachine()
        let token = m.beginProbe(sessionID: sid)
        XCTAssertNotNil(token)
        XCTAssertNil(m.beginProbe(sessionID: sid))
        m.endProbe(token: token!)
        XCTAssertNotNil(m.beginProbe(sessionID: sid))
        XCTAssertTrue(m.registerProtocolSwitch())
        XCTAssertTrue(m.registerProtocolSwitch())
        XCTAssertTrue(m.registerProtocolSwitch())
        XCTAssertFalse(m.registerProtocolSwitch())
    }

    // 7. 主动断开后重连抑制
    func testManualDisconnectSuppressesReconnect() {
        var (m, _) = readyMachine()
        m.disconnect(manual: true, willReconnect: true)
        XCTAssertEqual(m.state, .disconnected)
        XCTAssertNil(m.nextReconnectDelay())
    }

    // 8. 连接超时后 Session 失效
    func testConnectTimeoutInvalidatesSession() {
        var m = BLESessionMachine()
        let sid = m.beginConnection(peripheralID: deviceA)
        m.fail() // 连接超时路径
        XCTAssertEqual(m.state, .failed)
        XCTAssertNil(m.sessionID)
        XCTAssertFalse(m.accepts(peripheralID: deviceA, sessionID: sid))
        XCTAssertFalse(m.canWrite(peripheralID: deviceA, sessionID: sid,
                                  characteristicBelongsToPeripheral: true))
    }

    // 9. 通知来源错误被拒
    func testWrongNotificationSourceRejected() {
        let (m, sid) = readyMachine()
        XCTAssertTrue(m.canAcceptNotification(peripheralID: deviceA, sessionID: sid,
                                              characteristicMatchesExpected: true))
        XCTAssertFalse(m.canAcceptNotification(peripheralID: deviceA, sessionID: sid,
                                               characteristicMatchesExpected: false))
        XCTAssertFalse(m.canAcceptNotification(peripheralID: deviceB, sessionID: sid,
                                               characteristicMatchesExpected: true))
    }

    // 10. 数据超时清实时标识
    func testDataTimeout() {
        var (m, _) = readyMachine()
        let t0 = Date()
        XCTAssertTrue(m.markDataReceived(valid: true, at: t0))
        XCTAssertFalse(m.checkDataTimeout(now: t0.addingTimeInterval(7)))
        XCTAssertTrue(m.checkDataTimeout(now: t0.addingTimeInterval(9)))
        XCTAssertEqual(m.state, .sessionReady)
        XCTAssertEqual(m.dataState, .stale)
        XCTAssertFalse(m.state.isDataValid)
    }

    // 11. 旧连接队列清理：断开后旧 Session 不可写
    func testOldQueueCannotWriteAfterDisconnect() {
        var (m, sid) = readyMachine()
        XCTAssertTrue(m.canWrite(peripheralID: deviceA, sessionID: sid,
                                 characteristicBelongsToPeripheral: true))
        m.disconnect(manual: false, willReconnect: true)
        XCTAssertFalse(m.canWrite(peripheralID: deviceA, sessionID: sid,
                                  characteristicBelongsToPeripheral: true))
        XCTAssertEqual(m.state, .reconnecting)
    }

    // 12. 新连接不受旧连接影响 + 重连退避有上限
    func testNewConnectionUnaffectedAndReconnectCap() {
        var m = BLESessionMachine()
        let sidA = m.beginConnection(peripheralID: deviceA)
        m.disconnect(manual: false, willReconnect: true)
        let sidB = m.beginConnection(peripheralID: deviceB)
        XCTAssertNotEqual(sidA, sidB)
        XCTAssertTrue(m.transition(to: .bleConnected, peripheralID: deviceB, sessionID: sidB))
        XCTAssertFalse(m.transition(to: .disconnected, peripheralID: deviceA, sessionID: sidA))

        var r = BLESessionMachine()
        var delays: [Double] = []
        while let d = r.nextReconnectDelay() { delays.append(d) }
        XCTAssertEqual(delays.count, BLESessionMachine.maxReconnectAttempts)
        XCTAssertEqual(delays.first, 2)
        XCTAssertEqual(delays.last, 30)
    }
}
