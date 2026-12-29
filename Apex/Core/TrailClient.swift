// APEX 核心层：复用自 ct5_ipa obd-platform d32f2dc3 已验证代码，协议逻辑未改。
import Foundation
import Security

// MARK: - 历史行程只读通道（阶段3保留，迁移完成前不删）
// APEX 不提供任何远程车控：本文件只保留安吉星 trail 历史行程读取，
// 以及读取行程必需的凭据存储与 token 刷新。无 PIN、无车控指令、
// 无诊断唤醒。历史行程迁移到本地 GPS 行程库并验证后，本文件整体删除。
// 凭据只存 iOS Keychain，绝不进仓库/日志。

enum TrailKeychain {
    private static let service = "com.afu.apex.trail"

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccount as String: key,
         kSecAttrService as String: service]
    }

    static func save(_ value: String, key: String) {
        SecItemDelete(query(key) as CFDictionary)
        var add = query(key)
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func read(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}

/// 历史行程凭据：username + 长期令牌 + VIN（无服务密码，行程读取不需要）
struct TrailCredentials {
    var username: String
    var permToken: String
    var vin: String

    static func load() -> TrailCredentials? {
        guard let u = TrailKeychain.read("username"), !u.isEmpty,
              let p = TrailKeychain.read("permToken"), !p.isEmpty,
              let v = TrailKeychain.read("vin"), !v.isEmpty else { return nil }
        return TrailCredentials(username: u, permToken: p, vin: v)
    }

    func save() {
        TrailKeychain.save(username, key: "username")
        TrailKeychain.save(permToken, key: "permToken")
        TrailKeychain.save(vin, key: "vin")
    }

    static func clear() {
        for k in ["username", "permToken", "vin"] { TrailKeychain.delete(k) }
    }
}

enum TrailError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

// MARK: - 单次行程（www.onstar.com.cn trail 接口，2026-12-16 用户抓包核实）
// Authorization 为裸 access_token（不带 Bearer）；请求带 Referer/移动 UA，
// Cookie 仅 WAF/统计类，有则携带、无则不依赖。轨迹坐标为 GCJ02（高德直显）。

struct OnStarTrip: Identifiable, Hashable {
    var id: String { tripID }
    let tripID: String
    let date: String
    let mileageKm: Double
    let durationMs: Double
    let speedAverage: Double
    let speedMaximum: Double
    let harshAccel: Int
    let harshBrake: Int
    let startTime: String   // "2026-12-15:07:23:57"
    let endTime: String
    let startPOI: String
    let endPOI: String
    let startAddress: String
    let endAddress: String
    var source: String = "legacy_trail"  // legacy_trail / local_gps
    var harshKnown: Bool = true          // GPS 行程无急加减速数据，不造假
    var incomplete: Bool = false
    var startClock: String { String(startTime.suffix(8).prefix(5)) }
    var endClock: String { String(endTime.suffix(8).prefix(5)) }
    var durationText: String {
        let s = Int(durationMs / 1000)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

struct OnStarTrackPoint: Identifiable {
    let id = UUID()
    let lat: Double
    let lon: Double
    let speed: Double
    let time: String
}

/// 历史行程只读客户端：token 刷新 + trail 列表/轨迹，无任何车辆控制能力。
final class TrailHistoryClient {
    static let shared = TrailHistoryClient()
    private var accessToken: String?
    private var expiresAt: Date = .distantPast
    private var cookies: [String: String] = [:]
    private(set) var lastRawResponse: Data?

    func reset() {
        accessToken = nil
        expiresAt = .distantPast
        cookies = [:]
    }

    /// 用长期令牌换 access_token（行程接口鉴权必需；服务端轮换令牌时安全保存）
    private func ensureToken(cred: TrailCredentials) async throws {
        if accessToken != nil && Date() < expiresAt.addingTimeInterval(-180) { return }
        guard let url = URL(string: "https://api.shanghaionstar.com/sos/miniapp/v1/oauth/refresh") else {
            throw TrailError.message("接口地址错误")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("Mac_OS_wx111113_zh-CN_Mac17,4_jGQrHX0vOjmM3aDe4AvAmw==", forHTTPHeaderField: "CLIENT-INFO")
        req.setValue("11.1.3", forHTTPHeaderField: "CLIENT-VERSION")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(
            withJSONObject: ["permToken": cred.permToken, "username": cred.username])
        let (data, response) = try await URLSession.shared.data(for: req)
        let httpCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let d = obj as? [String: Any] else {
            throw TrailError.message("历史行程登录返回非 JSON（HTTP \(httpCode)），请稍后再试")
        }
        guard (d["bizCode"] as? String) == "E0000" else {
            throw TrailError.message("历史行程登录失效：\(d["bizMsg"] as? String ?? d["bizCode"] as? String ?? "未知错误")。长期令牌可能已作废（小程序重新登录会让旧令牌失效），请重新获取后填入。")
        }
        let biz = d["bizData"] as? [String: Any] ?? [:]
        if let status = biz["statusCode"], "\(status)" != "200", let msg = biz["message"] as? String {
            throw TrailError.message("历史行程登录失效：\(msg)。请重新获取长期令牌后填入。")
        }
        guard let inner = biz["data"] as? [String: Any],
              let token = inner["access_token"] as? String else {
            throw TrailError.message("历史行程登录响应缺少 token，请稍后再试")
        }
        accessToken = token
        let expiresMs = (inner["expires_in"] as? NSNumber)?.doubleValue ?? 1_800_000
        expiresAt = Date().addingTimeInterval(expiresMs / 1000)
        // 令牌轮换：服务端返回新长期令牌时保存到钥匙串（不记录新旧值）
        if let rotated = inner["perm_token"] as? String,
           !rotated.isEmpty, rotated != cred.permToken {
            var updated = cred
            updated.permToken = rotated
            updated.save()
        }
    }

    /// 只验证凭据（刷新 token），成功即算历史行程通道可用
    func validate(cred: TrailCredentials) async throws {
        reset()
        try await ensureToken(cred: cred)
    }

    private func trailGET(path: String, cred: TrailCredentials) async throws -> (obj: Any, raw: Data) {
        try await ensureToken(cred: cred)
        // 先裸 token（抓包实测形式），被拒再试 Bearer
        for bearer in [false, true] {
            guard let url = URL(string: "https://www.onstar.com.cn" + path) else {
                throw TrailError.message("行程接口地址错误")
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 30
            req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            req.setValue("https://www.onstar.com.cn/mweb/ma80/recenttravel/", forHTTPHeaderField: "Referer")
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
                         forHTTPHeaderField: "User-Agent")
            if let t = accessToken {
                req.setValue(bearer ? "Bearer " + t : t, forHTTPHeaderField: "Authorization")
            }
            if !cookies.isEmpty {
                req.setValue(cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; "),
                             forHTTPHeaderField: "Cookie")
            }
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let http = response as? HTTPURLResponse,
               let setCookie = http.value(forHTTPHeaderField: "Set-Cookie") {
                for part in setCookie.split(separator: ",") {
                    let pair = part.split(separator: ";").first ?? ""
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 {
                        cookies[String(kv[0]).trimmingCharacters(in: .whitespaces)] =
                            String(kv[1]).trimmingCharacters(in: .whitespaces)
                    }
                }
            }
            if code == 401 || code == 403 {
                if !bearer { continue }
                throw TrailError.message("行程接口拒绝访问（HTTP \(code)），登录可能已失效，请重新填入历史行程凭据")
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) else {
                if !bearer { continue }
                throw TrailError.message("行程接口返回非 JSON（HTTP \(code)）")
            }
            if let dict = obj as? [String: Any], let biz = dict["bizCode"] as? String, biz != "E0000" {
                if !bearer { continue }
                throw TrailError.message("行程获取失败：\(biz) \(dict["bizMsg"] as? String ?? "")")
            }
            return (obj, data)
        }
        throw TrailError.message("行程获取失败")
    }

    /// 行程列表：按日期分组分页（pn 页码，ps 每页日期组数）
    func trips(cred: TrailCredentials, page: Int, pageSize: Int = 5)
        async throws -> (groups: [(date: String, trips: [OnStarTrip])], pageCount: Int, total: Int) {
        let (obj, raw) = try await trailGET(
            path: "/mssos/sos/trail/v2/trip/home/show/mobile?pn=\(page)&ps=\(pageSize)&selectFlag=false",
            cred: cred)
        lastRawResponse = raw
        guard let dict = obj as? [String: Any], let data = dict["data"] as? [String: Any] else {
            throw TrailError.message("行程数据格式异常")
        }
        func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "") ?? 0 }
        var groups: [(String, [OnStarTrip])] = []
        for g in (data["trips"] as? [[String: Any]] ?? []) {
            let date = g["date"] as? String ?? ""
            let list = (g["list"] as? [[String: Any]] ?? []).map { t in
                OnStarTrip(
                    tripID: t["tripID"] as? String ?? UUID().uuidString,
                    date: date,
                    mileageKm: num(t["tripMileage"]),
                    durationMs: num(t["tripTime"]),
                    speedAverage: num(t["speedAverage"]),
                    speedMaximum: num(t["speedMaximum"]),
                    harshAccel: Int(num(t["haCounter"])),
                    harshBrake: Int(num(t["hbCounter"])),
                    startTime: t["firstRecordTimstm"] as? String ?? "",
                    endTime: t["lastRecordTimstm"] as? String ?? "",
                    startPOI: t["ignitionPOI"] as? String ?? "未知起点",
                    endPOI: t["parkPOI"] as? String ?? "未知终点",
                    startAddress: t["ignitionPOIAddress"] as? String ?? "",
                    endAddress: t["parkPOIAddress"] as? String ?? "")
            }
            if !list.isEmpty { groups.append((date, list)) }
        }
        return (groups, Int(num(data["pageCount"])), Int(num(data["rowsCount"])))
    }

    /// 迁移用：行程列表 + 原始响应（备份追溯）
    func tripsWithRaw(cred: TrailCredentials, page: Int, pageSize: Int = 5)
        async throws -> (groups: [(date: String, trips: [OnStarTrip])], pageCount: Int, total: Int, raw: Data?) {
        let r = try await trips(cred: cred, page: page, pageSize: pageSize)
        return (r.groups, r.pageCount, r.total, lastRawResponse)
    }

    /// 单次行程轨迹点（GCJ02）
    func tripTrack(cred: TrailCredentials, tripID: String) async throws -> [OnStarTrackPoint] {
        let encoded = tripID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? tripID
        let (obj, _) = try await trailGET(
            path: "/mssos/sos/trail/v2/vehicles/trip/track?tripId=\(encoded)", cred: cred)
        let arr: [[String: Any]]
        if let a = obj as? [[String: Any]] { arr = a }
        else if let d = obj as? [String: Any] { arr = d["data"] as? [[String: Any]] ?? [] }
        else { arr = [] }
        return arr.compactMap { p in
            guard let lat = Double(p["LATITUDE"] as? String ?? ""),
                  let lon = Double(p["LONGITUDE"] as? String ?? "") else { return nil }
            return OnStarTrackPoint(lat: lat, lon: lon,
                                    speed: Double(p["avgSpeed"] as? String ?? "") ?? 0,
                                    time: p["CREATE_DATE"] as? String ?? "")
        }
    }
}
