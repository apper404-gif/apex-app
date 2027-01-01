import Foundation
import CoreBluetooth

// MARK: - ORBIT GATT 协议单一来源（UUID/包格式集中定义，禁止散落硬编码）
// 协议文档：apex-orbit/docs/07_orbit-gatt-protocol.md
// UUID 为自生成 128-bit，待 ESP32 固件对齐后冻结。
enum OrbitGATTProfile {
    static let protocolVersion: UInt8 = 1
    static let service = CBUUID(string: "6208F623-9018-4D37-8251-A20A795785E7")
    static let deviceInfo = CBUUID(string: "ABD8A06F-55D0-443B-B97C-CAEB93842271")
    static let telemetryNotify = CBUUID(string: "5901CBD0-096B-411D-8CBE-0777E70F407E")
    static let configWrite = CBUUID(string: "E58F1BC5-07DE-4742-A26D-CE4ABEBCACDD")
    static let configNotify = CBUUID(string: "59748E05-453B-44EB-B926-7B32E74BB626")
    static let commandWrite = CBUUID(string: "AD3849F8-D65D-4988-A5D6-22316E56D77C")
    static let statusNotify = CBUUID(string: "E5132DAD-6B4B-4331-917E-6F0430241D4E")
    static let otaControl = CBUUID(string: "5609C9F3-7F63-4F2B-9BF4-5B3A6A5349E4")
    static let allCharacteristics = [deviceInfo, telemetryNotify, configWrite,
                                     configNotify, commandWrite, statusNotify, otaControl]
}

enum OrbitMessageType: UInt8 {
    case deviceInfo = 0x01
    case telemetry = 0x02
    case configRead = 0x10
    case configWrite = 0x11
    case configAck = 0x12
    case command = 0x20
    case status = 0x30
    case otaControl = 0x40
    case modeCommand = 0x50   // RIDE NAV 明确模式切换命令
    case navState = 0x51      // RIDE NAV 导航状态
}

enum OrbitErrorCode: UInt8, Error {
    case ok = 0
    case invalidVersion = 1
    case invalidParameter = 2
    case unsupported = 3
    case busy = 4
    case timeout = 5
    case checksum = 6
    case unknown = 255
}

/// 包格式：version(1) | type(1) | seq(2 LE) | length(2 LE) | payload | crc16(2 LE, CCITT)
struct OrbitPacket: Equatable {
    var version: UInt8 = OrbitGATTProfile.protocolVersion
    var type: OrbitMessageType
    var seq: UInt16
    var payload: Data = Data()

    func encode() -> Data {
        var d = Data([version, type.rawValue,
                      UInt8(seq & 0xFF), UInt8(seq >> 8),
                      UInt8(payload.count & 0xFF), UInt8((payload.count >> 8) & 0xFF)])
        d.append(payload)
        let crc = Self.crc16(d)
        d.append(UInt8(crc & 0xFF)); d.append(UInt8(crc >> 8))
        return d
    }

    static func decode(_ d: Data) -> Result<OrbitPacket, OrbitErrorCode> {
        guard d.count >= 8 else { return .failure(.unknown) }
        let b = [UInt8](d)
        guard b[0] == OrbitGATTProfile.protocolVersion else { return .failure(.invalidVersion) }
        guard let type = OrbitMessageType(rawValue: b[1]) else { return .failure(.unsupported) }
        let seq = UInt16(b[2]) | UInt16(b[3]) << 8
        let len = Int(b[4]) | Int(b[5]) << 8
        guard d.count == 6 + len + 2 else { return .failure(.unknown) }
        let crc = UInt16(b[6 + len]) | UInt16(b[7 + len]) << 8
        guard crc == crc16(Data(b[0..<(6 + len)])) else { return .failure(.checksum) }
        return .success(OrbitPacket(version: b[0], type: type, seq: seq,
                                    payload: Data(b[6..<(6 + len)])))
    }

    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }
}
