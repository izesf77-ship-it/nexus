//
//  Profile.swift
//  NEXUS
//
//  Профиль: большой заголовок, username с копированием, bio, безопасность.
//  Редактируются только те поля, которые принимает backend (имя и bio);
//  аватара в API пока нет, поэтому UI её и не обещает. Публичный
//  предпросмотр показывает ровно то, что видят другие люди.
//

import SwiftUI
import UIKit

struct ProfileView: View {
    @EnvironmentObject private var session: AppSession

    @State private var showEdit = false
    @State private var showPublicPreview = false
    @State private var copied = false

    private var user: APIUser? { session.me }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                header
                actions
                stats
                security
                about
            }
            .padding(.horizontal, NXMetric.screenPadding)
            .padding(.top, 4)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .background(NXScreenBackground())
        .navigationTitle("Профиль")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showEdit) {
            EditProfileView()
        }
        .sheet(isPresented: $showPublicPreview) {
            PublicProfileSheet()
        }
        .task {
            await session.refreshEmailStatus()
        }
    }

    // MARK: Шапка

    private var header: some View {
        VStack(spacing: 12) {
            AvatarView(name: session.myName, size: 92)
                .padding(.top, 8)

            VStack(spacing: 5) {
                Text(session.myName)
                    .font(.system(size: 25, weight: .bold))
                    .foregroundStyle(NXColor.text)
                    .multilineTextAlignment(.center)

                Button {
                    copyUsername()
                } label: {
                    HStack(spacing: 5) {
                        Text("@\(user?.username ?? "")")
                            .font(.system(size: 14, weight: .medium))
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(NXColor.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(NXColor.accentSoft, in: Capsule())
                }
                .buttonStyle(.plain)

                if let bio = user?.bio, !bio.isEmpty {
                    Text(bio)
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .padding(.top, 2)
                        .padding(.horizontal, 12)
                } else {
                    Text("Добавьте короткое описание — его увидят собеседники.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textTertiary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                Haptics.tap()
                showEdit = true
            } label: {
                Label("Изменить профиль", systemImage: "pencil")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NXColor.accentText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(NXColor.accentSolid, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                Haptics.tap()
                showPublicPreview = true
            } label: {
                Image(systemName: "eye")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .frame(width: 48, height: 48)
                    .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Как вас видят другие")
        }
    }

    private var stats: some View {
        HStack(spacing: 0) {
            NXStat(value: "\(session.chats.count)", title: "диалогов")
            Rectangle().fill(NXColor.hairline).frame(width: 0.6, height: 30)
            NXStat(value: "\(session.chats.reduce(0) { $0 + $1.unread })", title: "непрочитанных")
            Rectangle().fill(NXColor.hairline).frame(width: 0.6, height: 30)
            NXStat(value: "E2EE", title: "шифрование")
        }
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }

    private var security: some View {
        NXSection("Безопасность") {
            NXGroup {
                Button {
                    Task { await session.presentStoredRecoveryKey() }
                } label: {
                    NXRow(icon: "key.horizontal",
                          title: "Ключ восстановления",
                          subtitle: session.recoveryStatus,
                          showsChevron: true)
                }
                .buttonStyle(.plain)

                NXDivider(leading: 60)

                NavigationLink {
                    DevicesView()
                } label: {
                    NXRow(icon: "iphone.gen3",
                          title: "Устройства",
                          subtitle: "Управление входами и отзыв",
                          showsChevron: true)
                }
                .buttonStyle(.plain)

                NXDivider(leading: 60)

                NavigationLink {
                    EmailSettingsView()
                } label: {
                    NXRow(icon: "envelope", title: "Email",
                          subtitle: session.emailSummary, showsChevron: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var about: some View {
        NXSection("Приложение") {
            NXGroup {
                NavigationLink {
                    AboutView()
                } label: {
                    NXRow(icon: "info.circle", title: "О NEXUS",
                          subtitle: "\(BuildStamp.version) (\(BuildStamp.build))",
                          showsChevron: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func copyUsername() {
        guard let username = user?.username else { return }
        UIPasteboard.general.string = "@" + username
        copied = true
        Haptics.tap()
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            copied = false
        }
    }
}

// MARK: - Публичный предпросмотр

struct PublicProfileSheet: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                NXScreenBackground()

                ScrollView {
                    VStack(spacing: 18) {
                        VStack(spacing: 12) {
                            AvatarView(name: session.myName, size: 88)
                                .padding(.top, 10)

                            Text(session.myName)
                                .font(.system(size: 23, weight: .bold))
                                .foregroundStyle(NXColor.text)

                            Text("@\(session.me?.username ?? "")")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(NXColor.textSecondary)

                            if let bio = session.me?.bio, !bio.isEmpty {
                                Text(bio)
                                    .font(NXFont.caption)
                                    .foregroundStyle(NXColor.textSecondary)
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(2)
                                    .padding(.horizontal, 20)
                            }
                        }

                        NXCard {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Image(systemName: "eye")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(NXColor.accent)
                                    Text("Так вас видят другие")
                                        .font(NXFont.bodyMedium)
                                        .foregroundStyle(NXColor.text)
                                }

                                Text("Имя, username и описание видны собеседникам. Email остаётся приватным: его не показывает ни поиск, ни профиль.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(NXColor.textSecondary)
                                    .lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, NXMetric.screenPadding)

                        Spacer(minLength: 20)
                    }
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("Публичный профиль")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                        .foregroundStyle(NXColor.accent)
                }
            }
        }
    }
}

// MARK: - Редактирование

struct EditProfileView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    @State private var displayName = ""
    @State private var bio = ""
    @State private var isSaving = false
    @State private var loaded = false
    @FocusState private var focus: Field?

    private enum Field { case name, bio }

    private var canSave: Bool {
        !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSaving
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    preview

                    VStack(spacing: 16) {
                        NXTextField(title: "Имя", placeholder: "Как вас называть", text: $displayName)
                            .focused($focus, equals: .name)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("О себе")
                                    .font(NXFont.captionMedium)
                                    .foregroundStyle(NXColor.textSecondary)
                                Spacer()
                                Text("\(bio.count)/160")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(bio.count > 160 ? NXColor.danger : NXColor.textTertiary)
                            }

                            TextField("Пара слов о вас", text: $bio, axis: .vertical)
                                .font(NXFont.body)
                                .lineLimit(3...5)
                                .focused($focus, equals: .bio)
                                .padding(13)
                                .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                                        .stroke(NXColor.hairline, lineWidth: 1)
                                }
                                .onChange(of: bio) { _, value in
                                    if value.count > 160 { bio = String(value.prefix(160)) }
                                }
                        }
                    }

                    if let error = session.error {
                        NXErrorBanner(message: error)
                    }

                    Text("Username изменить нельзя: он часть идентичности аккаунта. Фотографии профиля появятся вместе с загрузкой медиа — backend пока принимает только имя и описание.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(NXColor.textTertiary)
                        .lineSpacing(2)

                    Button {
                        Task { await save() }
                    } label: {
                        ZStack {
                            if isSaving {
                                ProgressView().tint(.white)
                            } else {
                                Text("Сохранить")
                            }
                        }
                    }
                    .buttonStyle(NXPrimaryButtonStyle(enabled: canSave))
                    .disabled(!canSave)
                }
                .padding(NXMetric.screenPadding)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(NXScreenBackground())
            .navigationTitle("Профиль")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .onAppear {
                guard !loaded else { return }
                displayName = session.me?.displayName ?? ""
                bio = session.me?.bio ?? ""
                loaded = true
            }
        }
    }

    private var preview: some View {
        VStack(spacing: 10) {
            AvatarView(name: displayName.isEmpty ? session.myName : displayName, size: 78)
            Text(displayName.isEmpty ? "Ваше имя" : displayName)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(NXColor.text)
            Text("@\(session.me?.username ?? "")")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
        }
        .padding(.top, 6)
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        let ok = await session.updateProfile(
            displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            bio: bio.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if ok { dismiss() }
    }
}
