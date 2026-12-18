import SwiftUI
import Foundation

/// Shared with login. Cache only the public mark and keep file I/O off the UI thread.
private actor LaunchArtwork {
    static let shared = LaunchArtwork()
    private var bytes: Data?

    func load() -> Data? {
        if let bytes { return bytes }
        guard let path = AndroidBridge.launchLogoPath() else { return nil }
        bytes = try? Data(contentsOf: URL(fileURLWithPath: path))
        return bytes
    }
}

struct NXLaunchMark: View {
    let size: CGFloat
    @State private var logo: Image?
    @State private var loaded = false

    var body: some View {
        ZStack {
            if let logo {
                logo.resizable().scaledToFit()
            } else if loaded {
                Text("N")
                    .font(.system(size: size * 0.62, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(LinearGradient(colors: [Color(hex: 0x918AFF), Color(hex: 0x4738DC)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: size * 0.29))
            } else {
                ProgressView().tint(Color(hex: 0x918AFF))
            }
        }
        .frame(width: size, height: size)
        .task {
            if let data = await LaunchArtwork.shared.load(), !Task.isCancelled {
                logo = NXImageTools.image(from: data)
            }
            loaded = true
        }
    }
}

struct SplashView: View {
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
                    NXLaunchMark(size: compact ? 66 : 104)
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
                withAnimation(.easeOut(duration: 0.18)) { delayed = true }
                try await Task.sleep(nanoseconds: 3_350_000_000)
                slow = true
            } catch { return }
        }
    }
}
