import SwiftUI

/// APEX 开屏动画（照 AUTORA 参考视频布局，约 1 秒）：
/// 黑底 APEX 白字 + 荧光副标题「弯心数据平台」+ 大号荧光 A（弯心弧线扫过）
/// + A 下横线展开 + 底部椭圆扫光 + 底部进度线，淡出进首页。
/// 覆盖层方式：首页在底下正常加载，动画不阻塞数据。
struct SplashView: View {
    @State private var titleIn = false      // 品牌名/副标题淡入上浮
    @State private var aIn = false          // 大 A 淡入放大
    @State private var sweep: CGFloat = 0   // 弯心弧线扫光进度 0→1
    @State private var ellipseTrim: CGFloat = 0
    @State private var progress: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer().frame(height: 150)
                Text("APEX")
                    .font(.system(size: 40, weight: .heavy))
                    .tracking(10)
                    .foregroundColor(.white)
                    .opacity(titleIn ? 1 : 0)
                    .offset(y: titleIn ? 0 : 14)
                Text("弯心数据平台")
                    .font(.system(size: 13, weight: .medium))
                    .tracking(4)
                    .foregroundColor(DT.accent)
                    .padding(.top, 10)
                    .opacity(titleIn ? 1 : 0)
                Spacer().frame(height: 90)
                // 大 A + 弯心弧线
                ZStack {
                    Text("A")
                        .font(.system(size: 110, weight: .heavy))
                        .foregroundColor(DT.accent)
                        .shadow(color: DT.accent.opacity(0.55), radius: 18)
                    ApexArcShape()
                        .trim(from: 0, to: sweep)
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .frame(width: 190, height: 60)
                        .offset(y: 22)
                        .shadow(color: .white.opacity(0.8), radius: 6)
                }
                .opacity(aIn ? 1 : 0)
                .scaleEffect(aIn ? 1 : 0.82)
                // A 下横线展开
                Capsule()
                    .fill(DT.accent)
                    .frame(width: sweep * 64, height: 5)
                    .padding(.top, 6)
                Spacer().frame(height: 54)
                // 底部椭圆扫光
                Ellipse()
                    .trim(from: 0, to: ellipseTrim)
                    .stroke(DT.accent.opacity(0.75), lineWidth: 1.5)
                    .frame(width: 230, height: 42)
                Spacer()
                // 底部进度线
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.14)).frame(width: 150, height: 3)
                    Capsule().fill(DT.accent).frame(width: 150 * progress, height: 3)
                }
                .padding(.bottom, 64)
            }
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.35)) { titleIn = true }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.72).delay(0.08)) { aIn = true }
            withAnimation(.easeInOut(duration: 0.65).delay(0.15)) { sweep = 1 }
            withAnimation(.easeInOut(duration: 0.7).delay(0.18)) { ellipseTrim = 1 }
            withAnimation(.easeInOut(duration: 0.85)) { progress = 1 }
        }
    }
}

/// 弯心弧线：横穿大 A 的上凸弧（赛道弯心线）
struct ApexArcShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY),
                       control: CGPoint(x: rect.midX, y: rect.minY - rect.height * 0.55))
        return p
    }
}
