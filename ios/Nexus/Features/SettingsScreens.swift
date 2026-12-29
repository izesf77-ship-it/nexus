//
//  SettingsScreens.swift
//  NEXUS
//
//  Экраны, на которые ведут настройки: центр безопасности, устройства,
//  поддержка, сведения о приложении. Всё, что здесь показано, приходит из
//  API или из сборки; никаких выдуманных сессий и тикетов.
//

import SwiftUI
import UIKit

// MARK: - Центр безопасности

struct SecurityCenterView: View {
    @EnvironmentObject private var session: AppSession

    @State private var devices: [APIDevice] = []
    @State private var loadingDevices = true

    private var activeDevices: [APIDevice] { devices.filter { !$0.isRevoked } }

    private var recoveryReady: Bool {
        session.recoveryStatus.hasPrefix("Сохранён")
    }

    private var emailReady: Bool { session.emailStatus?.verified == true }

    private var restricted: Bool {
        guard let level = session.restrictions?.level else { return false }
        return level == "restricted" || level == "blocked"
    }

    private var attentionCount: Int {
        var count = 0
        if !recoveryReady { count += 1 }
        if !emailReady { count += 1 }
        if restricted { count += 1 }
        return count
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                statusCard
                NXGroup { NXScreenSetting() }

                NXSection("Доступ") {
                    NXGroup {
                        Button {
                            Task { await session.presentStoredRecoveryKey() }
                        } label: {
                            NXRow(icon: "key.horizontal",
                                  title: "Ключ восстановления",
                                  subtitle: session.recoveryStatus,
                                  tint: recoveryReady ? NXColor.online : NXColor.warning,
                                  showsChevron: true)
                        }
                        .buttonStyle(.plain)

                        NXDivider(leading: 60)

                        NavigationLink {
                            EmailSettingsView()
                        } label: {
                            NXRow(icon: "envelope",
                                  title: "Email",
                                  subtitle: session.emailSummary,
                                  tint: emailReady ? NXColor.online : NXColor.warning,
                                  showsChevron: true)
                        }
                        .buttonStyle(.plain)

                        NXDivider(leading: 60)

                        NavigationLink {
                            DevicesView()
                        } label: {
                            NXRow(icon: "iphone.gen3",
                                  title: "Устройства",
                                  subtitle: loadingDevices ? "Считаем…" : "\(activeDevices.count) активных",
                                  showsChevron: true)
                        }
                        .buttonStyle(.plain)

                        NXDivider(leading: 60)

                        NavigationLink {
                            RestrictionsView()
                        } label: {
                            NXRow(icon: "shield.lefthalf.filled",
                                  title: "Ограничения",
                                  subtitle: session.restrictionsSummary,
                                  tint: restricted ? NXColor.warning : NXColor.online,
                                  showsChevron: true)
                        }
                        .buttonStyle(.plain)

                        NXDivider(leading: 60)

                        NavigationLink {
                            EncryptionInfoView()
                        } label: {
                            NXRow(icon: "lock.square.stack",
                                  title: "Сквозное шифрование",
                                  subtitle: "MLS, ключи на устройстве",
                                  showsChevron: true)
                        }
                        .buttonStyle(.plain)
                    }
                }

                NXSection("Что это значит") {
                    NXCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Ключ восстановления — единственный способ вернуть аккаунт на новом устройстве. Сервер хранит только запечатанную копию и не может открыть её без вашего ключа.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(NXColor.textSecondary)
                                .lineSpacing(2.5)
                                .fixedSize(horizontal: false, vertical: true)

                            Text("Отзыв устройства прекращает его доступ к новым сообщениям. История, уже расшифрованная на устройстве, остаётся на нём.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(NXColor.textSecondary)
                                .lineSpacing(2.5)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXScreenBackground())
        .navigationTitle("Безопасность")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            devices = await session.devices()
            loadingDevices = false
            await session.refreshRecoveryStatus()
            await session.refreshEmailStatus()
            await session.refreshRestrictions()
        }
    }

