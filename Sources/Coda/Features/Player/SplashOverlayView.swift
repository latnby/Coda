import SwiftUI

/// 开屏动画（0.5.1 实装空间一版的设计：瓷白盘龙凝现）。
/// 黑场中龙身由虚到实凝现，一道光扫过龙身，两圈声纹荡开，
/// 「龙音乐」逐字落定，下方 DRAGON MUSIC 小字与发丝进度线收尾。
/// 只冷启动播一次：约 2.0s 后自动消失；点任意处或右上角「跳过」
/// 可提前关闭，淡出 0.34s。全屏浮层，不阻塞底下应用的加载。
struct SplashOverlayView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = true
    @State private var dismissed = false
    // 编排状态
    @State private var condensed = false   // 龙凝现：模糊→清晰、放大→归位
    @State private var sweepX: CGFloat = -220 // 光扫位置
    @State private var ring1 = false       // 声纹圈一
    @State private var ring2 = false       // 声纹圈二
    @State private var charsShown = 0      // 已落定的字数（龙/音/乐）
    @State private var captionShown = false
    @State private var progress: CGFloat = 0

    private let dragonSize: CGFloat = 300

    var body: some View {
        if visible {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 20) {
                    // 龙 + 光扫 + 声纹
                    ZStack {
                        // 两圈声纹（在龙身后荡开）
                        Circle()
                            .stroke(Color.white.opacity(ring1 ? 0 : 0.40), lineWidth: 1.5)
                            .frame(width: dragonSize * 0.72, height: dragonSize * 0.72)
                            .scaleEffect(ring1 ? 1.65 : 0.72)
                        Circle()
                            .stroke(Color.white.opacity(ring2 ? 0 : 0.30), lineWidth: 1.5)
                            .frame(width: dragonSize * 0.72, height: dragonSize * 0.72)
                            .scaleEffect(ring2 ? 1.65 : 0.72)
                        Image("SplashDragon")
                            .resizable()
                            .scaledToFit()
                            .frame(width: dragonSize, height: dragonSize)
                            .blur(radius: condensed ? 0 : 16)
                            .opacity(condensed ? 1 : 0)
                            .scaleEffect(condensed ? 1 : 1.07)
                        // 一道光斜扫过画面（overlay 混合：黑处不变，龙身上提亮）
                        Rectangle()
                            .fill(LinearGradient(
                                colors: [.clear, .white.opacity(0.85), .clear],
                                startPoint: .leading, endPoint: .trailing))
                            .frame(width: 110, height: dragonSize * 1.5)
                            .rotationEffect(.degrees(18))
                            .offset(x: sweepX)
                            .blendMode(.overlay)
                            .opacity(0.8)
                    }
                    .frame(width: dragonSize, height: dragonSize)
                    .clipped()
                    // 字标：龙音乐逐字落定
                    VStack(spacing: 8) {
                        HStack(spacing: 10) {
                            ForEach(Array("龙音乐".enumerated()), id: \.offset) { index, ch in
                                Text(String(ch))
                                    .font(.system(size: 34, weight: .bold))
                                    .foregroundStyle(.white)
                                    .opacity(charsShown > index ? 1 : 0)
                                    .offset(y: charsShown > index ? 0 : 10)
                            }
                        }
                        Text("DRAGON MUSIC")
                            .font(.system(size: 11, weight: .medium))
                            .tracking(6)
                            .foregroundStyle(.white.opacity(0.6))
                            .opacity(captionShown ? 1 : 0)
                    }
                    // 发丝进度线收尾
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule().fill(Color.white.opacity(0.85))
                            .frame(width: 120 * progress)
                    }
                    .frame(width: 120, height: 2)
                    .padding(.top, 6)
                }
            }
            .ignoresSafeArea()
            .overlay(alignment: .topTrailing) {
                Button("跳过") { dismiss() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.white.opacity(0.12), in: Capsule())
                    .padding(.top, 54)
                    .padding(.trailing, 20)
            }
            .onTapGesture { dismiss() }
            .onAppear { runChoreography() }
            .transition(.opacity)
            .zIndex(100)
        }
    }

    private func runChoreography() {
        if reduceMotion {
            visible = false
            dismissed = true
            return
        }
        // 0.05s 起：龙凝现（0.9s）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withAnimation(.easeOut(duration: 0.9)) { condensed = true }
        }
        // 0.7s 起：光扫过龙身（0.55s）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            withAnimation(.easeInOut(duration: 0.55)) { sweepX = 220 }
        }
        // 声纹两圈：0.85s / 1.15s 荡开
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
            withAnimation(.easeOut(duration: 0.9)) { ring1 = true }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) {
            withAnimation(.easeOut(duration: 0.9)) { ring2 = true }
        }
        // 字标逐字落定：1.0 / 1.12 / 1.24s
        for i in 0..<3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 + Double(i) * 0.12) {
                withAnimation(.easeOut(duration: 0.3)) { charsShown = i + 1 }
            }
        }
        // 1.45s：英文小字浮现
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.45) {
            withAnimation(.easeOut(duration: 0.35)) { captionShown = true }
        }
        // 进度线：0.1s 起 1.8s 走满
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation(.linear(duration: 1.8)) { progress = 1 }
        }
        // 2.0s：自动收
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            dismiss()
        }
    }

    private func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        withAnimation(.easeOut(duration: 0.34)) {
            visible = false
        }
    }
}
