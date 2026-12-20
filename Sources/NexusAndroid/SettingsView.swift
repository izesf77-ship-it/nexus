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
    var embedded = false
    var profileShortcuts = false
    @AppStorage("nexus.text.scale") private var scale = 1.0
    var onClose: () -> Void

    @Environment(\.nx) var p
    @State var showEdit = false
    @State var showDevices = false
    @State var showKey = false
    @AppStorage("nexus.animations") private var animations = true
    @AppStorage("nexus.haptics") private var haptics = true
    @State private var showSecurity = false
    @State private var showEncryption = false
    @State private var showLicenses = false
    @State private var showAbout = false
    @State private var restrictionLevel: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var keyStatus = "Копия не подтверждена"
    @State private var confirmRotation = false
    @State private var revealed: RecoveryKey?
    @State private var recoveryWarning: String?
    @State private var showingRecovery = false
    @State private var renewed = false
    @State private var copied = false
    @State private var showPrivacy = false
    @State private var showSupport = false
    @State private var showStorage = false
    @State private var showLimits = false
    @State private var showStyle = false
    @State private var showWallpaper = false
    @AppStorage("nexus.appearance.mode") private var theme = "system"
    @State var email: APIEmailStatus?

    private var me: APIUser? { session.me }

    var body: some View {
        Group {
            if profileShortcuts {
                profileLinks
            } else {
                settingsContent
            }
        }
        .task {
            email = try? await session.api.emailStatus()
            if !profileShortcuts {
                await session.loadDevices()
                restrictionLevel = try? await session.api.restrictions().level
            }
            if let username = me?.username, AndroidSecureStore.load()?.username == username {
                if let status = try? await session.api.recoveryStatus() {
                    keyStatus = status.hasEscrow ? "Сохранён · показать" : "Восстановление не настроено"
                }
            } else {
                keyStatus = "На этом устройстве не сохранён"
            }
        }
        .alert("Перевыпустить ключ восстановления?", isPresented: $confirmRotation) {
            Button("Перевыпустить", role: .destructive) { requestKey(rotate: true) }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будет создан новый ключ, старый сразу перестанет открывать аккаунт. Новый ключ нужно будет сохранить заново.")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { hideRecovery() }
        }
        .sheet(isPresented: $showingRecovery) {
            recoveryScreen.onDisappear { hideRecovery() }
        }
        .sheet(isPresented: $showSecurity) { securityCenter }
        .sheet(isPresented: $showEncryption) {
            NXPanel("Сквозное шифрование", close: { showEncryption = false }) {
                fact("Ключи", "Ключи создаются на устройстве. Данные для входа защищены Android Keystore.")
                fact("Группы", "У каждого зашифрованного диалога отдельная MLS-группа. Устройства получают ключи при вступлении.")
                fact("Сервер", "Сервер хранит и пересылает зашифрованные личные сообщения.")
                fact("Метаданные", "Сервер знает, кто и когда отправил сообщение.")
                fact("Ограничение", "Если устройство потеряно, а ключ восстановления не сохранён, вернуть доступ к аккаунту невозможно.")
            }
        }
        .sheet(isPresented: $showAbout) { NXAboutAndroid { showAbout = false } }
        .sheet(isPresented: $showLicenses) {
            NXPanel("Лицензии", close: { showLicenses = false }) {
                fact("Swift", "Apache License 2.0 с исключением для библиотек Swift")
                fact("Jetpack Compose", "Apache License 2.0")
                fact("OpenMLS", "MIT License · Реализация MLS (RFC 9420)")
                fact("NexusCrypto", "Обёртка над OpenMLS для NEXUS")
                fact("PostgreSQL", "PostgreSQL License · База данных")
                fact("Caddy", "Apache License 2.0 · TLS и обратный прокси")
                fact("Go", "BSD 3-Clause · Сервер")
            }
        }
        .sheet(isPresented: $showEdit) {
            NXProfileEditScreen(session: session) { showEdit = false }
        }
        .sheet(isPresented: $showDevices) {
            NXDevicesScreen(session: session) { showDevices = false }
        }
        .sheet(isPresented: $showKey) {
            NXEmailScreen(session: session, status: $email) { showKey = false }
        }
        .sheet(isPresented: $showSupport) {
            NXHelpCenter(close: { showSupport = false }, appeal: {
                showSupport = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showLimits = true }
            })
        }
        .sheet(isPresented: $showStorage) {
            NXMediaStorage(session: session) { showStorage = false }
        }
        .sheet(isPresented: $showPrivacy) {
            NXPresenceEditor(session: session) { showPrivacy = false }
        }
        .sheet(isPresented: $showLimits) {
            NXLimitsScreen(session: session) { showLimits = false }
        }
        .sheet(isPresented: $showWallpaper) {
            NXDefaultWallpapers(session: session) { showWallpaper = false }
        }
        .sheet(isPresented: $showStyle) {
            NXAppearance(session: session, mode: $theme) { showStyle = false }
        }
    }

    private func preference(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 15)).foregroundStyle(p.text)
                Text(detail).font(.caption).foregroundStyle(p.textSecondary)
            }
        }.tint(p.accent).padding(.vertical, 12)
    }

    private func fact(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(p.textSecondary)
        }.frame(maxWidth: .infinity, alignment: .leading).accountCard(p)
    }

    private func securityDestination(_ open: @escaping () -> Void) {
        showSecurity = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { open() }
    }

    private var restrictionsSummary: String {
        guard let restrictionLevel else { return "Проверить" }
        switch restrictionLevel {
        case "blocked": return "Аккаунт заблокирован"
        case "restricted": return "Временные ограничения"
        case "new": return "Стартовые лимиты"
        default: return "Без ограничений"
        }
    }

    private var securityCenter: some View {
        let restricted = restrictionLevel == "blocked" || restrictionLevel == "restricted"
        let ready = email?.verified == true && keyStatus.hasPrefix("Сохранён") && !restricted && restrictionLevel != nil
        return NXPanel("Центр безопасности", close: { showSecurity = false }) {
            fact(ready ? "Аккаунт защищён" : "Есть что проверить",
                 ready ? "Восстановление настроено, почта подтверждена, ограничений нет." : "Проверьте пункты ниже.")
            card {
                navRow("Ключ восстановления", detail: keyStatus, icon: "lock") {
                    securityDestination { requestKey(rotate: false) }
                }
                divider
                navRow("Email", detail: emailText, icon: "envelope") {
                    securityDestination { showKey = true }
                }
                divider
                navRow("Устройства", detail: session.deviceListFailed ? "Не удалось загрузить" :
                    "\(session.devices.filter { !$0.isRevoked }.count) активных", icon: "laptopcomputer") {
                    securityDestination { showDevices = true }
                }
                divider
                navRow("Ограничения", detail: restricted ? "Есть ограничения" : "Лимиты аккаунта", icon: "shield") {
                    securityDestination { showLimits = true }
                }
                divider
                navRow("Сквозное шифрование", detail: "MLS, ключи только на устройстве", icon: "lock") {
                    securityDestination { showEncryption = true }
                }
            }
            Text("Отзыв устройства прекращает его доступ к новым сообщениям. История, уже расшифрованная на устройстве, остаётся на нём.")
                .font(.footnote).foregroundStyle(p.textSecondary)
        }
    }

    // Share authentication and key dismissal with the full settings screen.
    private var profileLinks: some View {
        VStack(spacing: 18) {
            VStack(spacing: 8) {
                section("Безопасность")
                card {
                    recoveryRow
                    divider
                    navRow("Устройства", detail: "Управление входами и отзыв", icon: "iphone") {
                        showDevices = true
                    }
                    divider
                    navRow("Email", detail: emailText, icon: "envelope") { showKey = true }
                }
            }
            VStack(spacing: 8) {
                section("Приложение")
                card {
                    navRow("О NEXUS", detail: NXBuildInfo.version, icon: "info.circle") { showAbout = true }
                }
            }
        }
    }

    private var recoveryRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            navRow("Ключ восстановления", detail: keyStatus, icon: "lock") {
                requestKey(rotate: false)
            }.disabled(session.recoveryOperation != nil)
            if let recoveryWarning, revealed == nil {
                Text(recoveryWarning).font(.caption).foregroundStyle(p.danger).padding(.bottom, 10)
            }
        }
    }

    private var settingsContent: some View {
        ZStack {
            NXScreenBackground()

            ScrollView {
                VStack(spacing: 14) {
                    HStack {
                        Text("Настройки").font(p.font(32, weight: .bold)).tracking(-0.4).foregroundStyle(p.text)
                        Spacer()
                        if !embedded { Button("Готово", action: onClose).foregroundStyle(p.accent).frame(height: 44) }
                    }
                    if let me {
                        ProfileGallery(api: session.api, user: me, accent: p.accent, size: 76, update: session.applyProfilePhoto)
                            .id(me.id)
                    }
                    Button {
                        if embedded { onClose() } else { showEdit = true }
                    } label: { header }.buttonStyle(.plain)
                    section("Аккаунт")
                    card {
                        navRow("Профиль", detail: "Имя и описание", icon: "person.crop.circle") {
                            if embedded { onClose() } else { showEdit = true }
                        }
                        divider
                        navRow("Email", detail: emailText, icon: "envelope") { showKey = true }
                        divider
                        navRow("Ограничения", detail: restrictionsSummary, icon: "shield") { showLimits = true }
                    }

                    section("Внешний вид")
                    card {
                        navRow("Темы и оформление", detail: session.appearance.active.name, icon: "paintpalette") {
                            showStyle = true
                        }
                        divider
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Размер текста").font(.system(size: 15.5)).foregroundStyle(p.text)
                                Spacer()
                                Text(scale < 0.95 ? "меньше" : (scale < 1.05 ? "стандарт" : "больше"))
                                    .font(.caption).foregroundStyle(p.textTertiary)
                            }
                            HStack(spacing: 5) {
                                sizeChoice("Меньше", 0.9)
                                sizeChoice("Стандарт", 1.0)
                                sizeChoice("Больше", 1.15)
                            }
                        }.padding(.vertical, 14)
                        divider
                        navRow("Фон чатов", detail: NXChatBackgroundPreset.preset(id: session.appearance.wallpaper)?.title,
                               icon: "photo") { showWallpaper = true }
                        divider
                        preference("Анимации", "Плавные переходы", $animations)
                    }
                    section("Уведомления")
                    card {
                        preference("Звук и вибрация", "Отклик на действия", $haptics)
                        divider
                        navRow("Push-уведомления", detail: session.pushStatus, icon: "bell") {
                            AndroidBridge.pushSettings()
                        }
                    }
                    section("Безопасность")
                    card {
                        navRow("Центр безопасности", detail: "Ключи, устройства, доступ", icon: "lock") {
                            showSecurity = true
                        }
                        divider
                        navRow("Устройства", detail: "Активные входы", icon: "iphone") { showDevices = true }
                        divider
                        recoveryRow
                        divider
                        navRow("Перевыпустить ключ", detail: "Старый ключ перестанет работать", icon: "arrow.clockwise") {
                            confirmRotation = true
                        }.disabled(session.recoveryOperation != nil)
                        divider
                        navRow("Сквозное шифрование", detail: "MLS, ключи только на устройстве", icon: "lock") {
                            showEncryption = true
                        }
                        divider
                        navRow("Конфиденциальность", detail: "Активность, статус «в сети», данные", icon: "lock") { showPrivacy = true }

                    }

                    section("Данные и поддержка")
                    card {
                        navRow("Локальные данные", detail: "Вложения на этом устройстве", icon: "folder") { showStorage = true }
                        divider
                        navRow("Центр поддержки", detail: "Обращения, апелляции, справка", icon: "questionmark.circle") { showSupport = true }
                    }
                    section("О приложении")
                    card {
                        navRow("О NEXUS", detail: "Версия " + NXBuildInfo.version, icon: "info.circle") { showAbout = true }
                        divider
                        navRow("Лицензии", detail: nil, icon: "doc.text") { showLicenses = true }
                    }

                    NXConfirmLogout(session: session, onClose: onClose)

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
    }

    private func hideRecovery() {
        revealed = nil
        showingRecovery = false
        copied = false
    }

    private func requestKey(rotate: Bool) {
        recoveryWarning = nil
        Task { @MainActor in
            session.authorizeRecovery(rotate: rotate) { key, warning in
                recoveryWarning = warning
                if let key, scenePhase != .background {
                    renewed = rotate
                    revealed = key
                    showingRecovery = true
                }
            }
        }
    }

    private var recoveryScreen: some View {
        ZStack {
            NXScreenBackground()
            ScrollView {
                VStack(spacing: 18) {
                    Text(renewed ? "Сохраните ключ" : "Ваш ключ восстановления")
                        .font(.system(size: 24, weight: .bold)).foregroundStyle(p.text)
                    Text("Это единственный способ вернуть аккаунт, если телефон потеряется. Никому не сообщайте ключ.")
                        .font(.subheadline).foregroundStyle(p.textSecondary)
                    if let key = revealed {
                        Text(key.grouped)
                            .font(.system(size: 19, weight: .semibold, design: .monospaced))
                            .foregroundStyle(p.text).padding(18)
                            .frame(maxWidth: .infinity)
                            .background(p.card, in: RoundedRectangle(cornerRadius: 16))
                        NXRecoveryExportButton(username: me?.username ?? "", keyText: key.text)
                        Button(copied ? "Скопировано" : "Скопировать ключ") {
                            UIPasteboard.general.string = key.text
                            copied = true
                        }.foregroundStyle(p.accent)
                    }
                    if let recoveryWarning {
                        Text(recoveryWarning).font(.caption).foregroundStyle(p.danger)
                    }
                    Button { hideRecovery() } label: {
                        Text(renewed ? "Я сохранил ключ" : "Готово")
                            .font(.headline).foregroundStyle(p.accentText)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 14))
                    }.buttonStyle(.plain)
                }.padding(20)
            }
        }
    }

    private var emailText: String {
        guard let email else { return "Проверить" }
        if email.email.isEmpty { return "не привязана" }
        return email.verified ? email.email : "\(email.email) · не подтверждена"
    }

    private var header: some View {
        HStack(spacing: 12) {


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
                Text(me?.bio?.isEmpty == false ? (me?.bio ?? "") : "Профиль и безопасность")
                    .font(.caption).lineLimit(1).foregroundStyle(p.textTertiary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(p.textTertiary)
        }
        .accountCard(p)
    }

    private func section(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(size: 12.5, weight: .semibold)).tracking(0.7)
            .foregroundStyle(p.textTertiary).padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
    }

    private func sizeChoice(_ title: String, _ value: Double) -> some View {
        Button { scale = value; AndroidBridge.tapFeedback() } label: {
            Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(scale == value ? p.accent : p.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(scale == value ? p.accentSoft : p.field, in: RoundedRectangle(cornerRadius: 9))
                .frame(minHeight: 44)
        }.buttonStyle(.plain)
    }

    private var divider: some View {
        Rectangle().fill(p.hairline).frame(height: 0.6).padding(.leading, 44)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .padding(.horizontal, 16)
            .background(p.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(p.hairline, lineWidth: 1))
    }

    private func navRow(_ title: String, detail: String?, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(p.accent)
                    .frame(width: 32, height: 32)
                    .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(p.font(16)).foregroundStyle(p.text)
                    if let detail, !detail.isEmpty {
                        Text(detail).font(p.font(13)).foregroundStyle(p.textSecondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.textTertiary)
            }
            .frame(minHeight: 64).background(Color.clear)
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

    @State private var checkedHandle = ""
    @State private var availability = ""
    @State private var confirmAvatarRemoval = false
    private var handle: String { username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var changed: Bool { !handle.isEmpty && handle != session.me?.username.lowercased() }
    private var validHandle: Bool { NXProfileRules.valid(handle) }

    private var canSave: Bool {
        guard !saving, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.count <= 64, bio.count <= 160 || bio == session.me?.bio else { return false }
        return !changed || (validHandle && checkedHandle == handle && availability != "taken")
    }

    @MainActor private func checkHandle() async {
        checkedHandle = ""
        availability = ""
        guard changed, validHandle else { return }
        let target = handle
        let owner = session.me?.id
        do {
            try await Task.sleep(nanoseconds: 350_000_000)
            try Task.checkCancellation()
            _ = try await session.api.lookup(username: target)
            guard !Task.isCancelled, target == handle, owner == session.me?.id else { return }
            availability = "taken"
        } catch {
            guard !Task.isCancelled, target == handle, owner == session.me?.id else { return }
            availability = (error as? APIError)?.code == "not_found" ? "available" : "unknown"
        }
        checkedHandle = target
    }

    private var usernameHint: String {
        if !changed { return "Менять можно в любой момент, но не чаще пяти раз в сутки." }
        if !validHandle { return "Введите от 4 до 32 латинских букв без пробелов и цифр." }
        if checkedHandle != handle { return "Проверяем…" }
        if availability == "taken" { return "Занят другим аккаунтом" }
        if availability == "available" { return "Свободен" }
        return "Не удалось проверить. Сервер проверит имя при сохранении."
    }

    var body: some View {
        ZStack {
            NXScreenBackground()

            VStack(spacing: 0) {
                ZStack {
                    Text("Профиль").font(p.font(17, weight: .semibold)).foregroundStyle(p.text)
                    HStack {
                        Button(action: onClose) { NXToolbarLabel(title: "Отмена") }
                            .buttonStyle(.plain).disabled(saving)
                        Spacer()
                    }
                }.padding(.horizontal, 18).padding(.vertical, 10)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        avatarRow.disabled(saving)
                            .alert("Удалить главное фото?", isPresented: $confirmAvatarRemoval) {
                                Button("Удалить", role: .destructive) {
                                    Task {
                                        saving = true
                                        if !(await session.removeAvatar()) { note = session.error }
                                        saving = false
                                    }
                                }
                                Button("Отмена", role: .cancel) {}
                            }

                        field("Имя", text: $name, hint: "Как вас называть")
                        field("Username", text: $username, hint: "4–32 латинские буквы", plain: true)
                        Text(usernameHint).font(.caption)
                            .foregroundStyle(changed && (!validHandle || availability == "taken") ? p.danger : p.textSecondary)
                            .task(id: handle) { await checkHandle() }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("О себе").font(.caption)
                                Spacer()
                                Text(String(bio.count) + "/160").font(.caption)
                                    .foregroundStyle(bio.count > 160 ? p.danger : p.textSecondary)
                            }.foregroundStyle(p.textSecondary)
                            TextField("О себе", text: $bio, axis: .vertical)
                                .textFieldStyle(.plain).lineLimit(5)
                                .font(.system(size: 15)).foregroundStyle(p.text)
                                .frame(minHeight: 80, alignment: .topLeading)
                                .background(p.field, in: RoundedRectangle(cornerRadius: 13))
                        }
                        Text("Username — это адрес, по которому вас находят. 4–32 латинские буквы, без цифр, пробелов и знаков препинания.")
                            .font(.caption).foregroundStyle(p.textSecondary)
                        if name.count > 64 || (bio.count > 160 && bio != session.me?.bio) {
                            Text("Имя до 64 символов, описание до 160.").font(.caption).foregroundStyle(p.danger)
                        }

                        if let note {
                            Text(note)
                                .font(.system(size: 12.5))
                                .foregroundStyle(p.danger)
                        }

                        NXAuthButton(title: "Сохранить", enabled: canSave, busy: saving, action: save)
                    }
                    .padding(18)
                }.scrollDismissesKeyboard(.interactively)
            }
        }
        .interactiveDismissDisabled(saving)
        .task {
            name = session.me?.displayName ?? ""
            bio = session.me?.bio ?? ""
            username = session.me?.username ?? ""
        }
    }

    private var avatarRow: some View {
        VStack(spacing: 6) {
            Button {
                let owner = session.me?.id
                AndroidPhotoPicker.pickFeedImages(maximum: 1, profile: true, crop: true) { photos, failure in
                    guard session.me?.id == owner, let data = photos.first else {
                        note = failure
                        return
                    }
                    Task {
                        saving = true
                        let ok = await session.updateAvatar(data: data)
                        saving = false
                        if !ok { note = session.error }
                    }
                }
            } label: {
                VStack(spacing: 10) {
                    ZStack(alignment: .bottomTrailing) {
                        NXAvatar(name: name, size: 96, url: session.me?.avatarURL)
                        Image(systemName: "camera").font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.accentText).frame(width: 32, height: 32)
                            .background(p.accentSolid, in: Circle())
                            .overlay { Circle().stroke(p.bg, lineWidth: 2) }
                    }
                    Text("Нажмите на фото, чтобы изменить")
                        .font(.caption).foregroundStyle(p.textSecondary)
                }
            }
            .buttonStyle(.plain)

            if session.me?.avatarURL != nil {
                Button {
                    confirmAvatarRemoval = true
                } label: {
                    Text("Удалить фото")
                        .font(.system(size: 13))
                        .foregroundStyle(p.danger)
                }
                .buttonStyle(.plain)
            }
        }.frame(maxWidth: .infinity)
    }

    private func field(_ title: String, text: Binding<String>, hint: String,
                       plain: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.textSecondary)
            HStack(spacing: 0) {
                if plain { Text("@").foregroundStyle(p.textSecondary).padding(.leading, 14) }
                TextField(hint, text: text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .foregroundStyle(p.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .frame(minHeight: 56)
            .background(p.field, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        note = nil
        let newUsername = changed ? handle : nil
        Task {
            let ok = await session.updateProfile(displayName: name.trimmingCharacters(in: .whitespaces),
                                                 bio: bio.trimmingCharacters(in: .whitespaces),
                                                 username: newUsername)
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

    @State private var retry = 0
    @State private var failed = false
    private var term: String { NXChatFilter(query, unreadOnly: false).query }

    private var contacts: [APIUser] {
        var seen = Set<String>()
        return session.chats.compactMap { chat -> APIUser? in
            guard !chat.isOfficial, chat.type == "direct", let peer = chat.peer,
                  !chat.isSaved, peer.id != session.me?.id,
                  seen.insert(peer.id).inserted else { return nil }
            return peer
        }.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var people: [APIUser] {
        let filter = NXChatFilter(query, unreadOnly: false)
        return contacts.filter { filter.matches(title: $0.displayName, username: $0.username, unread: 0) }
    }

    @MainActor private func search() async {
        let value = term
        results = []
        failed = false
        searching = value.count >= 3
        guard searching else { return }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
            try Task.checkCancellation()
            let users = try await session.api.searchUsers(value)
            guard !Task.isCancelled, value == term else { return }
            let known = Set(people.map { $0.id })
            results = users.filter { $0.official != true && $0.id != NXSystemIdentity.userID && $0.id != session.me?.id && !known.contains($0.id) }
        } catch {
            guard !Task.isCancelled, value == term else { return }
            failed = true
        }
        searching = false
    }

    @State private var copyHandle = ""
    @State private var confirmCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Контакты").font(p.font(32, weight: .bold)).foregroundStyle(p.text)
                    Text(contacts.isEmpty ? "Люди из ваших диалогов" : String(contacts.count) + " человек")
                        .font(.caption).foregroundStyle(p.textSecondary)
                }
                Spacer()
                NXCircleAction(symbol: "xmark", label: "Закрыть", action: onClose)
            }
            NXSheetSearch(query: $query, placeholder: "Имя или @username") { retry += 1 }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !people.isEmpty {
                        Text("Люди в диалогах").font(.caption).foregroundStyle(p.textSecondary).padding(.leading, 14)
                        contactList(people)
                    }
                    if searching {
                        VStack(spacing: 10) {
                            ProgressView().tint(p.accent)
                            Text("Ищем в NEXUS…").font(.caption).foregroundStyle(p.textSecondary)
                        }.frame(maxWidth: .infinity).padding(.top, people.isEmpty ? 60 : 8)
                    }
                    if failed {
                        Button("Повторить поиск в NEXUS") { retry += 1 }.foregroundStyle(p.accent)
                    } else if !results.isEmpty {
                        Text("Найдено в NEXUS").font(.caption).foregroundStyle(p.textSecondary)
                        contactList(results)
                    } else if !searching && people.isEmpty {
                        emptyResults
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 32)
            }
            .refreshable { await session.reloadChats() }
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, 18).padding(.top, 18)
        .background(NXScreenBackground())
        .confirmationDialog("Контакты", isPresented: $confirmCopy) {
            Button("Скопировать @" + copyHandle) {
                UIPasteboard.general.string = "@" + copyHandle
                AndroidBridge.tapFeedback()
            }
            Button("Отмена", role: .cancel) {}
        }
        .task(id: String(retry) + ":" + term) { await search() }
    }

    private var emptyResults: some View {
        let empty = term.isEmpty && contacts.isEmpty
        return VStack(spacing: 10) {
            Image(systemName: empty ? "person.2" : "magnifyingglass").font(.system(size: 36))
            Text(empty ? "Пока никого" : (term.count >= 3 ? "Никого не нашли" : "Ничего не найдено"))
                .font(p.font(18, weight: .semibold)).foregroundStyle(p.text)
            Text(empty ? "Здесь появятся люди, с которыми вы переписываетесь. Начните с поиска по username."
                 : (term.count < 3 ? "Попробуйте другое имя или username." : "Проверьте username. Он состоит из латиницы, цифр и _."))
                .font(.subheadline).multilineTextAlignment(.center)
        }.foregroundStyle(p.textSecondary).padding(.top, 64).frame(maxWidth: .infinity)
    }

    private func contactList(_ users: [APIUser]) -> some View {
        VStack(spacing: 0) {
            ForEach(users) { user in
                personRow(user)
                    .onLongPressGesture(minimumDuration: 0.45) {
                        guard !user.username.isEmpty else { return }
                        copyHandle = user.username
                        confirmCopy = true
                    }
                if user.id != users.last?.id { Divider().padding(.leading, 58) }
            }
        }.padding(.horizontal, 12)
            .background(p.card, in: RoundedRectangle(cornerRadius: 20))
    }

    private func personRow(_ user: APIUser) -> some View {
        let name = user.displayName.isEmpty ? user.username : user.displayName
        return Button {
            Task {
                await session.startChat(with: user)
                onClose()
            }
        } label: {
            HStack(spacing: 12) {
                NXAvatar(name: name, size: 46, url: user.avatarURL)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(name).font(p.font(16.5, weight: .semibold)).foregroundStyle(p.text).lineLimit(1)
                        if user.verified == true { NXVerifiedBadge(size: 14) }
                    }
                    Text("@" + user.username).font(p.font(13)).foregroundStyle(p.textSecondary)
                }
                Spacer()
                Image(systemName: "bubble.left").font(.system(size: 15)).foregroundStyle(p.accent)
                    .frame(width: 32, height: 32).background(p.accentSoft, in: Circle())
            }.padding(.vertical, 10)
        }.buttonStyle(.plain)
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

