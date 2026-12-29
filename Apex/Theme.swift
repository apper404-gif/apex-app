import SwiftUI

// APEX 设计规范：竞速科技 × 液态玻璃。深黑 #101114 + 荧光黄绿 #DFFF00，大圆角。
enum DT {
    static let bg = Color(red: 0x10 / 255, green: 0x11 / 255, blue: 0x14 / 255)
    static let card = Color(red: 0x25 / 255, green: 0x26 / 255, blue: 0x29 / 255)
    static let card2 = Color(red: 0x1B / 255, green: 0x1C / 255, blue: 0x20 / 255)
    static let accent = Color(red: 0xDF / 255, green: 1.0, blue: 0)
    static let cyan = Color(red: 0.35, green: 0.75, blue: 1.0)
    static let textSub = Color(red: 0xA1 / 255, green: 0xA1 / 255, blue: 0xA6 / 255)
    static let textAux = Color(red: 0x70 / 255, green: 0x71 / 255, blue: 0x77 / 255)
    static let ok = Color(red: 0x35 / 255, green: 0xD6 / 255, blue: 0x7A / 255)
    static let warn = Color(red: 1.0, green: 0xB5 / 255, blue: 0x47 / 255)
    static let error = Color(red: 1.0, green: 0x4D / 255, blue: 0x4F / 255)
    static let pagePadding: CGFloat = 18
    static let cardSpacing: CGFloat = 12
    static let cardRadius: CGFloat = 28
}

/// 液态玻璃卡片：半透明材质 + 大圆角 + 细描边高光
struct GlassCard<Content: View>: View {
    var radius: CGFloat = DT.cardRadius
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .background(DT.card.opacity(0.45),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.04)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1)
                .allowsHitTesting(false))
    }
}

/// 核心层 TripLocal 复用的旧卡片容器名（保持核心文件不改）
struct DCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { GlassCard { content } }
}

struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// 页面背景：深黑 + 顶部荧光绿/深蓝光晕
struct ApexBackground: View {
    var body: some View {
        ZStack {
            DT.bg
            RadialGradient(colors: [DT.accent.opacity(0.14), .clear],
                           center: .topLeading, startRadius: 10, endRadius: 420)
            RadialGradient(colors: [Color.blue.opacity(0.12), .clear],
                           center: .bottomTrailing, startRadius: 10, endRadius: 460)
        }
        .ignoresSafeArea()
    }
}

struct PageHeader: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 30, weight: .bold)).foregroundColor(.white)
            Text(subtitle).font(.subheadline).foregroundColor(DT.textSub)
        }
    }
}

/// 数值格式化：无值一律 --，不填 0 不造假
func fmt(_ v: Int?) -> String { v.map(String.init) ?? "--" }
func fmt(_ v: Double?, digits: Int = 1) -> String {
    v.map { String(format: "%.\(digits)f", $0) } ?? "--"
}

/// 核心层日志入口（APEX 本地记录最近 200 条，不上传）
enum OpLogStore {
    enum Category: String { case obd, dtc, trail, error, app }
    private static let key = "apex.oplog"
    static func log(_ category: Category, _ message: String, result: String? = nil) {
        let line = "[\(category.rawValue)] \(message)\(result.map { "（\($0)）" } ?? "")"
        var lines = UserDefaults.standard.stringArray(forKey: key) ?? []
        lines.append(line)
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        UserDefaults.standard.set(lines, forKey: key)
    }
    static var lines: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
}
