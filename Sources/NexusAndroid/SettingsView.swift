//
//  SettingsView.swift
//  NexusAndroid
//
//  Настройки, правка профиля, устройства и контакты. Экраны перенесены с iOS
//  без новых платформенных API: всё, что им нужно, уже есть в общем слое —
//  `updateMe`, `uploadAvatar`, `devices`, `emailStatus`, `searchUsers`.
//
//  Формы собраны из VStack и HStack, а не из Form/List: SkipUI рисует их
//  по-своему, и на Android список настроек терял бы разделители и отступы.
//

import Foundation
import SwiftUI
import NexusCore

// MARK: - Настройки

struct NXSettingsScreen: View {
    let session: Session
    var onClose: () -> Void

    @Environment(\.nx) var p
    @State var showEdit = false
    @State var showDevices = false
    @State var showKey = false
    @State var email: APIEmailStatus?

    private var me: APIUser? { session.me }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    header

                    card {
                        navRow("Редактировать профиль", detail: nil, icon: "person.crop.circle") {
                            showEdit = true
                        }
                        divider
                        navRow("Устройства", detail: "\(session.devices.count)", icon: "laptopcomputer") {
                            showDevices = true
                        }
                        divider
                        navRow("Почта", detail: emailText, icon: "envelope") {
                            showKey = true
                        }
                    }

                    card {
                        infoRow("Платформа", "Android")
                        divider
                        infoRow("Версия", NXBuildInfo.version)
                        divider
                        infoRow("Шифрование", "MLS · RFC 9420")
                    }

                    Button {
                        session.signOut()
                        onClose()
                    } label: {
                        Text("Выйти из аккаунта")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.danger)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Text("Nexus — продукт компании Zoomix")
                        .font(.system(size: 11))
                        .foregroundStyle(p.textTertiary)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 30)
            }
        }
        .task {
            email = try? await session.api.emailStatus()
            await session.loadDevices()
        }
        .sheet(isPresented: $showEdit) {
            NXProfileEditScreen(session: session) { showEdit = false }
        }
        .sheet(isPresented: $showDevices) {
            NXDevicesScreen(session: session) { showDevices = false }
        }
        .sheet(isPresented: $showKey) {
            NXEmailScreen(session: session, status: email) { showKey = false }
        }
    }

    private var emailText: String {
        guard let email else { return "—" }
        if email.email.isEmpty { return "не привязана" }
        return email.verified ? email.email : "\(email.email) · не подтверждена"
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(NXPalette.brandGradient)
                Text(initials(me?.displayName ?? "N"))
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(me?.displayName ?? "Вы")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                    if me?.verified == true {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 18))
                    }
                }
                Text("@" + (me?.username ?? ""))
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 0)

            Button {
                onClose()
            } label: {
                Text("Готово")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(p.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.bottom, 4)
    }

    private var divider: some View {
        Divider().overlay(p.hairline)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .padding(.horizontal, 16)
            .background(p.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func navRow(_ title: String, detail: String?, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(p.accent)
                    .frame(width: 26)
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(p.text)
                Spacer(minLength: 6)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 13))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(p.textTertiary)
            }
            .padding(.vertical, 14)
        }
        .buttonStyle(.plain)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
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

    private func initials(_ value: String) -> String {
        let letters = value.split(separator: " ").prefix(2).compactMap { $0.first }
        let text = String(letters).uppercased()
        return text.isEmpty ? "N" : text
    }
}

// MARK: - Правка профиля

struct NXProfileEditScreen: View {
    let session: Session
    var onClose: () -> Void

