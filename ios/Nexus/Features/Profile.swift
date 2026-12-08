//
//  Profile.swift
//  NEXUS
//
//  Профиль: фото, имя, username, bio, безопасность. Аватар меняется здесь
//  же: выбор из галереи, квадратный кроп и одна multipart-загрузка. Публичный
//  предпросмотр показывает ровно то, что видят другие люди.
//

import SwiftUI
import UIKit
import PhotosUI

struct ProfileView: View {
    @EnvironmentObject private var session: AppSession

    @State private var showEdit = false
    @State private var showPublicPreview = false
    @State private var showQR = false
    @State private var copied = false
    @State private var showVerification = false
    @State private var photoViewer: PhotoViewerSource?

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
        .sheet(isPresented: $showQR) {
            ProfileQRSheet(username: user?.username ?? "",
                           displayName: session.myName,
                           verified: session.me?.verified == true)
        }
        .fullScreenCover(item: $photoViewer) { source in
            PhotoViewer(source: source)
        }
        .alert("Подтверждённый аккаунт", isPresented: $showVerification) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text("NEXUS подтвердил, что за аккаунтом стоит реальный человек или организация. Галочка не покупается и не выдаётся автоматически: её выдаёт оператор, а каждая выдача и отзыв остаются в журнале.")
        }
        .task {
            await session.refreshMe()
            await session.refreshEmailStatus()
        }
    }

    // MARK: Шапка

    private var header: some View {
        VStack(spacing: 12) {
            AvatarView(name: session.myName, size: 92, url: user?.avatarURL)
                .padding(.top, 8)
                .contentShape(Circle())
                .onTapGesture {
                    photoViewer = PhotoViewerSource.single(user?.avatarURL, id: user?.id ?? "me")
                }

            VStack(spacing: 5) {
                HStack(spacing: 5) {
                    Text(session.myName)
                        .font(.system(size: 25, weight: .bold))
                        .foregroundStyle(NXColor.text)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)

                    if session.me?.verified == true {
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

                    // QR рядом с именем: так человека проще найти вживую,
                    // не диктуя username по буквам.
                    Button {
                        Haptics.tap()
                        showQR = true
                    } label: {
                        Image(systemName: "qrcode")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(NXColor.accent)
                            .frame(width: 28, height: 25)
                            .background(NXColor.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Показать QR-код профиля")
                }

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
                            AvatarView(name: session.myName, size: 88, url: session.me?.avatarURL)
                                .padding(.top, 10)

                            HStack(spacing: 5) {
                                Text(session.myName)
                                    .font(.system(size: 23, weight: .bold))
                                    .foregroundStyle(NXColor.text)
                                    .lineLimit(1)
                                if session.me?.verified == true {
                                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 23))
                                }
                            }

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
    @State private var username = ""
    @State private var status: UsernameStatus = .unchanged
    @State private var isSaving = false
    @State private var avatarSaving = false
    @State private var loaded = false
    @State private var checkTask: Task<Void, Never>?

    @State private var avatarItem: PhotosPickerItem?
    @State private var cropImage: UIImage?
    @State private var showCrop = false
    @State private var showPhotoPicker = false

    @FocusState private var focus: Field?

    private enum Field { case name, bio, username }

    private enum UsernameStatus: Equatable {
        case unchanged
        case idle
        case checking
        case available
        case taken
        case invalid(String)
    }

    private var currentUsername: String { (session.me?.username ?? "").lowercased() }
    private var draftUsername: String {
        username.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var usernameChanged: Bool { !draftUsername.isEmpty && draftUsername != currentUsername }
    private var usernameSyntaxValid: Bool {
        draftUsername.range(of: "^[a-z]{4,32}$", options: .regularExpression) != nil
    }

    private var canSave: Bool {
        guard !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !isSaving, !avatarSaving else { return false }
        if usernameChanged {
            return usernameSyntaxValid && status != .checking && status != .taken
        }
        return true
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    avatarBlock

                    VStack(spacing: 16) {
                        NXTextField(title: "Имя", placeholder: "Как вас называть", text: $displayName)
                            .focused($focus, equals: .name)

                        usernameField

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

                    Text("Username — это адрес, по которому вас находят. 4–32 латинские буквы, без «_», «-», точек и пробелов. Имена admin, support, nexus и подобные заняты сервисом.")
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
            .photosPicker(isPresented: $showPhotoPicker, selection: $avatarItem, matching: .images)
            .onChange(of: avatarItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        cropImage = image
                        showCrop = true
                    }
                    avatarItem = nil
                }
            }
            .sheet(isPresented: $showCrop) {
                if let cropImage {
                    AvatarCropView(image: cropImage) { data in
                        avatarSaving = true
                        Task {
                            _ = await session.uploadAvatar(data)
                            avatarSaving = false
                        }
                    }
                }
            }
            .onAppear {
                guard !loaded else { return }
                displayName = session.me?.displayName ?? ""
                bio = session.me?.bio ?? ""
                username = session.me?.username ?? ""
                loaded = true
            }
            .onDisappear {
                checkTask?.cancel()
            }
        }
    }

    private var avatarBlock: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                AvatarView(name: displayName.isEmpty ? session.myName : displayName,
                           size: 96,
                           url: session.me?.avatarURL)

                Circle()
                    .fill(NXColor.accentSolid)
                    .frame(width: 30, height: 30)
                    .overlay {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(NXColor.accentText)
                    }
                    .overlay { Circle().stroke(NXColor.bg, lineWidth: 2) }

                if avatarSaving {
                    Circle()
                        .fill(.black.opacity(0.35))
                        .frame(width: 96, height: 96)
                        .overlay { ProgressView().tint(.white) }
                }
            }
            .contentShape(Circle())
            .onTapGesture {
                guard !avatarSaving else { return }
                Haptics.tap()
                showPhotoPicker = true
            }

            Text("Нажмите на фото, чтобы изменить")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)

            if session.me?.avatarURL != nil {
                Button {
                    avatarSaving = true
                    Task {
                        _ = await session.removeAvatar()
                        avatarSaving = false
                    }
                } label: {
                    Text("Удалить фото")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(NXColor.danger)
                }
                .buttonStyle(.plain)
                .disabled(avatarSaving)
            }
        }
        .padding(.top, 6)
    }

    private var usernameField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Username")
                .font(NXFont.captionMedium)
                .foregroundStyle(NXColor.textSecondary)

            HStack(spacing: 2) {
                Text("@")
                    .font(NXFont.body)
                    .foregroundStyle(NXColor.textTertiary)
                TextField("username", text: $username)
                    .font(NXFont.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .focused($focus, equals: .username)
                    .onChange(of: username) { _, value in
                        scheduleCheck(value)
                    }
            }
            .padding(.horizontal, 15)
            .frame(height: NXMetric.fieldHeight)
            .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                    .stroke(focus == .username ? NXColor.accent.opacity(0.55) : NXColor.hairline,
                            lineWidth: focus == .username ? 1.5 : 1)
            }

            usernameHint
        }
    }

    @ViewBuilder
    private var usernameHint: some View {
        switch status {
        case .checking:
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Проверяем…")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(NXColor.textTertiary)
        case .available:
            Label("Свободен", systemImage: "checkmark.circle.fill")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(NXColor.online)
        case .taken:
            Label("Занят другим аккаунтом", systemImage: "xmark.circle.fill")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(NXColor.danger)
        case .invalid(let reason):
            Label(reason, systemImage: "exclamationmark.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(NXColor.danger)
        case .unchanged, .idle:
            Text("Менять можно в любой момент, но не чаще пяти раз в сутки.")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)
        }
    }

    private func scheduleCheck(_ value: String) {
        checkTask?.cancel()
        let draft = value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty, draft != currentUsername else {
            status = .unchanged
            return
        }
        guard draft.range(of: "^[a-z]{4,32}$", options: .regularExpression) != nil else {
            status = .invalid("Только латинские буквы, минимум 4 символа")
            return
        }
        status = .checking
        checkTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            do {
                _ = try await session.api.lookup(username: draft)
                if !Task.isCancelled { status = .taken }
            } catch let error as APIError where error.code == "not_found" {
                if !Task.isCancelled { status = .available }
            } catch {
                // Сеть недоступна: не врём «свободен», но и не блокируем
                // сохранение — окончательное слово за сервером.
                if !Task.isCancelled { status = .idle }
            }
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        let ok = await session.updateProfile(
            displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            bio: bio.trimmingCharacters(in: .whitespacesAndNewlines),
            username: usernameChanged ? draftUsername : nil
        )
        if ok { dismiss() }
    }
}
