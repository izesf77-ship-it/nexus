//
//  ProfileView.swift
//  NexusAndroid
//
//  Профиль: имя, @username и QR рядом с ним. Нажатие на QR открывает большой
//  код и ссылку — её можно скопировать или отправить любым способом. Ссылка
//  ведёт в /u/<username> и открывает чат в приложении на Android и iOS.
//

import SwiftUI
import NexusCore
import NexusCallCore

struct ProfileView: View {
    let session: Session
    @Environment(\.nx) var p

    @State var showQR = false
    @State var copied = false
    @State var showVerification = false
    @State var showEdit = false
    @State var showPublicPreview = false

    private var username: String { session.me?.username ?? "" }
    private var name: String { session.me?.displayName.isEmpty == false ? (session.me?.displayName ?? "") : username }

    var body: some View {
        NavigationStack {
            ZStack {
                NXScreenBackground()

                ScrollView {
                    VStack(spacing: 18) {
                        Text("Профиль").font(p.font(32, weight: .bold)).foregroundStyle(p.text)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                        header.padding(.top, -14)
                        actions
                        stats
                        NXSettingsScreen(session: session, profileShortcuts: true) {}
                        callsCard
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 4)
                    .padding(.bottom, 30)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showQR) {
                ProfileQRSheet(session: session)
            }
            .sheet(isPresented: $showEdit) {
                NXProfileEditScreen(session: session) { showEdit = false }
            }
            .sheet(isPresented: $showPublicPreview) {
                publicPreview
            }
            .task {
                await session.refreshMe()
                // История звонков — из общего NXCallService (GET /v1/calls/history):
                // отдельного запроса в UI нет, токенов медиа в истории тоже нет.
                await AndroidCallCenter.shared.loadHistory()
            }
            .alert("Подтверждённый аккаунт", isPresented: $showVerification) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text("NEXUS подтвердил, что за аккаунтом стоит реальный человек или организация. Галочка не покупается и не выдаётся автоматически: её выдаёт оператор, а каждая выдача и отзыв остаются в журнале.")
            }
        }
    }

    // MARK: - Шапка

    var header: some View {
        VStack(spacing: 12) {
            if let me = session.me {
                ProfileGallery(api: session.api, user: me, accent: p.accent, update: session.applyProfilePhoto)
                    .id(me.id)
            }

            VStack(spacing: 5) {
                HStack(spacing: 5) {
                    Text(name)
                        .font(.system(size: 25, weight: .bold))
                        .foregroundStyle(p.text)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                    if session.me?.verified ?? false {
                        Button {
                            showVerification = true
                        } label: {
                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 25))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Подтверждённый аккаунт. Подробнее")
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        UIPasteboard.general.string = "@" + username
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                    } label: {
                        HStack(spacing: 5) {
                            Text("@" + username)
                                .font(.system(size: 14, weight: .medium))
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(p.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(p.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        showQR = true
                    } label: {
                        Image(systemName: "qrcode")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.accent)
                            .frame(width: 28, height: 25)
                            .background(p.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Показать QR-код профиля")
                }

                if let bio = session.me?.bio, !bio.isEmpty {
                    Text(bio).font(.system(size: 13)).foregroundStyle(p.textSecondary)
                        .multilineTextAlignment(.center).lineSpacing(2).padding(.top, 2).padding(.horizontal, 12)
                } else {
                    Text("Добавьте короткое описание — его увидят собеседники.")
                        .font(.system(size: 12.5)).foregroundStyle(p.textTertiary)
                        .multilineTextAlignment(.center).padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button { AndroidBridge.tapFeedback(); showEdit = true } label: {
                Label("Изменить профиль", systemImage: "pencil")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(p.accentText)
                    .frame(maxWidth: .infinity).frame(height: 48)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain)
            Button { AndroidBridge.tapFeedback(); showPublicPreview = true } label: {
                Image(systemName: "eye").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(p.accent).frame(width: 48, height: 48)
                    .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain).accessibilityLabel("Как вас видят другие")
        }
    }

    private var stats: some View {
        HStack(spacing: 0) {
            stat(String(session.chats.count), "диалогов")
            Rectangle().fill(p.hairline).frame(width: 0.6, height: 30)
            stat(String(session.chats.reduce(0) { $0 + $1.unreadCount }), "непрочитанных")
            Rectangle().fill(p.hairline).frame(width: 0.6, height: 30)
            stat("E2EE", "шифрование")
        }
        .background(p.card, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(p.hairline, lineWidth: 1))
    }

    private func stat(_ value: String, _ title: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.system(size: 17, weight: .semibold)).foregroundStyle(p.text)
            Text(title).font(.system(size: 11)).foregroundStyle(p.textSecondary)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 13)
    }

    private var publicPreview: some View {
        NXPanel("Публичный профиль", close: { showPublicPreview = false }) {
            VStack(spacing: 12) {
                if let me = session.me {
                    ProfileGallery(api: session.api, user: me, accent: p.accent).id(me.id)
                }
                HStack(spacing: 5) {
                    Text(name).font(.system(size: 23, weight: .bold)).foregroundStyle(p.text).lineLimit(1)
                    if session.me?.verified == true {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 23))
                    }
                }
                Text("@" + username).font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(p.textSecondary)
                if let bio = session.me?.bio, !bio.isEmpty {
                    Text(bio).font(.system(size: 13)).foregroundStyle(p.textSecondary)
                        .multilineTextAlignment(.center).lineSpacing(2).padding(.horizontal, 20)
                }
            }.frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 10) {
                Label("Так вас видят другие", systemImage: "eye")
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(p.text)
                Text("Собеседникам видны имя, username и описание. Адрес почты скрыт в поиске и профиле.")
                    .font(.system(size: 12.5)).foregroundStyle(p.textSecondary).lineSpacing(2)
            }.padding(16).background(p.card, in: RoundedRectangle(cornerRadius: 20))
        }
    }

