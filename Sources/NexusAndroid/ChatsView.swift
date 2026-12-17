//
//  ChatsView.swift
//  NexusAndroid
//
//  Список чатов. Данные приходят из того же `APIClient`, что и на iOS: это не
//  копия, а один и тот же файл `ios/Nexus/Core/API.swift`, собранный в модуль
//  NexusCore.
//

import SwiftUI
import NexusCore

struct ChatsView: View {
    let session: Session
    @Environment(\.nx) var p
    @State var showNewChat = false
    @State var showContacts = false

    /// Channels are temporarily hidden from the UI (including the official
    /// system channel). The server data and MLS state stay untouched.
    private var visibleChats: [APIChat] {
        session.chats.filter { $0.type != "system" }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                p.bg.ignoresSafeArea()

                if visibleChats.isEmpty {
                    emptyState
                } else {
                    list
                }

                Button {
                    showNewChat = true
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(p.accentSolid, in: Circle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 18)
                .padding(.bottom, 18)
            }
            .navigationTitle("Чаты")
            .navigationBarTitleDisplayMode(.large)
            .sheet(isPresented: $showNewChat) {
                NewChatView(session: session)
            }
            .sheet(isPresented: $showContacts) {
                NXContactsScreen(session: session) { showContacts = false }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showContacts = true
                    } label: {
                        Image(systemName: "person.2")
                            .foregroundStyle(p.accent)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await session.reloadChats() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(p.accent)
                    }
                }
            }
        }
    }

    var list: some View {
        List {
            ForEach(visibleChats) { chat in
                Button {
                    Task { await session.open(chat) }
                } label: {
                    row(chat)
                }
                .buttonStyle(.plain)
                .listRowBackground(p.bg)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    func row(_ chat: APIChat) -> some View {
        HStack(spacing: 12) {
            avatar(chat)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Text(chat.displayTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.text)
                            .lineLimit(1)
                        if chat.isOfficial || (chat.peer?.verified ?? false) {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                        }
                    }
                    Spacer(minLength: 4)
                    if let stamp = chat.lastMessage?.createdAt, let date = ISO8601DateFormatter().date(from: stamp) {
                        Text(Self.timeLabel(date))
                            .font(.system(size: 11.5))
                            .foregroundStyle(p.textTertiary)
                    }
                }
                HStack(spacing: 6) {
                    Text(preview(chat))
                        .font(.system(size: 13.5))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if chat.unreadCount > 0 {
                        Text("\(chat.unreadCount)")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(p.accentSolid, in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    func avatar(_ chat: APIChat) -> some View {
        ZStack {
            if chat.isOfficial {
                Circle().fill(NXPalette.brandGradient)
            } else {
                Circle().fill(p.accentSoft)
            }
            Text(initials(chat.displayTitle))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(chat.isOfficial ? Color.white : p.accent)
        }
        .frame(width: 48, height: 48)
    }

    var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(p.textTertiary)
            Text("Пока пусто")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(p.text)
            Text("Чаты появятся здесь, как только собеседник напишет или вы найдёте его по @username.")
                .font(.system(size: 13))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
    }

    private func preview(_ chat: APIChat) -> String {
        guard let message = chat.lastMessage else { return "Нет сообщений" }
        if let text = message.payload["text"]?.stringValue, !text.isEmpty {
            return text
        }
        return "Вложение"
    }

    private func initials(_ title: String) -> String {
        let letters = title.split(separator: " ").prefix(2).compactMap { $0.first }
        let value = String(letters).uppercased()
        return value.isEmpty ? "?" : value
    }

    private static func timeLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "d MMM"
        formatter.locale = Locale(identifier: "ru_RU")
        return formatter.string(from: date)
    }
}
