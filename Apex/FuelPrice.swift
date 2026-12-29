import Foundation

// 南京成品油指导价（移植 DriveOS FuelPrice.swift：公开油价源抓取解析；
// 各源价格有出入，抓取失败回退用户手动单价，不造假）
// 来源页：油价之家南京页，数据为各地统一指导价口径，随发改委调价窗口变动。
struct NanjingFuelPrice: Codable {
    var price92: Double
    var price95: Double
    var price98: Double
    var adjustDate: String   // 最近调价日期 yyyy-MM-dd
    var fetchedAt: Date

    func price(for grade: Int) -> Double {
        switch grade {
        case 92: return price92
        case 98: return price98
        default: return price95
        }
    }
}

final class FuelPriceService: ObservableObject {
    static let shared = FuelPriceService()
    @Published private(set) var current: NanjingFuelPrice?
    @Published private(set) var fetching = false
    private let key = "apex.nanjingFuelPrice"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let cached = try? JSONDecoder().decode(NanjingFuelPrice.self, from: data) {
            current = cached
        }
    }

    /// 缓存超过 12 小时才重新抓（调价约 10 个工作日一次）
    func refreshIfNeeded() async {
        if let c = current, Date().timeIntervalSince(c.fetchedAt) < 12 * 3600 { return }
        await refresh()
    }

    func refresh() async {
        guard !fetching else { return }
        await MainActor.run { fetching = true }
        defer { Task { @MainActor in fetching = false } }
        guard let url = URL(string: "https://youjia.hljcgc.com/nanjing.html") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8),
              let parsed = Self.parse(html) else {
            return // 抓取/解析失败：保留旧缓存或回退手动单价，不造假
        }
        await MainActor.run {
            current = parsed
            if let encoded = try? JSONEncoder().encode(parsed) {
                UserDefaults.standard.set(encoded, forKey: key)
            }
        }
    }

    /// 解析「92号汽油为8.05元，95号汽油为8.57元，98号汽油为10.64元」
    /// 与历史表首行调价日期（yyyy-MM-dd）
    static func parse(_ html: String) -> NanjingFuelPrice? {
        func price(_ grade: Int) -> Double? {
            let pattern = "\(grade)号汽油为([0-9]+\\.[0-9]+)元"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let r = Range(m.range(at: 1), in: html) else { return nil }
            return Double(html[r])
        }
        guard let p92 = price(92), let p95 = price(95), let p98 = price(98),
              (5...15).contains(p92), (5...15).contains(p95), (5...20).contains(p98) else {
            return nil
        }
        var adjustDate = ""
        if let regex = try? NSRegularExpression(pattern: "(20[0-9]{2}-[0-9]{2}-[0-9]{2})"),
           let m = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let r = Range(m.range(at: 1), in: html) {
            adjustDate = String(html[r])
        }
        return NanjingFuelPrice(price92: p92, price95: p95, price98: p98,
                                adjustDate: adjustDate, fetchedAt: Date())
    }
}