struct NXConfirmLogout: View {
    let session: Session
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var confirm = false

    var body: some View {
        VStack(spacing: 10) {
            if confirm {
                Text("Выйти из аккаунта на этом устройстве? Для повторного входа сохраните ключ восстановления.")
                    .font(.subheadline).foregroundStyle(p.text)
                HStack {
                    Button("Отмена") { confirm = false }.foregroundStyle(p.accent)
                    Spacer()
                    Button("Выйти") { session.signOut(); onClose() }.foregroundStyle(p.danger)
                }.frame(minHeight: 44)
            } else {
                Button("Выйти из аккаунта") { confirm = true }
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(p.danger)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }.accountCard(p)
    }
}

struct NXHelpCenter: View {
    let close: () -> Void
    let appeal: () -> Void
    @State private var noEmailApp = false
    @Environment(\.nx) private var p

    var body: some View {
        NXPanel("Центр поддержки", close: close) {
            Button("Написать в поддержку") { noEmailApp = !AndroidBridge.composeSupportEmail() }
                .foregroundStyle(p.accent).accountCard(p)
            if noEmailApp {
                Text("Почтовое приложение не найдено. Адрес для связи — support@zoomix-one.ru.")
            }
            Text("Никому не сообщайте ключ восстановления или коды из писем. Поддержка их не спрашивает.")
                .font(.subheadline).foregroundStyle(p.textSecondary)
            Button("Ограничения и апелляции", action: appeal).foregroundStyle(p.accent).accountCard(p)
            Text("Частые вопросы").font(.headline)
            fact("Как восстановить доступ?", "На экране входа введите имя пользователя и сохранённый ключ из 32 символов. Почта для регистрации не заменяет ключ.")
            fact("Как прочитать чат без отметки?", "Удерживайте строку чата и выберите «Предпросмотр». Доступны последние сообщения, сохранённые на устройстве.")
            fact("Где включить приватность?", "В настройках откройте «Приватность», чтобы выбрать, кому видна ваша активность.")
            fact("Что зашифровано?", "Переписка и заметки в Избранном зашифрованы. Публикации и комментарии каналов хранятся на сервере без сквозного шифрования.")
        }
    }

