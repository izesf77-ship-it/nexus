//
//  NXAvatar.swift
//  NexusAndroid
//
//  Аватар для ленты: фото, если сервер его отдал, инициалы — если нет.
//  В списке чатов аватар рисуется только инициалами (там нет ни одного
//  URL под рукой), но карточке публикации фото нужно: автор без лица
//  читается как заглушка.
//

import SwiftUI
import NexusCore

struct NXAvatar: View {
    let name: String
    var size: CGFloat = 42
    var url: String?

    @Environment(\.nx) var p

    var body: some View {
        ZStack {
            Circle().fill(p.accentSoft)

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
            .foregroundStyle(p.accent)
    }

    private var letters: String {
        let parts = name.split(separator: " ").prefix(2).compactMap { $0.first }
        let value = String(parts).uppercased()
        return value.isEmpty ? "?" : value
    }
}
