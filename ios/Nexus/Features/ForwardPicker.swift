//
//  ForwardPicker.swift
//  NEXUS
//
//  Выбор чата для пересылки. Список — тот же, что на главном экране, но без
//  официального канала: переслать туда сообщение нельзя, сервер его отклонит.
//

import SwiftUI

struct ForwardPicker: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    let message: ChatMessage
    let sourceTitle: String
    let sourceVerified: Bool

    @State private var query = ""
    @State private var sending = false
    @State private var failed = false

    private var chats: [ChatItem] {
        session.chats.filter { !$0.official }
    }

    private var filtered: [ChatItem] {
        let value = query.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return chats }
        return chats.filter { $0.title.localizedCaseInsensitiveContains(value) }
    }

    var body: some View {
        NavigationStack {
            List {
                if failed { Text("Не удалось открыть Избранное").foregroundStyle(.red) }
                if !session.chatModels.values.contains(where: { $0.isSaved }) && query.isEmpty {
                    Button {
                        sending = true
                        Task {
                            defer { sending = false }
                            do {
                                let target = try await session.api.savedMessages()
                                guard target.isSaved, target.createdBy == session.userId else { failed = true; return }
                                await session.forward(message, from: sourceTitle, fromVerified: sourceVerified, to: target)
                                await session.refreshChats()
                                dismiss()
                            } catch { failed = true }
                        }
                    } label: { Label("Избранное", systemImage: "bookmark.fill") }.disabled(sending)
                }
                if filtered.isEmpty && !query.isEmpty {
                    Text("Нет диалогов. Начните разговор, чтобы переслать сообщение.")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(filtered) { item in
                        Button {
                            forward(to: item)
                        } label: {
                            row(item)
                        }
                        .buttonStyle(.plain)
                        .disabled(sending)
                        .listRowBackground(NXColor.card)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(NXColor.bg)
            .searchable(text: $query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Кому переслать")
            .navigationTitle("Переслать")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .overlay {
                if sending {
                    ProgressView().tint(NXColor.accent)
                        .padding(18)
                        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }
    }

    private func row(_ item: ChatItem) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: item.title, size: 44, url: item.peerAvatar)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(item.title)
                        .font(NXFont.chatName)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    if item.official || item.verified {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                    }
                }
                Text(item.preview)
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Image(systemName: "arrowshape.turn.up.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(NXColor.accent)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private func forward(to item: ChatItem) {
        guard let chat = session.chatModels[item.id] else { return }
        sending = true
        Task {
            await session.forward(message, from: sourceTitle,
                                  fromVerified: sourceVerified, to: chat)
            dismiss()
        }
    }
}
