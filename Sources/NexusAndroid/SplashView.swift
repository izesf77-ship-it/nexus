import SwiftUI
import Foundation

/// Same proportions as NexusMark on iOS. Basic shapes render without
/// UIKit, a resource lookup, or a startup-time network/bitmap dependency.
struct NXBrandMark: View {
    let size: CGFloat

    var body: some View {
        let w = size * 0.68
        return ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(NXPalette.brandGradient)
            Capsule().fill(Color.white).frame(width: w * 0.52, height: w * 0.075)
                .offset(y: -w * 0.17)
            edge(w, sign: -1)
            edge(w, sign: 1)
            node(w).offset(x: -w * 0.26, y: -w * 0.17)
            node(w).offset(x: w * 0.26, y: -w * 0.17)
            node(w).offset(y: w * 0.21)
            Circle().fill(Color(hex: 0x22D3EE)).frame(width: w * 0.09, height: w * 0.09)
                .offset(y: -w * 0.0433)
        }.frame(width: size, height: size)
         .shadow(color: Color(hex: 0x4F46E5).opacity(0.28), radius: size * 0.14, y: size * 0.06)
    }

    private func node(_ w: CGFloat) -> some View {
        Circle().fill(Color.white).frame(width: w * 0.17, height: w * 0.17)
    }

    private func edge(_ w: CGFloat, sign: CGFloat) -> some View {
        Capsule().fill(Color.white).frame(width: w * 0.4604, height: w * 0.075)
            .rotationEffect(.degrees(-55.62 * Double(sign)))
            .offset(x: w * 0.13 * sign, y: w * 0.02)
    }
}

struct SplashView: View {
    @AppStorage("nexus.animations") private var animations = true
    @State private var delayed = false
    @State private var slow = false

    var body: some View {
        ZStack {
            Color(hex: 0x070A25).ignoresSafeArea()
            LinearGradient(colors: [Color(hex: 0x070A25), Color(hex: 0x171744), Color(hex: 0x070A25)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            GeometryReader { proxy in
                let compact = proxy.size.height < 430
                VStack(spacing: compact ? 10 : 22) {
                    NXBrandMark(size: compact ? 66 : 104)
                        .shadow(color: Color(hex: 0x5C50FF).opacity(0.35), radius: 25)
                    Text("NEXUS")
                        .font(.system(size: compact ? 19 : 23, weight: .bold))
                        .tracking(5)
                        .foregroundStyle(.white)
                    // Reserve the space so a delayed status does not shift the logo.
                    VStack(spacing: 10) {
                        if delayed {
                            ProgressView().tint(Color(hex: 0xABA9FF))
                            Text(slow ? "Подключение занимает больше времени…" : "Восстанавливаем сессию…")
                                .font(.system(size: 14))
                                .multilineTextAlignment(.center)
                                .foregroundStyle(Color(hex: 0xD4D5FA))
                        }
                    }
                    .frame(height: 76)
                    .padding(.horizontal, 22)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .offset(y: compact ? 0 : min(73, (proxy.size.height - 310) / 2))
            }
        }
        .task {
            do {
                try await Task.sleep(nanoseconds: 650_000_000)
                withAnimation(animations ? .easeOut(duration: 0.18) : nil) { delayed = true }
                try await Task.sleep(nanoseconds: 3_350_000_000)
                slow = true
            } catch { return }
        }
    }
}