    @Environment(\.nx) var p
    @State var name = ""
    @State var bio = ""
    @State var username = ""
    @State var saving = false
    @State var note: String?

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && !saving
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Профиль")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(p.text)
                        Spacer()
                        Button("Отмена") { onClose() }
                            .font(.system(size: 15))
                            .foregroundStyle(p.textSecondary)
                    }

                    avatarRow

                    field("Имя", text: $name, hint: "До 64 символов")
                    field("О себе", text: $bio, hint: "До 512 символов")
                    field("Имя пользователя", text: $username, hint: "Латиница, от 4 символов", plain: true)

                    if let note {
                        Text(note)
                            .font(.system(size: 12.5))
                            .foregroundStyle(p.danger)
                    }

                    Button {
                        save()
                    } label: {
                        HStack(spacing: 8) {
                            if saving { ProgressView().tint(.white) }
                            Text(saving ? "Сохраняем…" : "Сохранить")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(canSave ? p.accentSolid : p.textTertiary.opacity(0.4),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSave)
                }
                .padding(18)
            }
        }
        .task {
            name = session.me?.displayName ?? ""
            bio = session.me?.bio ?? ""
            username = session.me?.username ?? ""
        }
    }

    private var avatarRow: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(NXPalette.brandGradient)
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 74, height: 74)

            VStack(alignment: .leading, spacing: 6) {
                Button {
                    AndroidPhotoPicker.pickImage { data in
                        Task {
                            saving = true
                            let ok = await session.updateAvatar(data: data)
                            saving = false
                            if !ok { note = session.error }
                        }
                    }
                } label: {
                    Text("Сменить фото")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(p.accent)
                }
                .buttonStyle(.plain)

                if session.me?.avatarURL != nil {
                    Button {
                        Task { _ = await session.removeAvatar() }
                    } label: {
                        Text("Удалить фото")
                            .font(.system(size: 13))
                            .foregroundStyle(p.danger)
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func field(_ title: String, text: Binding<String>, hint: String,
                       plain: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.textSecondary)
            TextField(hint, text: text)
                .font(.system(size: 15))
                .foregroundStyle(p.text)
                .textInputAutocapitalization(plain ? .never : .sentences)
                .autocorrectionDisabled(plain)
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(p.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(p.hairline, lineWidth: 1)
                }
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        note = nil
        let handle = username.trimmingCharacters(in: .whitespaces).lowercased()
        let original = session.me?.username ?? ""
        Task {
            let ok = await session.updateProfile(displayName: name.trimmingCharacters(in: .whitespaces),
                                                 bio: bio.trimmingCharacters(in: .whitespaces),
                                                 username: handle == original ? nil : handle)
            saving = false
            if ok {
                onClose()
            } else {
                note = session.error
            }
        }
    }
}

// MARK: - Устройства

struct NXDevicesScreen: View {
    let session: Session
    var onClose: () -> Void

    @Environment(\.nx) var p

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Устройства")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(p.text)
                        Spacer()
                        Button("Готово") { onClose() }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.accent)
                    }

                    Text("Каждое устройство входит по своему ключу. Отозвать чужое можно с того устройства, где ключ аккаунта, — этот экран показывает, где вы вошли.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(p.textSecondary)
                        .lineSpacing(2)

                    ForEach(session.devices) { device in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(device.name)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(p.text)
                                if device.isRevoked {
                                    Text("отозвано")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(p.danger)
                                }
                            }
                            Text("\(device.platform) · \(device.trusted ? "доверенное" : "не подтверждено")")
                                .font(.system(size: 12))
                                .foregroundStyle(p.textSecondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                .padding(18)
            }
        }
        .task { await session.loadDevices() }
    }

}

// MARK: - Почта

struct NXEmailScreen: View {
    let session: Session
    var status: APIEmailStatus?
    var onClose: () -> Void

    @Environment(\.nx) var p

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Почта")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(p.text)
                    Spacer()
                    Button("Готово") { onClose() }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.accent)
                }

                if let status, !status.email.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(status.email)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.text)
                        Text(status.verified ? "Подтверждена" : "Не подтверждена")
                            .font(.system(size: 12.5))
                            .foregroundStyle(status.verified ? p.online : p.danger)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    Text("Почта не привязана. Она нужна для восстановления доступа и для входа на новом устройстве.")
                        .font(.system(size: 13))
                        .foregroundStyle(p.textSecondary)
                        .lineSpacing(2)
                }

                Text("Смена адреса требует кода из письма и пока выполняется на iOS-клиенте. Здесь видно текущий адрес и его статус.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textTertiary)
                    .lineSpacing(2)

                Spacer()
            }
            .padding(18)
        }
    }
}