    private var statusCard: some View {
        NXCard {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill((attentionCount == 0 ? NXColor.online : NXColor.warning).opacity(0.12))
                        .frame(width: 54, height: 54)
                    Image(systemName: attentionCount == 0 ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(attentionCount == 0 ? NXColor.online : NXColor.warning)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(attentionCount == 0 ? "Аккаунт защищён" : "Есть что проверить")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(NXColor.text)
                    Text(attentionCount == 0
                         ? "Восстановление настроено, почта подтверждена, ограничений нет."
                         : "Проверьте пункты ниже — это займёт меньше минуты.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
        }
    }
}

// MARK: - Устройства

struct DevicesView: View {
    @EnvironmentObject private var session: AppSession

    @State private var devices: [APIDevice] = []
    @State private var isLoading = true
    @State private var pendingRevoke: APIDevice?

    private var currentDeviceID: String? { session.identity?.deviceId }

    var body: some View {
        ZStack {
            NXScreenBackground()

            ScrollView {
                VStack(spacing: 12) {
                    if isLoading {
                        ProgressView()
                            .tint(NXColor.accent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 180)
                    } else if devices.isEmpty {
                        NXEmptyState(icon: "iphone.slash",
                                     title: "Нет устройств",
                                     message: "Список появится, когда вы войдёте с другого устройства.")
                            .padding(.top, 40)
                    } else {
                        ForEach(devices) { device in
                            deviceCard(device)
                        }

                        Text("Отзыв устройства не удаляет его ключи, но сервер перестаёт принимать его запросы. Вернуть доступ можно только новым входом по recovery key.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(NXColor.textTertiary)
                            .lineSpacing(2)
                            .padding(.top, 4)
                            .padding(.horizontal, 4)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(NXMetric.screenPadding)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .navigationTitle("Устройства")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            devices = await session.devices()
            isLoading = false
        }
        .refreshable {
            devices = await session.devices()
        }
        .confirmationDialog("Отозвать устройство?",
                            isPresented: Binding(get: { pendingRevoke != nil },
                                                 set: { if !$0 { pendingRevoke = nil } }),
                            presenting: pendingRevoke) { device in
            Button("Отозвать", role: .destructive) {
                Task {
                    await session.revoke(device)
                    devices = await session.devices()
                }
            }
            Button("Отмена", role: .cancel) { pendingRevoke = nil }
        } message: { device in
            Text("«\(device.name)» потеряет доступ к новым сообщениям.")
        }
    }

    private func deviceCard(_ device: APIDevice) -> some View {
        let isCurrent = device.id == currentDeviceID

        return HStack(spacing: 13) {
            Image(systemName: device.platform == "ios" ? "iphone" : "desktopcomputer")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(device.isRevoked ? NXColor.textTertiary : NXColor.accent)
                .frame(width: 42, height: 42)
                .background((device.isRevoked ? NXColor.field : NXColor.accentSoft),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(NXFont.bodyMedium)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)

                    if device.isRevoked {
                        NXTag(text: "отозвано", color: NXColor.danger)
                    } else if isCurrent {
                        NXTag(text: "это устройство", color: NXColor.accent)
                    } else if device.trusted == true {
                        NXTag(text: "доверенное", color: NXColor.online)
                    }
                }

                Text(isCurrent ? "Текущая сессия" : String(device.id.prefix(12)) + "…")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(NXColor.textTertiary)
            }

            Spacer(minLength: 6)

            if !device.isRevoked && !isCurrent {
                Button {
                    pendingRevoke = device
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(.system(size: 19))
                        .foregroundStyle(NXColor.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Отозвать устройство")
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }
}

// MARK: - Поддержка

struct SupportCenterView: View {
    private let supportURL = URL(string: "mailto:support@zoomix-one.ru?subject=NEXUS%20support")

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                NXSection("Обращения") {
                    NXGroup {
                        NavigationLink {
                            RestrictionsView()
                        } label: {
                            NXRow(icon: "shield.lefthalf.filled",
                                  title: "Апелляции",
                                  subtitle: "Оспорить ограничение аккаунта",
                                  showsChevron: true)
                        }
                        .buttonStyle(.plain)

                        NXDivider(leading: 60)

                        if let supportURL {
                            Link(destination: supportURL) {
                                NXRow(icon: "envelope",
                                      title: "Написать в поддержку",
                                      subtitle: "Ответит живой сотрудник")
                            }
                        }
                    }
                }

                NXSection("Частые вопросы") {
                    NXGroup {
                        faq("Что видит сервер?",
                            "Только шифротекст, username и время доставки. Ключи создаются на устройстве, сервер не участвует в обмене ими.")
                        NXDivider(leading: 16)
                        faq("Что будет, если потерять телефон?",
                            "Войдите по recovery key на новом устройстве — сервер отдаст запечатанную копию ключа аккаунта, а ключ расшифрует её локально.")
                        NXDivider(leading: 16)
                        faq("Почему ограничили отправку?",
                            "Лимиты зависят от уровня доверия. Причину и срок видно на экране «Ограничения», там же можно подать апелляцию.")
                        NXDivider(leading: 16)
                        faq("Как сменить email?",
                            "Настройки → Email. Код придёт на новый адрес, а на старый уйдёт предупреждение.")
                    }
                }

                Text("Полноценные тикеты с перепиской и статусами появятся, когда backend добавит их API. Сейчас обращения по ограничениям идут через апелляции, а технические проблемы — через GitHub. Приложение не изображает отправку тикета, которой нет.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(NXColor.textTertiary)
                    .lineSpacing(2.5)
                    .padding(.horizontal, 4)
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXScreenBackground())
        .navigationTitle("Поддержка")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func faq(_ question: String, _ answer: String) -> some View {
        DisclosureGroup {
            Text(answer)
                .font(.system(size: 12.5))
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.bottom, 4)
        } label: {
            Text(question)
                .font(NXFont.bodyMedium)
                .foregroundStyle(NXColor.text)
                .multilineTextAlignment(.leading)
        }
        .tint(NXColor.accent)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - О приложении

struct AboutView: View {
    @State private var copied = false
    /// Технические сведения нужны разработчику, а не человеку, который
    /// проверяет версию. Они открываются семью нажатиями на номер версии.
    @State private var diagnostics = false
    @State private var taps = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 10) {
                    NexusMark(size: 76)
                    Text("NEXUS")
                        .font(.system(size: 24, weight: .bold))
                        .tracking(1.2)
                        .foregroundStyle(NXColor.text)
                    Text("Версия \(BuildStamp.version)")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .onTapGesture {
                            taps += 1
                            if taps >= 7 {
                                diagnostics.toggle()
                                taps = 0
                                Haptics.tap()
                            }
                        }
                }
                .padding(.top, 10)

                NXGroup {
                    infoRow("Канал", BuildStamp.channel)
                    NXDivider(leading: 16)
                    infoRow("Шифрование", "MLS (OpenMLS)")
                    NXDivider(leading: 16)
                    infoRow("Сервер видит", "только шифротекст")
                    if diagnostics {
                        NXDivider(leading: 16)
                        infoRow("Коммит", BuildStamp.commitShort)
                        NXDivider(leading: 16)
                        infoRow("Собрано", BuildStamp.date)
                        NXDivider(leading: 16)
                        infoRow("Конфигурация", BuildStamp.configuration)
                        NXDivider(leading: 16)
                        infoRow("Bundle ID", BuildStamp.bundleID)
                    }
                }

                if diagnostics {
                    Button {
                        UIPasteboard.general.string = BuildStamp.report
                        copied = true
                        Haptics.success()
                        Task {
                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                            copied = false
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            Text(copied ? "Скопировано" : "Скопировать сведения о сборке")
                        }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(NXColor.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXScreenBackground())
        .navigationTitle("О NEXUS")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(NXFont.body)
                .foregroundStyle(NXColor.text)
            Spacer(minLength: 8)
            Text(value)
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

struct LicensesView: View {
    private let items: [(String, String)] = [
        ("SwiftUI · UIKit", "Apple Inc. — системные фреймворки iOS"),
        ("OpenMLS", "Rust, MIT License — реализация MLS (RFC 9420)"),
        ("NexusCrypto", "Собственная FFI-обёртка над OpenMLS"),
        ("PostgreSQL", "PostgreSQL License — база данных"),
        ("Caddy", "Apache License 2.0 — TLS и reverse proxy"),
        ("Go", "BSD 3-Clause — backend"),
        ("libsodium", "ISC License — криптографические примитивы")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("NEXUS использует открытые компоненты. Полные тексты лицензий поставляются вместе с исходным кодом.")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                    .lineSpacing(2)
                    .padding(.horizontal, 4)

                NXGroup {
                    ForEach(Array(items.enumerated()), id: \.offset) { pair in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(pair.element.0)
                                .font(NXFont.bodyMedium)
                                .foregroundStyle(NXColor.text)
                            Text(pair.element.1)
                                .font(.system(size: 12))
                                .foregroundStyle(NXColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)

                        if pair.offset < items.count - 1 {
                            NXDivider(leading: 16)
                        }
                    }
                }
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXScreenBackground())
        .navigationTitle("Лицензии")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PrivacyView: View {
    @EnvironmentObject private var session: AppSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                NXSection("Кто видит вашу активность") {
                    NXGroup {
                        NavigationLink {
                            PresencePrivacyView()
                        } label: {
                            NXRow(icon: "clock.badge.checkmark",
                                  title: "Последняя активность и статус «В сети»",
                                  subtitle: presenceSummary,
                                  showsChevron: true)
                        }
                        .buttonStyle(.plain)
                    }
                }

                block("Что видит сервер",
                      "Только шифротекст сообщений, username, публичные ключи устройств и время доставки. Содержимое переписки не покидает устройство в открытом виде.")
                block("Что хранится на устройстве",
                      "Ключи устройства и аккаунта — в Keychain. История — в зашифрованном кэше. Recovery key — в Keychain, только если вы вошли на этом устройстве.")
                block("Чего мы не собираем",
                      "Нет телефона, адресной книги, геолокации и рекламных идентификаторов. Нет сторонней аналитики.")
                block("Ваши права",
                      "Аккаунт можно удалить вместе со всеми сообщениями. Пока удаление доступно через поддержку — отдельный экран появится позже.")
                block("Контакты",
                      "По вопросам данных и аккаунта: support@zoomix-one.ru.")
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXScreenBackground())
        .navigationTitle("Конфиденциальность")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Сводка должна показывать серверную настройку, а не догадку.
            await session.refreshPresencePrivacy()
        }
    }

    private var presenceSummary: String {
        guard let settings = session.presencePrivacy else {
            return "Настройка на сервере"
        }
        var parts: [String] = []
        switch settings.privacy {
        case "all": parts.append("Видят все")
        case "contacts": parts.append("Видят контакты")
        case "nobody": parts.append("Не видят точное время")
        default: parts.append("Настройка на сервере")
        }
        if !settings.allow.isEmpty {
            parts.append("разрешено \(settings.allow.count)")
        }
        if !settings.never.isEmpty {
            parts.append("скрыто от \(settings.never.count)")
        }
        return parts.joined(separator: " · ")
    }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(NXColor.text)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(15)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }
}

// MARK: - Приватность присутствия

/// Один человек в списке исключений. Сервер хранит только account id,
/// поэтому имя и аватар подтягиваются отдельно и могут быть неизвестны.
struct PresencePerson: Identifiable, Hashable {
    let id: String
    let name: String
    let username: String
    let avatar: String?

    var subtitle: String { username.isEmpty ? "" : "@" + username }
}

/// «Последняя активность и статус „В сети“»: режим all / contacts / nobody
/// плюс списки allow и never. Экран не прячет ничего локально: он читает
/// GET /v1/privacy/presence и сохраняет PUT — решение принимает сервер и
/// применяет его и к REST, и к событиям сокета одинаково.
struct PresencePrivacyView: View {
    @EnvironmentObject private var session: AppSession

    @State private var privacy = "all"
    @State private var allow: [String] = []
    @State private var never: [String] = []
    @State private var loaded = false
    @State private var loading = true
    @State private var saving = false
    @State private var names: [String: PresencePerson] = [:]
    @State private var picker: PresenceExceptionKind?

    private enum PresenceExceptionKind: String, Identifiable {
        case allow
        case never

        var id: String { rawValue }
        var pickerTitle: String { self == .allow ? "Разрешить видеть" : "Скрыть от" }
        var listTitle: String { self == .allow ? "Разрешено" : "Скрыто" }
        var actionTitle: String { self == .allow ? "Разрешить" : "Скрыть" }
    }

    private var hasChanges: Bool {
        guard let original = session.presencePrivacy else { return false }
        return original.privacy != privacy
            || Set(original.allow) != Set(allow)
            || Set(original.never) != Set(never)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if loading && !loaded {
                    ProgressView()
                        .tint(NXColor.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 200)
                } else {
                    if !loaded {
                        NXErrorBanner(message: "Не удалось загрузить настройку с сервера. Показанные значения не сохранены — повторите загрузку.")
                        Button {
                            Task { await load() }
                        } label: {
                            Label("Повторить загрузку", systemImage: "arrow.clockwise")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(NXColor.accent)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 4)
                    }

                    modeSection
                    exceptionsSection(.allow)
                    exceptionsSection(.never)
                    footer
                }
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 28)
        }
        .scrollIndicators(.hidden)
        .background(NXScreenBackground())
        .navigationTitle("Активность и статус")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await save() }
                } label: {
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Сохранить").fontWeight(.semibold)
                    }
                }
                .disabled(!loaded || saving || !hasChanges)
                .foregroundStyle(hasChanges ? NXColor.accent : NXColor.textTertiary)
            }
        }
        .task { await load() }
        .sheet(item: $picker) { kind in
            PresenceExceptionPicker(title: kind.pickerTitle,
                                    listTitle: kind.listTitle,
                                    actionTitle: kind.actionTitle,
                                    excluded: Set(allow).union(never)) { person in
                add(person, to: kind)
            }
        }
    }

    // MARK: Режим

    private var modeSection: some View {
        NXSection("Кто видит точное время визита",
                  subtitle: "Сервер сам применяет это правило к каждому собеседнику — клиент не может показать статус в обход настройки.") {
            NXGroup {
                modeRow("all", "Все",
                        "Точное время визита и статус «в сети» видят все, кроме людей из списка «Скрыто».")
                NXDivider(leading: 16)
                modeRow("contacts", "Контакты",
                        "Точное время видят только люди из ваших контактов. Остальные видят огрублённое время, а статус не показывается.")
                NXDivider(leading: 16)
                modeRow("nobody", "Никто",
                        "Точное время визита не видит никто. Статус «в сети»/«офлайн» при этом остаётся видимым, время — огрублённое.")
            }
        }
    }

    private func modeRow(_ value: String, _ title: String, _ detail: String) -> some View {
        let selected = privacy == value
        return Button {
            privacy = value
            Haptics.tap()
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(selected ? NXColor.accent : NXColor.textTertiary)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(NXFont.bodyMedium)
                        .foregroundStyle(NXColor.text)
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(NXColor.textSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title): \(detail)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: Списки исключений

    private func exceptionsSection(_ kind: PresenceExceptionKind) -> some View {
        let ids = kind == .allow ? allow : never
        let subtitle = kind == .allow
            ? "Эти люди видят точное время при любом режиме выше."
            : "Эти люди не видят ни статус, ни точное время, даже если режим — «Все»."

        return NXSection(kind.listTitle, subtitle: subtitle) {
            NXGroup {
                if ids.isEmpty {
                    Text(kind == .allow ? "Список пуст: действует только режим выше."
                                        : "Список пуст: скрытых людей нет.")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    NXDivider(leading: 16)
                } else {
                    ForEach(Array(ids.enumerated()), id: \.element) { pair in
                        exceptionRow(pair.element, kind: kind)
                        NXDivider(leading: 60)
                    }
                }

                Button {
                    picker = kind
                } label: {
                    NXRow(icon: "person.badge.plus",
                          title: kind == .allow ? "Разрешить человеку" : "Скрыть от человека",
                          subtitle: "Выбрать из контактов или найти по username")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func exceptionRow(_ id: String, kind: PresenceExceptionKind) -> some View {
        let person = names[id]
        let title = person?.name ?? "Аккаунт \(String(id.prefix(8)))…"
        let subtitle = person?.subtitle.isEmpty == false
            ? (person?.subtitle ?? "")
            : "ID: \(id)"

        return HStack(spacing: 12) {
            AvatarView(name: title, size: 32, url: person?.avatar)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(NXFont.body)
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
                Text(subtitle)
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Button {
                remove(id, from: kind)
            } label: {
                Image(systemName: "xmark.circle")
                    .font(.system(size: 19))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Убрать из списка «\(kind.listTitle)»")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Настройка хранится на сервере: её одинаково применяют GET /v1/users/{id}/presence и события сокета присутствия. Спрятать статус только на своём устройстве нельзя — собеседник получает ответ сервера.")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            Text("Изменения вступают в силу после «Сохранить». Отмена правок возвращает серверные значения.")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }

    // MARK: Данные

    private func load() async {
        loading = true
        let fresh = await session.refreshPresencePrivacy()
        if let settings = session.presencePrivacy {
            privacy = settings.privacy
            allow = settings.allow
            never = settings.never
            await resolveNames()
        }
        // Сохранение разрешаем только по серверным данным: иначе кнопка
        // записала бы выдуманные значения после неудачной загрузки.
        loaded = fresh
        loading = false
    }

    private func resolveNames() async {
        let missing = Array(Set(allow).union(never)).filter { names[$0] == nil }
        guard !missing.isEmpty else { return }
        let users = await session.userNames(ids: missing)
        for (id, user) in users {
            names[id] = PresencePerson(
                id: id,
                name: user.displayName.isEmpty ? user.username : user.displayName,
                username: user.username,
                avatar: user.avatarURL
            )
        }
    }

    private func add(_ person: PresencePerson, to kind: PresenceExceptionKind) {
        // Один человек не может быть в allow и never одновременно: сервер
        // отвергает такую настройку, поэтому переносим, а не дублируем.
        allow.removeAll { $0 == person.id }
        never.removeAll { $0 == person.id }
        switch kind {
        case .allow: allow.append(person.id)
        case .never: never.append(person.id)
        }
        names[person.id] = person
        Haptics.tap()
    }

    private func remove(_ id: String, from kind: PresenceExceptionKind) {
        switch kind {
        case .allow: allow.removeAll { $0 == id }
        case .never: never.removeAll { $0 == id }
        }
        Haptics.tap()
    }

    private func save() async {
        guard !saving, hasChanges else { return }
        saving = true
        let ok = await session.updatePresencePrivacy(privacy: privacy,
                                                     allow: allow.sorted(),
                                                     never: never.sorted())
        saving = false
        guard ok else { return }
        // Сервер вернул записанное целиком: берём его значения, а не свои,
        // чтобы экран не разошёлся с тем, что реально действует.
        if let settings = session.presencePrivacy {
            privacy = settings.privacy
            allow = settings.allow
            never = settings.never
        }
        await resolveNames()
    }
}

/// Выбор человека для списка исключений. Контакты строятся из диалогов, а
/// поиск идёт через /v1/users/search — отдельной адресной книги в NEXUS нет.
struct PresenceExceptionPicker: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    let title: String
    let listTitle: String
    let actionTitle: String
    let excluded: Set<String>
    let onSelect: (PresencePerson) -> Void

    @State private var query = ""
    @State private var results: [PresencePerson] = []
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?

    private var contacts: [PresencePerson] {
        var seen = Set<String>()
        var list: [PresencePerson] = []
        for chat in session.chats {
            guard !chat.official,
                  let id = chat.peerId,
                  id != session.userId,
                  !seen.contains(id),
                  let model = session.chatModels[chat.id] else { continue }
            seen.insert(id)
            list.append(PresencePerson(id: id,
                                       name: chat.title,
                                       username: chat.peerUsername ?? "",
                                       avatar: model.peer?.avatarURL))
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var visible: [PresencePerson] {
        var hidden = excluded
        if let myID = session.userId { hidden.insert(myID) }

        var list = contacts
        for person in results where !list.contains(where: { $0.id == person.id }) {
            list.append(person)
        }
        list = list.filter { !hidden.contains($0.id) }

        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return list }
        return list.filter {
            $0.name.localizedCaseInsensitiveContains(needle)
                || $0.username.localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                NXSearchField(text: $query, placeholder: "Имя или @username")
                    .padding(.horizontal, NXMetric.screenPadding)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                content
            }
            .background(NXColor.bg)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .onChange(of: query) { _, value in
                search(value)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if searching && visible.isEmpty {
            VStack(spacing: 10) {
                ProgressView().tint(NXColor.accent)
                Text("Ищем в NEXUS…")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
            Spacer(minLength: 0)
        } else if visible.isEmpty {
            NXEmptyState(icon: query.isEmpty ? "person.2" : "magnifyingglass",
                         title: query.isEmpty ? "Некого добавить" : "Никого не нашли",
                         message: query.isEmpty
                         ? "Все люди из ваших диалогов уже в списке. Найти другого можно по username."
                         : "Проверьте username: он состоит из латиницы, цифр и _.")
                .padding(.bottom, 40)
        } else {
            List {
                Section {
                    ForEach(visible) { person in
                        Button {
                            onSelect(person)
                            Haptics.tap()
                            dismiss()
                        } label: {
                            row(person)
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
                        .listRowBackground(NXColor.card)
                        .listRowSeparatorTint(NXColor.hairline)
                    }
                } header: {
                    Text(listTitle)
                        .font(NXFont.sectionTitle)
                        .foregroundStyle(NXColor.textTertiary)
                        .textCase(nil)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func row(_ person: PresencePerson) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: person.name, size: 40, url: person.avatar)
            VStack(alignment: .leading, spacing: 2) {
                Text(person.name)
                    .font(NXFont.chatName)
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)
                if !person.username.isEmpty {
                    Text("@\(person.username)")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text(actionTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(NXColor.accent)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    /// Поиск по username с паузой: каждый символ не должен быть запросом.
    private func search(_ value: String) {
        searchTask?.cancel()
        results = []
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else {
            searching = false
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self.searching = true
            let found = await session.searchUsers(trimmed)
            guard !Task.isCancelled else { return }
            self.results = found.map {
                PresencePerson(id: $0.id,
                               name: $0.displayName.isEmpty ? $0.username : $0.displayName,
                               username: $0.username,
                               avatar: $0.avatarURL)
            }
            self.searching = false
        }
    }
}

struct EncryptionInfoView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    NXIconTile(systemName: "lock.shield.fill", size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Сквозное шифрование включено")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(NXColor.text)
                        Text("MLS (RFC 9420), OpenMLS 0.9")
                            .font(.system(size: 12))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                }
                .padding(15)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                fact("Ключи", "Приватные ключи создаются на устройстве и хранятся в Keychain с защитой ThisDeviceOnly. Они не экспортируются.")
                fact("Группы", "Каждый диалог — отдельная MLS-группа. При добавлении устройства выдаётся Welcome, при отзыве — Commit.")
                fact("Сервер", "Хранит и пересылает только шифротекст. Не участвует в обмене ключами.")
                fact("Метаданные", "Сервер знает, кто и когда отправил сообщение, но не его содержимое.")
                fact("Ограничение", "Если устройство потеряно, а recovery key не сохранён, расшифровать старые сообщения невозможно.")
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXScreenBackground())
        .navigationTitle("Шифрование")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fact(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NXColor.text)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(15)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }
}