    private func fact(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(p.textSecondary)
        }.accountCard(p)
    }
}

struct NXMediaStorage: View {
    let session: Session
    let close: () -> Void
    @Environment(\.nx) private var p
    @State private var bytes: Int64 = 0
    @State private var confirm = false
    @State private var busy = true
    @State private var failed = false

    var body: some View {
        NXPanel("Память устройства", close: close) {
            Text("Полученные вложения").font(.headline)
            if busy { ProgressView() }
            else { Text(NXDocumentFormat.bytes(bytes)).font(.title2.bold()) }
            Text("Учитываются загруженные вложения из доступной истории. Сообщения, черновики и исходящие файлы сохранятся. Если срок хранения на сервере истёк, скачать файл снова не получится.")
                .foregroundStyle(p.textSecondary)
            if failed { Text("Не все файлы удалось удалить.").foregroundStyle(p.danger) }
            if confirm {
                Text("Удалить локальные копии вложений?")
                HStack {
                    Button("Отмена") { confirm = false }
                    Spacer()
                    Button("Удалить копии") { Task { await scan(clear: true) } }.foregroundStyle(p.danger)
                }.disabled(busy)
            } else {
                Button("Очистить кэш") { confirm = true }.disabled(busy || bytes == 0)
                    .foregroundStyle(p.danger).accountCard(p)
            }
        }.task { await scan(clear: false) }
    }

