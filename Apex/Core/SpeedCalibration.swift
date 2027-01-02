import Foundation

/// 车速校准纯逻辑（可单测）。
///
/// OBD 原始车速与仪表不一致：系数 1.039（老大实测仪表 80 / OBD 77），
/// 显示层再 +3 km/h（2027-01-02 实车反馈 APEX 比仪表慢 3），
/// 静止 0 保持 0 不显 3。0-100 测速判定用 OBD 原始值，
/// 不用校准后数据（老大定）；里程积分用精确校准值，不受 +3 影响。
enum SpeedCalibration {
    static let factor: Double = 1.039
    static let displayOffsetKmh = 3

    static func exactKmh(raw: Int) -> Double {
        Double(raw) * factor
    }

    static func displayKmh(raw: Int) -> Int {
        raw == 0 ? 0 : Int(exactKmh(raw: raw).rounded()) + displayOffsetKmh
    }
}
