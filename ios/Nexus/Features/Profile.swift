//
//  Profile.swift
//  NEXUS
//
//  Профиль: большой заголовок, username с копированием, bio, безопасность.
//  Редактируются только те поля, которые принимает backend (имя и bio);
//  аватара в API пока нет, поэтому UI её и не обещает.
//

import SwiftUI
import UIKit

struct ProfileView: View {
    @EnvironmentObject private var session: AppSession
    @ObservedObject private var appearance = NXAppearance.shared

    @State private var showEdit = false
    @State private var showDevices = false
    @State private var copied = false

    private var user: APIUser? { session.me }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                header
                stats
                actions
                security
                about
            }
            .padding(.horizontal, NXMetric.screenPadding)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .background(NXColor.bg.ignoresSafeArea())
        .navigationTitle("Профиль")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showEdit) {
            EditProfileView()
        }
        .navigationDestination(isPresented: $showDevices) {
            DevicesView()
        }
    }

    // MARK: Шапка

    private var header: some View {
        VStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                AvatarView(name: session.myName, size: 104)

                Circle()
                    .fill(NXColor.accentGradient)
                    .frame(width: 30, height: 30)
                    .overlay {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.white)
                    }
                    .overlay { Circle().stroke(NXColor.bg, lineWidth: 3) }
                    .offset(x: 2, y: 2)
            }
            .padding(.top, 12)

            VStack(spacing: 5) {
                Text(session.myName)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(NXColor.text)
                    .multilineTextAlignment(.center)

                Button {
                    UIPasteboard.general.string = "@" + (user?.username ?? "")
                    copied = true
                    Haptics.tap()
                    Task {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copied = false
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text("@\(user?.username ?? "")")
                            .font(.system(size: 14.5, weight: .medium))
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(NXColor.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(NXColor.accentSoft, in: Capsule())
                }
                .buttonStyle(.plain)

                if let bio = user?.bio, !bio.isEmpty {
                    Text(bio)
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .padding(.top, 4)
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

    private var stats: some View {
        HStack(spacing: 10) {
            stat(value: "\(session.chats.count)", title: "диалогов")
            stat(value: "\(session.chats.reduce(0) { $0 + $1.unread })", title: "непрочитанных")
            stat(value: "E2EE", title: "шифрование")
        }
    }

    private func stat(value: String, title: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(NXColor.text)
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(NXColor.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                Haptics.tap()
                showEdit = true
            } label: {
                Label("Изменить профиль", systemImage: "pencil")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(NXColor.accentGradient, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                UIPasteboard.general.string = "@" + (user?.username ?? "")
                Haptics.tap()
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .frame(width: 48, height: 48)
                    .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    private var security: some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: "Безопасность")

            NXCard(padding: 0) {
                VStack(spacing: 0) {
                    Button {
                        Task { await session.presentStoredRecoveryKey() }
                    } label: {
                        NXRow(icon: "key.horizontal",
                              title: "Ключ восстановления",
                              subtitle: session.recoveryStatus,
                              showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NXDivider(leading: 62)

                    Button {
                        showDevices = true
                    } label: {
                        NXRow(icon: "iphone.gen3",
                              title: "Устройства",
                              subtitle: "Управление входами и отзыв",
                              showsChevron: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: "Приложение")

            NXCard(padding: 0) {
                VStack(spacing: 0) {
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
                                .padding(14)
                                .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                                        .stroke(NXColor.separator, lineWidth: 1)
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
            .background(NXColor.bg.ignoresSafeArea())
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
            AvatarView(name: displayName.isEmpty ? session.myName : displayName, size: 82)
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
