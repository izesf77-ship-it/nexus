//
//  SplashView.swift
//  NexusAndroid
//
//  Первый экран: тот же знак, что в iOS-сборке, и та же палитра. Пока он
//  висит, Session проверяет, отвечает ли сервер — иначе экран входа выглядел
//  бы рабочим, а любая попытка входа упиралась бы в таймаут.
//

import SwiftUI
import Foundation

struct SplashView: View {
    @State var appeared = false
    @State var logo: Image?

    var body: some View {
        ZStack {
            NXPalette.brandGradient.ignoresSafeArea()

            VStack(spacing: 18) {
                ZStack {
                    if let logo {
                        logo
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(appeared ? 1 : 0.88)
                    } else {
                        // The real LaunchMark asset is loaded below; never
                        // replace it permanently with a text glyph.
                        ProgressView()
                            .tint(.white)
                    }
                }
                    .frame(width: 112, height: 112)

                VStack(spacing: 6) {
                    Text("NEXUS")
                        .font(.system(size: 26, weight: .heavy))
                        .tracking(7)
                        .foregroundStyle(.white)
                    Text("сквозное шифрование")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                }
                .opacity(appeared ? 1 : 0)
            }
        }
        .onAppear {
            loadBrandMark()
            withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) {
                appeared = true
            }
        }
    }

    private func loadBrandMark() {
        guard logo == nil, let path = AndroidBridge.launchLogoPath() else { return }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            logo = NXImageTools.image(from: data)
        }
    }
}