    @MainActor private func scan(clear: Bool) async {
        busy = true
        confirm = false
        let paths = session.downloadableFiles()
        let result = await Task.detached(priority: .utility) { () -> (Int64, Bool) in
            var total: Int64 = 0
            var errors = false
            for url in paths {
                guard let info = try? FileManager.default.attributesOfItem(atPath: url.path),
                      info[.type] as? FileAttributeType == .typeRegular else { continue }
                if clear {
                    do { try FileManager.default.removeItem(at: url); continue }
                    catch { errors = true }
                }
                total += (info[.size] as? NSNumber)?.int64Value ?? 0
            }
            return (total, errors)
        }.value
        bytes = result.0
        failed = result.1
        busy = false
    }
}

struct NXAboutAndroid: View {
    let close: () -> Void
    @Environment(\.nx) private var p
    @State private var taps = 0
    @State private var copied = false
    @State private var diagnostics = false

    var body: some View {
        NXPanel("О NEXUS", close: close) {
            VStack(spacing: 10) {
                NXBrandMark(size: 76)
                Text("NEXUS").font(.title).bold()
                Text("Версия " + NXBuildInfo.version).font(.subheadline).foregroundStyle(p.textSecondary)
                    .onTapGesture {
                        taps += 1
                        if taps == 7 {
                            diagnostics.toggle()
                            taps = 0
                            AndroidBridge.tapFeedback()
                        }
                    }
            }.frame(maxWidth: .infinity)
            Text("Шифрование · MLS (OpenMLS)").accountCard(p)
            if diagnostics {
                Button(copied ? "Скопировано" : "Скопировать сведения о сборке") {
                    UIPasteboard.general.string = "NEXUS Android " + NXBuildInfo.version
                    copied = true
                    AndroidBridge.tapFeedback()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copied = false }
                }.foregroundStyle(p.accent)
            }
        }
    }
}

