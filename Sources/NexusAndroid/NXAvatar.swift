//
//  NXAvatar.swift
//  NexusAndroid
//
//  Общий аватар чатов, профилей и ленты.

import SwiftUI
import NexusCore

struct NXAvatar: View {
    let name: String
    var size: CGFloat = 42
    var url: String?

    private var colors: [Color] {
        let pair = NXAvatarPalette.colors(for: name)
        return [Color(hex: pair.0), Color(hex: pair.1)]
    }

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))

            if let link = url.flatMap(FeedMediaURL.url) {
                AsyncImage(url: link) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        initials
                    }
                }
            } else {
                initials
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var initials: some View {
        Text(letters)
            .font(.system(size: size * 0.36, weight: .semibold))
            .foregroundStyle(.white)
    }

    private var letters: String {
        let parts = name.split(separator: " ").prefix(2).compactMap { $0.first }
        let value = String(parts).uppercased()
        return value.isEmpty ? "?" : value
    }
}
