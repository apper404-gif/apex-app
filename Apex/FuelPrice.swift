import Foundation

// 南京油价：92/95 号以江苏省发展改革委成品油价格调整公告的最高零售价为准；
// 98 号为企业自主定价，官方公告不公布，只在江苏现行油价表的 92/95 与官方公告
// 同一调价周期（价格一致）时才采用表中的 98 号，避免旧站数据冒充现价。
// 旧来源“油价之家南京页”在 2026-12-29 仍停留在 2026-10-16 的
// 8.05/8.57/10.64，已弃用；江苏现行价为 92 号 7.77、95 号 8.26、98 号 10.33。
struct NanjingFuelPrice: Codable {
    var price92: Double
    var price95: Double
    var price98: Double?
    var adjustDate: String   // 官方公告执行日期 yyyy-MM-dd；未知时为空
    var fetchedAt: Date
    var source: String?

    func price(for grade: Int) -> Double? {
        switch grade {
        case 92: return price92
        case 98: return price98
        default: return price95
        }
    }
}

private struct OfficialFuelPrice {
    var price92: Double
    var price95: Double
    var adjustDate: String
}

private struct MarketFuelPrice {
    var price92: Double
    var price95: Double
    var price98: Double?
    var updatedDate: String
}

final class FuelPriceService: ObservableObject {
    static let shared = FuelPriceService()
    @Published private(set) var current: NanjingFuelPrice?
    @Published private(set) var fetching = false

    // v2：旧缓存来自已停更的油价之家，升级后直接作废，不再显示 8.57 等旧价。
    private let key = "apex.jiangsuFuelPrice.v2"
    private let legacyKey = "apex.nanjingFuelPrice"