enum NXProfileRules {
    static func valid(_ handle: String) -> Bool {
        (4...32).contains(handle.utf8.count) && handle.utf8.allSatisfy { (97...122).contains($0) }
    }
}

struct NXDefaultWallpapers: View {
    let session: Session
    let close: () -> Void
    @Environment(\.nx) private var p
    @State private var choice = ""

    var body: some View {
        NXPanel("Фон по умолчанию", close: close) {
            Text("Для всех чатов без собственного фона").font(.subheadline).foregroundStyle(p.textSecondary)
            if let preset = NXChatBackgroundPreset.preset(id: choice) {
                ZStack {
                    NXChatBackgroundView(preset: preset, dark: p.isDark)
                    VStack(spacing: 12) {
                        HStack {
                            sample("Привет!", false)
                            Spacer()
                        }
                        HStack {
                            Spacer()
                            sample("Как ты?", true)
                        }
                    }.padding(16)
                }.frame(height: 150).clipShape(RoundedRectangle(cornerRadius: 18))
            }
            Button {
                let id = choice
                Task { await session.appearance.setDefaultBackground(id, api: session.api) }
                close()
            } label: {
                Text("Применить").font(.headline).foregroundStyle(p.accentText)
                    .frame(maxWidth: .infinity, minHeight: 46).background(p.accentSolid, in: Capsule())
            }.buttonStyle(.plain).disabled(choice.isEmpty)
            ForEach(NXChatBackgroundPreset.all) { item in
                Button { choice = item.id } label: {
                    HStack(spacing: 14) {
                        NXChatBackgroundView(preset: item, dark: p.isDark)
                            .frame(width: 62, height: 48).clipShape(RoundedRectangle(cornerRadius: 10))
                        Text(item.title).foregroundStyle(p.text)
                        Spacer()
                        if item.id == choice { Image(systemName: "checkmark").foregroundStyle(p.accent) }
                    }
                }.buttonStyle(.plain)
            }
        }.onAppear { choice = session.appearance.wallpaper }
    }

    private func sample(_ text: String, _ mine: Bool) -> some View {
        Text(text).font(p.messageFont).foregroundStyle(mine ? p.bubbleOutText : p.bubbleInText)
            .padding(11).background(RoundedRectangle(cornerRadius: p.bubbleRadius)
                .fill(p.bubbleFill(mine: mine)).opacity(p.bubbleOpacity))
    }
}
