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

struct ProfileView: View {
    let session: Session
    @Environment(\.nx) var p

    @State var showQR = false
    @State var copied = false
    @State var showVerification = false
    @State var showEdit = false
    @State var showSettings = false

    private var username: String { session.me?.username ?? "" }
    private var name: String { session.me?.displayName ?? "Вы" }

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 16) {
                        header
                        linkCard
                        accountCard
                        signOutButton
                        footer
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("Профиль")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showQR) {
                ProfileQRSheet(session: session)
            }
            .sheet(isPresented: $showEdit) {
                NXProfileEditScreen(session: session) { showEdit = false }
            }
            .sheet(isPresented: $showSettings) {
                NXSettingsScreen(session: session) { showSettings = false }
            }
            .task {
                await session.refreshMe()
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
        VStack(spacing: 10) {
            NXAvatar(name: name, size: 88, url: session.me?.avatarURL)
                .padding(.top, 10)

            HStack(spacing: 5) {
                Text(name)
                    .font(.system(size: 23, weight: .bold))
                    .foregroundStyle(p.text)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                if session.me?.verified ?? false {
                    Button {
                        showVerification = true
                    } label: {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 23))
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
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(p.accentSoft, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    showQR = true
                } label: {
                    Image(systemName: "qrcode")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(p.accent)
                        .frame(width: 30, height: 27)
                        .background(p.accentSoft, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                Button {
                    showEdit = true
                } label: {
                    Text("Редактировать")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(p.accent)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(p.accentSoft, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    showSettings = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Настройки")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(p.textSecondary)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(p.field, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 6)

            Text("Аккаунт Nexus. Собеседник найдёт вас по @\(username) или по QR-коду.")
                .font(.system(size: 12.5))
                .foregroundStyle(p.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.top, 2)
        }
    }

    // MARK: - Ссылка

    var linkCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ссылка на профиль")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.textSecondary)

            Text(NexusProfileLink.string(for: username))
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(p.text)
                .lineLimit(1)

            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.string = NexusProfileLink.string(for: username)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "link")
                            .font(.system(size: 13, weight: .semibold))
                        Text(copied ? "Скопировано" : "Копировать")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(p.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)

                ShareLink(item: NexusProfileLink.string(for: username)) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Поделиться")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }

            Button {
                showQR = true
            } label: {
                HStack(spacing: 10) {
                    NXQRCodeView(text: NexusProfileLink.string(for: username), side: 54)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Показать QR-код")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(p.text)
                        Text("Для встречи вживую — навели камеру и открыли чат")
                            .font(.system(size: 11.5))
                            .foregroundStyle(p.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(p.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(p.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - Аккаунт

    var accountCard: some View {
        VStack(spacing: 0) {
            row("Платформа", "Android")
            Divider().overlay(p.hairline)
            row("Версия", "0.2.0 (3)")
            Divider().overlay(p.hairline)
            row("Шифрование", "MLS · RFC 9420")
        }
        .padding(.horizontal, 16)
        .background(p.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 14))
                .foregroundStyle(p.textSecondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(p.text)
        }
        .padding(.vertical, 13)
    }

    var signOutButton: some View {
        Button {
            session.signOut()
        } label: {
            Text("Выйти из аккаунта")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(p.danger)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    var footer: some View {
        Text("Nexus — продукт компании Zoomix")
            .font(.system(size: 11))
            .foregroundStyle(p.textTertiary)
            .padding(.top, 4)
    }

    func initials(_ value: String) -> String {
        let letters = value.split(separator: " ").prefix(2).compactMap { $0.first }
        let text = String(letters).uppercased()
        return text.isEmpty ? "N" : text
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
                p.bg.ignoresSafeArea()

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
