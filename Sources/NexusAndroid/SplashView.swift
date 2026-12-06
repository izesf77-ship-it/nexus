//
//  SplashView.swift
//  NexusAndroid
//
//  Первый экран: тот же знак, что в iOS-сборке, и та же палитра. Пока он
//  висит, Session проверяет, отвечает ли сервер — иначе экран входа выглядел
//  бы рабочим, а любая попытка входа упиралась бы в таймаут.
//

import SwiftUI

struct SplashView: View {
    @State private var appeared = false

    var body: some View {
        ZStack {
            NXPalette.brandGradient.ignoresSafeArea()

            VStack(spacing: 18) {
                Text("N")
                    .font(.system(size: 58, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 112, height: 112)
                    .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 32, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 32, style: .continuous)
                            .stroke(.white.opacity(0.32), lineWidth: 1)
                    }
                    .scaleEffect(appeared ? 1 : 0.88)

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
            withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) {
                appeared = true
            }
        }
    }
}
