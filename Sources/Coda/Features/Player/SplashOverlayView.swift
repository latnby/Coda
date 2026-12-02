import SwiftUI

/// 开屏动画（0.5.0，机制照 MELUNE 的 SplashOverlay，换龙音乐白龙徽标）。
/// 只冷启动播一次：1950ms 后自动消失，45ms 后淡入；点任意处或右上角
/// 「跳过」可提前关闭，淡出 320–380ms。全屏浮层，不阻塞底下应用的
/// 加载与交互（浮层本身就是覆盖层，应用照常启动）。
struct SplashOverlayView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = true
    @State private var revealed = false
    @State private var dismissed = false

    var body: some View {
        if visible {
            ZStack {
                // 深底 + 轻微光晕，衬白龙图标。
                LinearGradient(
                    colors: [Color(red: 0.05, green: 0.06, blue: 0.10),
                             Color(red: 0.10, green: 0.11, blue: 0.18)],
                    startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
                VStack(spacing: 22) {
                    SplashAppIconImage()
                        .frame(width: 96, height: 96)
                        .shadow(color: .white.opacity(0.25), radius: 24)
                    VStack(spacing: 6) {
                        Text("Dragon Music")
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .tracking(1.5)
                            .foregroundStyle(.white)
                        Text("龙音乐")
                            .font(.system(size: 15, weight: .medium))
                            .tracking(8)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .opacity(revealed ? 1 : 0)
                .scaleEffect(revealed ? 1 : 0.94)
                .animation(.easeOut(duration: 0.45), value: revealed)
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
            .onAppear {
                if reduceMotion {
                    visible = false
                    dismissed = true
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                    revealed = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.95) {
                    dismiss()
                }
            }
            .transition(.opacity)
            .zIndex(100)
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

/// 应用图标（白龙）。与 AboutView 的 AppIconImage 同一路子：从 Info.plist
/// 的 CFBundleIcons 里取主图标文件。
private struct SplashAppIconImage: View {
    var body: some View {
        if let icon = Self.primaryIcon {
            Image(uiImage: icon)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        } else {
            Image(systemName: "music.note")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.white)
        }
    }

    private static let primaryIcon: UIImage? = {
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let icons = Bundle.main.object(forInfoDictionaryKey: key) as? [String: Any],
                  let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
                  let name = (primary["CFBundleIconFiles"] as? [String])?.last,
                  let image = UIImage(named: name) else { continue }
            return image
        }
        return nil
    }()
}
