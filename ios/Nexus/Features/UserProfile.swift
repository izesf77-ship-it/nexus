//
//  UserProfile.swift
//  NEXUS
//
//  Публичный профиль человека или официального NEXUS. Один экран для всех
//  точек входа: список чатов, шапка диалога, шапка канала. Данные приходят
//  с сервера; имя и галочка никогда не выводятся из локальной строки.
//

import SwiftUI
import UIKit

struct UserProfileView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    /// nil — профиль открыт по данным строки списка, без id для запроса.
    let userID: String?
    let fallbackName: String
    let fallbackUsername: String
    let official: Bool
    /// Галочка из строки списка: пока профиль грузится, знак уже на месте.
    /// После ответа сервера истиной становится `user.verified`.
    var fallbackVerified: Bool = false
    /// Для человека из списка чатов: открыть переписку. У официального
    /// канала кнопки нет — в него нельзя написать.
    var onMessage: (() -> Void)?
    /// Чат, из которого открыт профиль. Если задан, в профиле появляется
    /// переход к вложениям именно этой переписки: «Медиа и файлы» — свойство
    /// чата, а не глобального профиля человека.
    var mediaChat: APIChat? = nil

    @State private var user: APIUser?
    @State private var showVerification = false
    @State private var copied = false
    @State private var blocked = false
    @State private var showBlockConfirm = false
    @State private var showReport = false
    @State private var showMedia = false
    @State private var notice: String?
    @State private var photoViewer: PhotoViewerSource?

    private var name: String {
        if let user, !user.displayName.isEmpty { return user.displayName }
        return fallbackName
    }

    private var username: String {
        if let user, !user.username.isEmpty { return user.username }
        return fallbackUsername
    }

    private var isOfficial: Bool {
        official || (user?.official ?? false)
    }

    private var isVerified: Bool {
        user?.verified ?? fallbackVerified
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NXScreenBackground()

                ScrollView {
                    VStack(spacing: 18) {
                        header

                        if isOfficial {
                            officialCard
                        }

                        actions
                        details
                    }
                    .padding(.horizontal, NXMetric.screenPadding)
                    .padding(.top, 8)
                    .padding(.bottom, 30)
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("Профиль")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                        .foregroundStyle(NXColor.accent)
                }
            }
            .task { await load() }
            .alert(Text(isOfficial ? "Официальный аккаунт" : "Подтверждённый аккаунт"),
                   isPresented: $showVerification) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text(isOfficial
                     ? "Аккаунт верифицирован системой NEXUS. Это официальный аккаунт мессенджера NEXUS."
                     : "NEXUS подтвердил, что за аккаунтом стоит реальный человек или организация. Галочка не покупается и не выдаётся автоматически.")
            }
            .confirmationDialog(blocked ? "Разблокировать пользователя?" : "Заблокировать пользователя?",
                                isPresented: $showBlockConfirm,
                                titleVisibility: .visible) {
                Button(blocked ? "Разблокировать" : "Заблокировать",
                       role: blocked ? nil : ButtonRole.destructive) {
                    toggleBlock()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text(blocked
                     ? "Человек снова сможет писать вам."
                     : "Он не сможет писать вам, а вы — ему. Разблокировать можно здесь же.")
            }
            .confirmationDialog("Пожаловаться", isPresented: $showReport, titleVisibility: .visible) {
                Button("Спам") { report("spam") }
                Button("Оскорбления") { report("abuse") }
                Button("Выдаёт себя за другого") { report("impersonation") }
                Button("Мошенничество") { report("scam") }
                Button("Другое") { report("other") }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Модератор увидит профиль и время. Содержимое переписки сервер прочитать не может.")
            }
            .alert("NEXUS", isPresented: Binding(get: { notice != nil },
                                                  set: { if !$0 { notice = nil } })) {
                Button("Хорошо", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }
            .fullScreenCover(item: $photoViewer) { source in
                PhotoViewer(source: source)
            }
            .sheet(isPresented: $showMedia) {
                if let mediaChat {
                    MediaGalleryView(chat: mediaChat)
                }
            }
        }
    }

    // MARK: Шапка

    private var header: some View {
        VStack(spacing: 12) {
            if isOfficial {
                NXOfficialAvatar(size: 96)
                    .padding(.top, 6)
            } else {
                AvatarView(name: name, size: 96, url: user?.avatarURL)
                    .padding(.top, 6)
                    .contentShape(Circle())
                    .onTapGesture {
                        photoViewer = PhotoViewerSource.single(user?.avatarURL, id: user?.id ?? name)
                    }
            }

            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    Text(name)
                        .font(.system(size: 25, weight: .bold))
                        .foregroundStyle(NXColor.text)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)

                    if isOfficial || isVerified {
                        Button {
                            showVerification = true
                        } label: {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 25))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Что значит галочка")
                    }
                }

                if !username.isEmpty {
                    Text("@" + username)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(NXColor.textSecondary)
                }

                if let bio = user?.bio, !bio.isEmpty {
                    Text(bio)
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .padding(.top, 2)
                        .padding(.horizontal, 12)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Официальный аккаунт

    private var officialCard: some View {
        NXCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(NXColor.accentSoft)
                        NXVerifiedBadge(size: 22)
                    }
                    .frame(width: 38, height: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Подтверждён системой")
                            .font(NXFont.bodyMedium)
                            .foregroundStyle(NXColor.text)
                        Text("Единственный аккаунт, от имени которого пишет сервер")
                            .font(.system(size: 12))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                }

                Text("Здесь приходят уведомления о входах, устройствах, почте и ключах. Ответить в этот чат нельзя: его сообщения создаёт сервер, а не человек.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(NXColor.textSecondary)
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    showVerification = true
                } label: {
                    HStack(spacing: 5) {
                        Text("Что значит галочка")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Действия

    private var actions: some View {
        VStack(spacing: 10) {
            if !isOfficial, let onMessage {
                Button {
                    Haptics.tap()
                    dismiss()
                    onMessage()
                } label: {
                    Label("Написать сообщение", systemImage: "bubble.left.and.bubble.right")
                }
                .buttonStyle(NXPrimaryButtonStyle())
            }

            if mediaChat != nil {
                Button {
                    Haptics.tap()
                    showMedia = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "photo.on.rectangle.angled")
                        Text("Медиа и файлы")
                    }
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(NXColor.accentSoft,
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            // Звонки из профиля. Серверный звонок возможен только в личном
            // чате, поэтому сначала создаётся/находится диалог, а затем тот
            // же путь, что и у кнопок в шапке чата. Официальному аккаунту
            // позвонить нельзя — кнопок нет.
            if !isOfficial, resolvedID != nil {
                HStack(spacing: 10) {
                    callAction(title: "Аудиозвонок", icon: "phone.fill", kind: .audio)
                    callAction(title: "Видеозвонок", icon: "video.fill", kind: .video)
                }
            }

            if !isOfficial, resolvedID != nil {
                Button {
                    showBlockConfirm = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: blocked ? "lock.open" : "hand.raised")
                        Text(blocked ? "Разблокировать" : "Заблокировать")
                    }
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(blocked ? NXColor.accent : NXColor.danger)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background((blocked ? NXColor.accentSoft : NXColor.danger.opacity(0.09)),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    showReport = true
                } label: {
                    Label("Пожаловаться", systemImage: "exclamationmark.bubble")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(NXColor.textSecondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }
                .buttonStyle(.plain)
            }

            if !username.isEmpty {
                Button {
                    UIPasteboard.general.string = "@" + username
                    copied = true
                    Haptics.tap()
                    Task {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copied = false
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: copied ? "checkmark" : "at")
                        Text(copied ? "Скопировано" : "Скопировать @\(username)")
                    }
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Звонки

    private func callAction(title: String, icon: String, kind: APICallKind) -> some View {
        Button {
            startCall(kind)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(NXColor.accent)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(NXColor.accentSoft,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    /// Профиль открывается как лист поверх чата; полноэкранный звонок
    /// показывается из корня приложения. Поэтому сначала закрываем профиль,
    /// даём SwiftUI завершить dismiss и только потом начинаем звонок —
    /// иначе два модальных перехода конфликтуют.
    private func startCall(_ kind: APICallKind) {
        Haptics.tap()
        guard let fallbackID = resolvedID else {
            notice = "Не удалось определить пользователя для звонка."
            return
        }
        let knownUser = user
        let knownChat = mediaChat
        Task {
            var person = knownUser
            if person == nil {
                person = try? await session.api.user(id: fallbackID)
            }
            guard let person else {
                notice = "Профиль не загрузился — звонок не начат."
                return
            }
            dismiss()
            // Даём SwiftUI завершить dismiss листа профиля: два модальных
            // перехода одновременно приводят к «presentation already in
            // progress» и звонок бы просто не открылся.
            try? await Task.sleep(nanoseconds: 450_000_000)
            // Черновик из поиска ещё не серверный чат: звонок — первое
            // реальное действие, он и материализует канонический диалог.
            var existingChat = knownChat
            if let chat = knownChat, session.isDraftChat(chat.id) {
                existingChat = await session.canonicalChatForAction(chat)
            }
            if let existingChat {
                await session.prepareCallGroup(for: existingChat)
            }
            NXCallService.shared.startCall(with: person, kind: kind, existingChat: existingChat)
        }
    }

    // MARK: Детали

    private var details: some View {
        NXSection("Аккаунт") {
            NXCard(padding: 0) {
                VStack(spacing: 0) {
                    detailRow("Тип", isOfficial ? "Официальный NEXUS" : "Пользователь")
                    NXDivider(leading: 16)
                    detailRow("Username", username.isEmpty ? "—" : "@" + username)
                    if let created = user?.createdAt, let date = DateParsing.date(from: created) {
                        NXDivider(leading: 16)
                        detailRow("С нами с", NXDate.full(date))
                    }
                }
            }
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(NXFont.body)
                .foregroundStyle(NXColor.textSecondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    // MARK: Загрузка

    private var resolvedID: String? {
        if let userID, !userID.isEmpty { return userID }
        return user?.id
    }

    private func load() async {
        guard let userID, !userID.isEmpty else { return }
        user = try? await session.api.user(id: userID)
        blocked = user?.blocked ?? false
    }

    private func toggleBlock() {
        guard let id = resolvedID else { return }
        Task {
            do {
                if blocked {
                    try await session.api.unblock(userID: id)
                    blocked = false
                    notice = "Пользователь разблокирован."
                } else {
                    try await session.api.block(userID: id)
                    blocked = true
                    notice = "Пользователь заблокирован. Он больше не сможет писать вам."
                }
                await session.refreshChats()
                Haptics.success()
            } catch {
                notice = error.localizedDescription
                Haptics.error()
            }
        }
    }

    private func report(_ category: String) {
        guard let id = resolvedID else { return }
        Task {
            do {
                try await session.api.reportUser(userID: id, category: category, note: nil)
                notice = "Жалоба отправлена. Мы посмотрим на этот аккаунт."
                Haptics.success()
            } catch {
                notice = error.localizedDescription
                Haptics.error()
            }
        }
    }
}
