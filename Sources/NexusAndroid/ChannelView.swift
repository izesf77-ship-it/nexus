//
//  ChannelView.swift
//  NexusAndroid
//
//  Официальный канал NEXUS. Сообщения пишет сервер, MLS здесь нет: карточки
//  приходят как system_event и не притворяются расшифрованным текстом.
//  Композера нет — ответить в канал нельзя по устройству.
//

import SwiftUI
import NexusCore

struct ChannelView: View {
    let session: Session
    @Environment(\.nx) var p

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 12) {
                        header

                        if session.isLoadingChannel && session.channelMessages.isEmpty {
                            ProgressView().tint(p.accent).padding(.top, 40)
                        }

                        ForEach(session.channelMessages) { message in
                            card(message)
                        }

                        if !session.isLoadingChannel && session.channelMessages.isEmpty {
                            Text("Пока нет публикаций")
                                .font(.system(size: 13))
                                .foregroundStyle(p.textTertiary)
                                .padding(.top, 40)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
            .navigationTitle("Канал")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await session.loadChannel() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(p.accent)
                    }
                }
            }
            .task {
                if session.channelMessages.isEmpty {
                    await session.loadChannel()
                }
            }
        }
    }

    var header: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(NXPalette.brandGradient)
                Text("N")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 64, height: 64)

            HStack(spacing: 5) {
                Text("NEXUS")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(p.text)
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(p.accent)
            }

            Text("Официальный канал компании Zoomix")
                .font(.system(size: 12.5))
                .foregroundStyle(p.textSecondary)

            Text("Обновления, работы на сервере и уведомления безопасности. Ответить в канал нельзя.")
                .font(.system(size: 12))
                .foregroundStyle(p.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.top, 2)
        }
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    func card(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "megaphone.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(p.accent)
                Text(message.system?.kind.uppercased() ?? "NEXUS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
                Spacer(minLength: 0)
                Text(Self.time(message.createdAt))
                    .font(.system(size: 10.5))
                    .foregroundStyle(p.textTertiary)
            }

            Text(message.system?.title ?? message.text)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(p.text)
                .fixedSize(horizontal: false, vertical: true)

            if let body = message.system?.body, !body.isEmpty {
                Text(body)
                    .font(.system(size: 13.5))
                    .foregroundStyle(p.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let fields = message.system?.fields {
                VStack(spacing: 0) {
                    ForEach(fields) { field in
                        HStack(alignment: .top) {
                            Text(field.label)
                                .font(.system(size: 12))
                                .foregroundStyle(p.textTertiary)
                            Spacer(minLength: 10)
                            Text(field.value)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(p.text)
                                .multilineTextAlignment(.trailing)
                        }
                        .padding(.vertical, 6)
                    }
                }
                .padding(.horizontal, 10)
                .background(p.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM, HH:mm"
        formatter.locale = Locale(identifier: "ru_RU")
        return formatter.string(from: date)
    }
}