    // MARK: - Звонки

    /// Последние звонки аккаунта и кнопка «перезвонить». Данные — из общего
    /// NXCallService.history (метаданные без LiveKit-токенов): звонок из
    /// истории — это новый create через `NXCallService.startCall`, а не
    /// оживление старого.
    var callsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Звонки")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.textSecondary)
                Spacer(minLength: 8)
                Button {
                    Task { await AndroidCallCenter.shared.loadHistory() }
                } label: {
                    Text(AndroidCallCenter.shared.isHistoryLoading ? "Обновляем…" : "Обновить")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(p.accent)
                }
                .buttonStyle(.plain)
                .disabled(AndroidCallCenter.shared.isHistoryLoading)
            }

            let calls = AndroidCallCenter.shared.history
            if calls.isEmpty {
                Text("Пока нет звонков. Позвонить можно из открытого диалога — кнопки телефона и камеры в шапке чата.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.textTertiary)
                    .multilineTextAlignment(.leading)
            } else {
                ForEach(Array(calls.prefix(6)), id: \.id) { call in
                    Divider().overlay(p.hairline)
                    callRow(call)
                }
            }
        }
        .padding(16)
        .background(p.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    func callRow(_ call: APICall) -> some View {
        HStack(spacing: 12) {
            Image(systemName: call.kind == .video ? "video" : "phone")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(p.accent)
                .frame(width: 34, height: 34)
                .background(p.accentSoft, in: Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(callPeerName(call))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(p.text)
                    .lineLimit(1)
                Text(callSubtitle(call))
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                AndroidCallCenter.shared.callBack(call)
            } label: {
                Image(systemName: "phone.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.accent)
                    .frame(width: 34, height: 34)
                    .background(p.accentSoft, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Перезвонить")
            .disabled(AndroidCallCenter.shared.canStartCalls == false)
        }
        .padding(.vertical, 4)
    }

    /// Собеседник строки истории звонков.
    ///
    /// Проверка viewer-relative общая с iOS (`APICall.viewerRelativePeer`):
    /// server peer должен быть другим участником, а у входящего — именно
    /// инициатором. Свой профиль («звонок самому себе») и чужой неверный peer
    /// отбрасываются, остаётся честное «Звонок», а не подстановка кеша.
    func callPeer(_ call: APICall) -> APIUser? {
        call.viewerRelativePeer(viewerID: session.me?.id).peer
    }

    func callPeerName(_ call: APICall) -> String {
        guard let peer = callPeer(call) else { return "Звонок" }
        return peer.displayName.isEmpty ? "@\(peer.username)" : peer.displayName
    }

    /// Подпись строки: вид + что было. Терминальные причины — общим
    /// NXCallText, чтобы Android и iOS называли одно и то же одинаково.
    func callSubtitle(_ call: APICall) -> String {
        let kind = call.kind == .video ? "Видео" : "Аудио"
        if call.status == "ringing" { return kind + " · звонит" }
        if call.status == "active" { return kind + " · идёт" }
        let myID = session.me?.id ?? ""
        let isCaller = !myID.isEmpty && call.initiatorId == myID
        var stub = NXCallSession(clientCallID: call.id,
                                 chatID: call.chatId.isEmpty ? nil : call.chatId,
                                 kind: call.kind,
                                 peer: NXCallPeer(user: callPeer(call), fallbackName: ""),
                                 isCaller: isCaller)
        stub.status = call.status
        stub.endReason = call.endReason
        return kind + " · " + NXCallText.endTitle(stub)
    }

}

struct ProfileQRSheet: View {
    let session: Session
    @Environment(\.nx) var p
    @Environment(\.dismiss) var dismiss

    @State var copied = false

    private var username: String { session.me?.username ?? "" }
    private var link: String { NexusProfileLink.string(for: username) }

    var body: some View {
        NavigationStack {
            ZStack {
                NXScreenBackground()

                ScrollView {
                    VStack(spacing: 16) {
                        HStack(spacing: 4) {
                            Text(session.me?.displayName ?? "Вы")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(p.text)
                            if session.me?.verified == true {
                                NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 20))
                            }
                        }
                        .padding(.top, 10)

                        Text("@" + username)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(p.accent)

                        NXQRCodeView(text: link, side: 250)
                            .padding(14)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                        Text("Наведите камеру — откроется чат со мной в Nexus.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(p.textSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 30)

                        Text(link)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(p.text)
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .frame(height: 44)
                            .frame(maxWidth: .infinity)
                            .background(p.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .padding(.horizontal, 18)

                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = link
                                copied = true
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "link")
                                        .font(.system(size: 13, weight: .semibold))
                                    Text(copied ? "Скопировано" : "Копировать")
                                        .font(.system(size: 14, weight: .semibold))
                                }
                                .foregroundStyle(p.accent)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            ShareLink(item: link) {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 13, weight: .semibold))
                                    Text("Поделиться")
                                        .font(.system(size: 14, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            }
                        }
                        .padding(.horizontal, 18)

                        Text("Ссылка открывает приложение на Android и iPhone. Если Nexus не установлен, человек увидит страницу загрузки.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(p.textTertiary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(2)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 24)
                    }
                }
            }
            .navigationTitle("QR-код профиля")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
    }
}
