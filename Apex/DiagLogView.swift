import SwiftUI
import UIKit

// MARK: - 诊断日志（设置内入口，实车取证导出）
struct DiagLogView: View {
    @ObservedObject private var obd = TelemetryStore.shared
    @ObservedObject private var manager = OBDManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0
    @State private var copied = false
    @State private var copiedStats = false
    @State private var tick = Date()

    private var exportText: String {
        var lines: [String] = []
        lines.append("APEX 诊断日志导出")
        lines.append("导出时间：\(Self.stamp(Date()))")
        lines.append("版本：\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "--") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "--"))")
        lines.append("连接：\(obd.connectedName ?? "未连接") · \(obd.statusText) · 数据有效：\(obd.isDataValid ? "是" : "否")")
        lines.append("挡位：\(obd.gearDisplayText) · 来源：\(manager.gearSourceText)")
        lines.append("")
        lines.append("== 参数最后更新 ==")
        for p in TelemetryParameter.allCases {
            let v = obd.value(p)
            let def = PIDRegistry.definition(p)
            let age = v.lastReceivedAt.map { String(format: "%.1fs前", Date().timeIntervalSince($0)) } ?? "从未"
            let val = v.value.map { String(format: "%.2f%@", $0, v.unit) } ?? "--"
            lines.append("\(def.nameCN) \(val) quality=\(v.quality) supported=\(String(describing: v.supported)) 最后采样=\(age)")
        }
        lines.append("")
        lines.append("== OBD 原始日志（最近 \(manager.diagLog.count) 条）==")
        lines.append(manager.diagLogText)
        lines.append("")
        lines.append("== 操作日志（最近 \(OpLogStore.lines.count) 条）==")
        lines.append(OpLogStore.lines.joined(separator: "\n"))
        return lines.joined(separator: "\n")
    }

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: d)
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: DT.cardSpacing) {
                    HStack(alignment: .top) {
                        PageHeader(title: "诊断日志", subtitle: "实车取证 · 本地记录不上传")
                        Spacer()
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                                .frame(width: 42, height: 42)
                                .background(.ultraThinMaterial, in: Circle())
                        }.buttonStyle(PressScaleStyle())
                    }
                    summaryCard
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = exportText
                            copied = true
                        } label: {
                            Label(copied ? "已复制" : "复制全部", systemImage: "doc.on.doc")
                                .font(.subheadline).bold().foregroundColor(.black)
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(DT.accent, in: Capsule())
                        }.buttonStyle(PressScaleStyle())
                        ShareLink(item: exportText) {
                            Label("导出分享", systemImage: "square.and.arrow.up")
                                .font(.subheadline).bold().foregroundColor(.white)
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(Color.white.opacity(0.12), in: Capsule())
                        }.buttonStyle(PressScaleStyle())
                        Button {
                            manager.clearDiagLog()
                            copied = false
                        } label: {
                            Label("清空", systemImage: "trash")
                                .font(.subheadline).foregroundColor(DT.textSub)
                                .padding(.horizontal, 16).padding(.vertical, 13)
                                .background(Color.white.opacity(0.08), in: Capsule())
                        }.buttonStyle(PressScaleStyle())
                    }
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = manager.diagStats.exportJSON(
                                appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "--")
                            copiedStats = true
                        } label: {
                            Label(copiedStats ? "统计已复制" : "导出 OBD 结构化统计", systemImage: "chart.bar.doc.horizontal")
                                .font(.subheadline).bold().foregroundColor(.white)
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(Color.white.opacity(0.12), in: Capsule())
                        }.buttonStyle(PressScaleStyle())
                        ShareLink(item: manager.diagStats.exportJSON(
                            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "--")) {
                            Label("分享统计 JSON", systemImage: "square.and.arrow.up")
                                .font(.subheadline).bold().foregroundColor(.white)
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(Color.white.opacity(0.12), in: Capsule())
                        }.buttonStyle(PressScaleStyle())
                    }
                    Picker("", selection: $tab) {
                        Text("OBD 原始").tag(0)
                        Text("操作日志").tag(1)
                        Text("参数状态").tag(2)
                    }
                    .pickerStyle(.segmented)
                    logBody
                }
                .padding(DT.pagePadding)
            }
            .background(ApexBackground())
            .navigationBarHidden(true)
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { tick = $0 }
        }
    }

    private var summaryCard: some View {
        GlassCard(radius: 24) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().fill(obd.isDataValid ? DT.accent : DT.textAux).frame(width: 9, height: 9)
                    Text(obd.isDataValid ? "\(obd.connectedName ?? "OBD") · 实时数据正常" : obd.statusText)
                        .font(.subheadline).bold().foregroundColor(.white)
                    Spacer()
                    Text(obd.gearDisplayText)
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                        .foregroundColor(DT.accent)
                }
                Text("挡位来源：\(manager.gearSourceText)")
                    .font(.caption).foregroundColor(DT.textSub)
                Text("原始日志 \(manager.diagLog.count) 条 · 操作日志 \(OpLogStore.lines.count) 条 · \(Self.stamp(tick))")
                    .font(.caption).foregroundColor(DT.textAux).monospacedDigit()
            }
        }
    }

    @ViewBuilder private var logBody: some View {
        if tab == 2 {
            GlassCard(radius: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(TelemetryParameter.allCases, id: \.self) { p in
                        let v = obd.value(p)
                        let def = PIDRegistry.definition(p)
                        HStack {
                            Text(def.nameCN).font(.caption).foregroundColor(.white)
                            Spacer()
                            Text(v.value.map { String(format: "%.1f%@", $0, v.unit) } ?? "--")
                                .font(.caption).bold().foregroundColor(.white).monospacedDigit()
                            Text(v.lastReceivedAt.map { String(format: "%.0fs前", tick.timeIntervalSince($0)) } ?? "从未")
                                .font(.caption2).foregroundColor(DT.textAux).monospacedDigit()
                                .frame(width: 52, alignment: .trailing)
                        }
                    }
                }
            }
        } else {
            let lines = tab == 0 ? manager.diagLog : OpLogStore.lines
            GlassCard(radius: 24) {
                if lines.isEmpty {
                    Text("暂无日志").font(.caption).foregroundColor(DT.textAux)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(DT.textSub)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }
}