// MARK: - Контакты

/// Люди, с которыми уже есть переписка, плюс поиск по @username. Это не
/// адресная книга телефона: NEXUS не читает контакты устройства.
struct NXContactsScreen: View {
    let session: Session
    var onClose: () -> Void

    @Environment(\.nx) var p
    @State var query = ""
    @State var results: [APIUser] = []
    @State var searching = false

    private struct Person: Identifiable {
        let id: String
        let name: String
        let username: String
        let verified: Bool
    }

    private var people: [Person] {
        var seen = Set<String>()
        var list: [Person] = []
        for chat in session.chats {
            // Официальный канал — не человек; группы в контакты не входят.
            guard !chat.official, chat.type == "direct", let peer = chat.peer else { continue }
            guard !seen.contains(peer.id) else { continue }
            seen.insert(peer.id)
            list.append(Person(id: peer.id,
                               name: chat.displayTitle,
                               username: peer.username,
                               verified: peer.verified ?? false))
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var filtered: [Person] {
        let value = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !value.isEmpty else { return people }
        return people.filter {
            $0.name.lowercased().contains(value) || $0.username.lowercased().contains(value)
        }
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Контакты")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(p.text)
                        Spacer()
                        Button("Готово") { onClose() }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(p.accent)
                    }

                    TextField("Поиск по @username", text: $query)
                        .font(.system(size: 15))
                        .foregroundStyle(p.text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(p.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .onSubmit { search() }

                    if query.trimmingCharacters(in: .whitespaces).count >= 3 {
                        Button {
                            search()
                        } label: {
                            Text(searching ? "Ищем…" : "Найти в NEXUS")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(p.accent)
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(results) { user in
                        personRow(name: user.displayName.isEmpty ? user.username : user.displayName,
                                  username: user.username,
                                  verified: user.verified ?? false,
                                  user: user)
                    }

                    if results.isEmpty {
                        ForEach(filtered) { person in
                            personRow(name: person.name, username: person.username,
                                      verified: person.verified, user: nil)
                        }
                        if filtered.isEmpty {
                            Text("Здесь появятся люди, с которыми вы переписываетесь. Начните с поиска по @username.")
                                .font(.system(size: 13))
                                .foregroundStyle(p.textSecondary)
                                .lineSpacing(2)
                                .padding(.top, 8)
                        }
                    }
                }
                .padding(18)
            }
        }
    }

    private func personRow(name: String, username: String, verified: Bool, user: APIUser?) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(p.field)
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(p.accent)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                    if verified {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 15))
                    }
                }
                Text("@" + username)
                    .font(.system(size: 12))
                    .foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 0)
            if let user {
                Button {
                    Task {
                        await session.startChat(with: user)
                        onClose()
                    }
                } label: {
                    Image(systemName: "bubble.left")
                        .font(.system(size: 13))
                        .foregroundStyle(p.accent)
                        .frame(width: 32, height: 32)
                        .background(p.accentSoft, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 8)
    }

    private func search() {
        let value = query.trimmingCharacters(in: .whitespaces)
        guard value.count >= 3 else { return }
        searching = true
        Task {
            let found = await session.searchUsers(value)
            searching = false
            results = found
        }
    }
}

/// Версия сборки для экрана настроек. Читается из Info.plist, который Skip
/// заполняет из Skip.env, поэтому номер здесь всегда совпадает с APK.
enum NXBuildInfo {
    static var version: String {
        let value = AndroidBridge.appVersion()
        return value.isEmpty ? "—" : value
    }
}