    private init() {
        UserDefaults.standard.removeObject(forKey: legacyKey)
        if let data = UserDefaults.standard.data(forKey: key),
           let cached = try? JSONDecoder().decode(NanjingFuelPrice.self, from: data),
           Self.isPlausible(price92: cached.price92, price95: cached.price95, price98: cached.price98),
           !Self.isStaleAdjustDate(cached.adjustDate) {
            current = cached
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// 缓存 6 小时内不重复抓；调价日期过旧的缓存强制刷新，防止停更源长期占位。
    func refreshIfNeeded() async {
        if let c = current,
           Date().timeIntervalSince(c.fetchedAt) < 6 * 3600,
           !Self.isStaleAdjustDate(c.adjustDate) {
            return
        }
        await refresh()
    }

    func refresh() async {
        guard !fetching else { return }
        await MainActor.run { fetching = true }
        defer { Task { @MainActor in fetching = false } }

        async let officialTask = Self.fetchOfficial()
        async let marketTask = Self.fetchMarket()
        let official = await officialTask
        let market = await marketTask
        guard let parsed = Self.combine(official: official, market: market) else {
            // 抓取/校验失败时不保留已确认过旧的缓存；界面回退手动单价，不显示错价。
            if let c = current, Self.isStaleAdjustDate(c.adjustDate) {
                await MainActor.run {
                    current = nil
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
            return
        }
        await MainActor.run {
            current = parsed
            if let encoded = try? JSONEncoder().encode(parsed) {
                UserDefaults.standard.set(encoded, forKey: key)
            }
        }
    }

    // MARK: - 来源合并与校验

    private static func combine(official: OfficialFuelPrice?,
                                market: MarketFuelPrice?) -> NanjingFuelPrice? {
        let now = Date()
        if let official, let market,
           abs(official.price92 - market.price92) <= 0.011,
           abs(official.price95 - market.price95) <= 0.011 {
            // 两源同一周期：92/95 用官方最高零售价，98 用江苏市场零售价。
            return NanjingFuelPrice(price92: official.price92,
                                    price95: official.price95,
                                    price98: market.price98,
                                    adjustDate: official.adjustDate,
                                    fetchedAt: now,
                                    source: "江苏省发改委公告 + 江苏市场零售价")
        }

        // 官方栏目若长期未更新、而江苏表是近两天更新且价格已进入新周期，
        // 采用新表，避免旧公告覆盖新价；调价日期未知就不冒充公告日期。
        if let market, isFreshDate(market.updatedDate, maxAgeDays: 2),
           official == nil || isOlderThan(official!.adjustDate, days: 20) {
            return NanjingFuelPrice(price92: market.price92,
                                    price95: market.price95,
                                    price98: market.price98,
                                    adjustDate: "",
                                    fetchedAt: now,
                                    source: "江苏现行油价表")
        }

        if let official {
            // 98 号无同周期市场价校验时宁可为空，也不沿用旧的 10.64。
            return NanjingFuelPrice(price92: official.price92,
                                    price95: official.price95,
                                    price98: nil,
                                    adjustDate: official.adjustDate,
                                    fetchedAt: now,
                                    source: "江苏省发改委公告")
        }
        return nil
    }

    /// 价格范围与标号价差双重校验，挡住抓错行、吨价误作升价等异常数据。
    static func isPlausible(price92: Double, price95: Double, price98: Double?) -> Bool {
        guard (5.0...12.0).contains(price92),
              (5.2...12.5).contains(price95),
              (0.25...0.85).contains(price95 - price92) else {
            return false
        }
        if let price98 {
            return (6.0...15.0).contains(price98)
                && (0.4...3.2).contains(price98 - price95)
        }
        return true
    }

    private static func isStaleAdjustDate(_ text: String) -> Bool {
        // 空日期来自刚更新的江苏表，不按旧公告处理；有日期则超过 60 天强制复核。
        guard !text.isEmpty else { return false }
        return isOlderThan(text, days: 60)
    }

    private static func isOlderThan(_ text: String, days: Int) -> Bool {
        guard let date = parseDate(text) else { return true }
        return Date().timeIntervalSince(date) > Double(days) * 86_400
    }

    private static func isFreshDate(_ text: String, maxAgeDays: Int) -> Bool {
        guard let date = parseDate(text) else { return false }
        let age = Date().timeIntervalSince(date)
        return age >= -86_400 && age <= Double(maxAgeDays + 1) * 86_400
    }

    private static func parseDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: text)
    }

    // MARK: - 江苏省发改委官方公告

    private static func fetchOfficial() async -> OfficialFuelPrice? {
        // 先从官方栏目发现最新公告；栏目页结构变化时，再用已核实的最新公告兜底，
        // 兜底公告仍受日期与市场表交叉校验，不会无限期冒充现价。
        let columnURLs = [
            "https://fzggw.jiangsu.gov.cn/col/col284/index.html",
            "https://fzggw.jiangsu.gov.cn/col/col91435/index.html?pageNum=0&uid=427101"
        ]
        var candidates: [(date: String, url: URL)] = []
        for text in columnURLs {
            guard let url = URL(string: text),
                  let html = await fetchHTML(url) else { continue }
            candidates.append(contentsOf: announcementLinks(in: html, baseURL: url))
        }

        let unique = Dictionary(grouping: candidates, by: { $0.url.absoluteString })
            .compactMap { $0.value.first }
            .sorted { $0.date > $1.date }
        for candidate in unique.prefix(8) {
            if let html = await fetchHTML(candidate.url),
               let parsed = parseOfficial(html) {
                return parsed
            }
        }

        if let url = URL(string: "https://fzggw.jiangsu.gov.cn/art/2026/12/24/art_284_11879226.html"),
           let html = await fetchHTML(url) {
            return parseOfficial(html)
        }
        return nil
    }

    private static func announcementLinks(in html: String,
                                          baseURL: URL) -> [(date: String, url: URL)] {
        let pattern = #"href\s*=\s*["']([^"']*/art/(20\d{2})/(\d{1,2})/(\d{1,2})/art_\d+_\d+\.html)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(html.startIndex..., in: html)
        return regex.matches(in: html, range: range).compactMap { match in
            guard let hrefRange = Range(match.range(at: 1), in: html),
                  let yearRange = Range(match.range(at: 2), in: html),
                  let monthRange = Range(match.range(at: 3), in: html),
                  let dayRange = Range(match.range(at: 4), in: html),
                  let month = Int(html[monthRange]),
                  let day = Int(html[dayRange]),
                  let url = URL(string: String(html[hrefRange]), relativeTo: baseURL)?.absoluteURL else {
                return nil
            }
            // 只保留链接附近明确标注成品油公告的候选，避免抓到栏目内其他通知。
            let lower = html.index(hrefRange.lowerBound,
                                   offsetBy: -500,
                                   limitedBy: html.startIndex) ?? html.startIndex
            let upper = html.index(hrefRange.upperBound,
                                   offsetBy: 500,
                                   limitedBy: html.endIndex) ?? html.endIndex
            guard html[lower..<upper].contains("成品油价格调整公告") else { return nil }
            let date = String(format: "%@-%02d-%02d", String(html[yearRange]), month, day)
            return (date, url)
        }
    }

    /// 解析官方表格：92#国VIB汽油 10314 7.77 10014（吨价、升价、批发吨价）。
    private static func parseOfficial(_ html: String) -> OfficialFuelPrice? {
        let text = plainText(html).filter { !$0.isWhitespace }
        func literPrice(_ grade: Int) -> Double? {
            let pattern = "\(grade)#国VIB汽油([0-9]{4,5})([0-9]+\\.[0-9]{2})([0-9]{4,5})"
            guard let value = firstCapture(pattern, in: text, group: 2) else { return nil }
            return Double(value)
        }
        guard let price92 = literPrice(92), let price95 = literPrice(95),
              isPlausible(price92: price92, price95: price95, price98: nil) else {
            return nil
        }
        var adjustDate = ""
        if let year = firstCapture(#"自(20\d{2})年\d{1,2}月\d{1,2}日24时起执行"#, in: text, group: 1),
           let month = firstCapture(#"自20\d{2}年(\d{1,2})月\d{1,2}日24时起执行"#, in: text, group: 1),
           let day = firstCapture(#"自20\d{2}年\d{1,2}月(\d{1,2})日24时起执行"#, in: text, group: 1),
           let monthInt = Int(month), let dayInt = Int(day) {
            adjustDate = String(format: "%@-%02d-%02d", year, monthInt, dayInt)
        }
        guard !adjustDate.isEmpty else { return nil }
        return OfficialFuelPrice(price92: price92, price95: price95, adjustDate: adjustDate)
    }

    // MARK: - 江苏现行油价表（补 98 号市场价）

    private static func fetchMarket() async -> MarketFuelPrice? {
        guard let url = URL(string: "https://www.huangjinjiage.cn/golden/120734.html"),
              let html = await fetchHTML(url) else {
            return nil
        }
        return parseMarket(html)
    }

    /// 解析江苏行：江苏油价 7.77 8.26 10.33 7.42，并要求带价格更新时间。
    private static func parseMarket(_ html: String) -> MarketFuelPrice? {
        let text = plainText(html)
        let rowPattern = #"江苏油价\s*([0-9]+\.[0-9]{2})\s+([0-9]+\.[0-9]{2})\s+([0-9]+\.[0-9]{2}|-)\s+([0-9]+\.[0-9]{2})"#
        guard let p92Text = firstCapture(rowPattern, in: text, group: 1),
              let p95Text = firstCapture(rowPattern, in: text, group: 2),
              let p98Text = firstCapture(rowPattern, in: text, group: 3),
              let price92 = Double(p92Text),
              let price95 = Double(p95Text) else {
            return nil
        }
        let price98 = p98Text == "-" ? nil : Double(p98Text)
        guard isPlausible(price92: price92, price95: price95, price98: price98),
              let year = firstCapture(#"价格更新时间[:：]\s*(20\d{2})年\d{1,2}月\d{1,2}日"#, in: text, group: 1),
              let month = firstCapture(#"价格更新时间[:：]\s*20\d{2}年(\d{1,2})月\d{1,2}日"#, in: text, group: 1),
              let day = firstCapture(#"价格更新时间[:：]\s*20\d{2}年\d{1,2}月(\d{1,2})日"#, in: text, group: 1),
              let monthInt = Int(month), let dayInt = Int(day) else {
            return nil
        }
        let updatedDate = String(format: "%@-%02d-%02d", year, monthInt, dayInt)
        return MarketFuelPrice(price92: price92,
                               price95: price95,
                               price98: price98,
                               updatedDate: updatedDate)
    }

    // MARK: - 网络与文本工具

    private static func fetchHTML(_ url: URL) async -> String? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: gb18030)
    }

    private static func plainText(_ html: String) -> String {
        var text = html
        if let regex = try? NSRegularExpression(pattern: "<[^>]+>") {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: " ")
        }
        return text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#35;", with: "#")
    }

    private static func firstCapture(_ pattern: String, in text: String, group: Int) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > group,
              let range = Range(match.range(at: group), in: text) else {
            return nil
        }
        return String(text[range])
    }
}
