//
//  Settings.swift
//  NEXUS
//
//  Настройки: оформление, уведомления, безопасность, данные, о приложении.
//  Только реальные переключатели: push-уведомлений в сборке ещё нет, поэтому
//  вместо фальшивого тумблера стоит честная пометка.
//

import SwiftUI
import UIKit

struct SettingsTab: View {
    @EnvironmentObject private var session: AppSession
    @ObservedObject private var appearance = NXAppearance.shared
    @ObservedObject private var backgrounds = ChatBackgroundStore.shared

    @AppStorage("animations") private var animations = true
    @AppStorage("haptics") private var haptics = true

    @State private var showDefaultBackground = false
    @State private var showClearConfirm = false
    @State private var showRotateConfirm = false
    @State private var cacheSize: Int64 = 0
    @State private var showSignOutConfirm = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: NXMetric.sectionGap) {
                    header
                    profileCard
                    appearanceSection
                    notificationsSection
                    securitySection
                    dataSection
                    aboutSection
                    signOut
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 10)
                .padding(.bottom, 120)
            }
            .scrollIndicators(.hidden)
            .background(NXColor.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showDefaultBackground) {
                DefaultBackgroundSheet()
            }
            .confirmationDialog("Очистить локальные данные?",
                                isPresented: $showClearConfirm,
                                titleVisibility: .visible) {
                Button("Очистить кэш", role: .destructive) {
                    session.clearLocalData()
                    cacheSize = session.cacheBytes
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("История сообщений и фоны будут удалены с устройства. На сервере ничего не изменится, переписка загрузится снова.")
            }
            .confirmationDialog("Выйти из аккаунта?",
                                isPresented: $showSignOutConfirm,
                                titleVisibility: .visible) {
                Button("Выйти", role: .destructive) {
                    Task { await session.signOut() }
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Ключи устройства останутся в Keychain: войти снова можно будет по recovery key.")
            }
            .confirmationDialog("Перевыпустить ключ восстановления?",
                                isPresented: $showRotateConfirm,
                                titleVisibility: .visible) {
                Button("Перевыпустить", role: .destructive) {
                    Task { await session.rotateRecoveryKeyFromSettings() }
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Будет создан новый ключ, старый сразу перестанет открывать аккаунт. Новый ключ нужно будет сохранить заново.")
            }
            .onAppear {
                cacheSize = session.cacheBytes
            }
            .task {
                await session.refreshRecoveryStatus()
                await session.refreshRestrictions()
            }
        }
    }

    private var header: some View {
        HStack {
            Text("Настройки")
                .font(NXFont.largeTitle)
                .foregroundStyle(NXColor.text)
            Spacer()
        }
        .padding(.horizontal, 2)
    }

    // MARK: Профиль

    private var profileCard: some View {
        NavigationLink {
            ProfileView()
        } label: {
            HStack(spacing: 14) {
                AvatarView(name: session.myName, size: 62)

                VStack(alignment: .leading, spacing: 3) {
                    Text(session.myName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    Text("@\(session.me?.username ?? "")")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                    Text((session.me?.bio?.isEmpty == false) ? (session.me?.bio ?? "") : "Профиль и безопасность")
                        .font(.system(size: 11.5))
                        .foregroundStyle(NXColor.textTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .padding(15)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                    .stroke(NXColor.separator, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: Внешний вид

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: "Внешний вид")

            NXCard(padding: 14) {
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Тема")
                            .font(NXFont.captionMedium)
                            .foregroundStyle(NXColor.textSecondary)

                        HStack(spacing: 8) {
                            themeButton("Светлая", value: "light", icon: "sun.max.fill")
                            themeButton("Тёмная", value: "dark", icon: "moon.fill")
                            themeButton("Система", value: "system", icon: "circle.lefthalf.filled")
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Акцент")
                            .font(NXFont.captionMedium)
                            .foregroundStyle(NXColor.textSecondary)

                        HStack(spacing: 12) {
                            ForEach(NXAccent.allCases) { accent in
                                Button {
                                    NXSettings.accent = accent
                                    NXAppearance.shared.bump()
                                    Haptics.tap()
                                } label: {
                                    Circle()
                                        .fill(Color(hex: accent.solid))
                                        .frame(width: 30, height: 30)
                                        .overlay {
                                            if NXSettings.accent == accent {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 12, weight: .bold))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                        .overlay {
                                            Circle()
                                                .stroke(NXSettings.accent == accent ? NXColor.text.opacity(0.25) : .clear,
                                                        lineWidth: 2)
                                                .padding(-3)
                                        }
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer(minLength: 0)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Размер текста")
                                .font(NXFont.captionMedium)
                                .foregroundStyle(NXColor.textSecondary)
                            Spacer()
                            Text(textScaleTitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(NXColor.textTertiary)
                        }

                        HStack(spacing: 8) {
                            scaleButton("Меньше", value: 0.9)
                            scaleButton("Стандарт", value: 1.0)
                            scaleButton("Больше", value: 1.15)
                        }
                    }

                    Toggle(isOn: $animations) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Анимации")
                                .font(NXFont.body)
                                .foregroundStyle(NXColor.text)
                            Text("Плавные переходы и пружины")
                                .font(.system(size: 11.5))
                                .foregroundStyle(NXColor.textSecondary)
                        }
                    }
                    .tint(NXColor.accent)
                    .onChange(of: animations) { _, value in
                        NXSettings.animations = value
                        NXAppearance.shared.bump()
                    }

                    Button {
                        showDefaultBackground = true
                    } label: {
                        HStack(spacing: 12) {
                            NXIconTile(systemName: "photo.on.rectangle.angled")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Фон чатов по умолчанию")
                                    .font(NXFont.body)
                                    .foregroundStyle(NXColor.text)
                                Text(defaultBackgroundTitle)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(NXColor.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(NXColor.textTertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var textScaleTitle: String {
        switch NXSettings.textScale {
        case ..<0.95: return "меньше"
        case 1.0..<1.05: return "стандарт"
        default: return "больше"
        }
    }

    private var defaultBackgroundTitle: String {
        NXChatBackgroundPreset.preset(id: NXSettings.defaultChatBackground)?.title ?? "NEXUS"
    }

    private func themeButton(_ title: String, value: String, icon: String) -> some View {
        let selected = NXSettings.appearance == value
        return Button {
            NXSettings.appearance = value
            NXAppearance.shared.bump()
            Haptics.tap()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .foregroundStyle(selected ? .white : NXColor.textSecondary)
            .background(
                selected ? AnyShapeStyle(NXColor.accentGradient) : AnyShapeStyle(NXColor.field),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private func scaleButton(_ title: String, value: Double) -> some View {
        let selected = abs(NXSettings.textScale - value) < 0.01
        return Button {
            NXSettings.textScale = value
            NXAppearance.shared.bump()
            Haptics.tap()
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .foregroundStyle(selected ? NXColor.accent : NXColor.textSecondary)
                .background(
                    selected ? NXColor.accentSoft : NXColor.field,
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: Уведомления

    private var notificationsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: "Уведомления")

            NXCard(padding: 0) {
                VStack(spacing: 0) {
                    Toggle(isOn: $haptics) {
                        NXRow(icon: "hand.tap", title: "Звук и вибрация",
                              subtitle: "Отклик на действия")
                    }
                    .tint(NXColor.accent)
                    .padding(.trailing, 16)
                    .onChange(of: haptics) { _, value in
                        NXSettings.haptics = value
                    }

                    NXDivider(leading: 62)

                    NXRow(icon: "bell.badge",
                          title: "Push-уведомления",
                          subtitle: "Ещё не подключены: APNs появится в следующей сборке",
                          tint: NXColor.textSecondary)
                }
            }
        }
    }

    // MARK: Безопасность

    private var securitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: "Конфиденциальность и безопасность")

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
                        showRotateConfirm = true
                    } label: {
                        NXRow(icon: "arrow.triangle.2.circlepath",
                              title: "Перевыпустить ключ",
                              subtitle: "Старый ключ перестанет работать",
                              showsChevron: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(session.isWorking)

                    NXDivider(leading: 62)

                    NavigationLink {
                        EmailSettingsView()
                    } label: {
                        NXRow(icon: "envelope", title: "Email",
                              subtitle: session.emailSummary, showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NXDivider(leading: 62)

                    NavigationLink {
                        RestrictionsView()
                    } label: {
                        NXRow(icon: "shield.lefthalf.filled",
                              title: "Ограничения",
                              subtitle: session.restrictionsSummary,
                              showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NXDivider(leading: 62)

                    NavigationLink {
                        DevicesView()
                    } label: {
                        NXRow(icon: "iphone.gen3", title: "Устройства и сессии",
                              subtitle: "Отозвать чужой вход", showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NXDivider(leading: 62)

                    NavigationLink {
                        EncryptionInfoView()
                    } label: {
                        NXRow(icon: "lock.shield", title: "Сквозное шифрование",
                              subtitle: "MLS, ключи только на устройстве", showsChevron: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Данные

    private var dataSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: "Данные и хранилище")

            NXCard(padding: 0) {
                VStack(spacing: 0) {
                    NXRow(icon: "internaldrive", title: "Локальные данные",
                          subtitle: "История и фоны на этом iPhone") {
                        Text(byteString(cacheSize))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(NXColor.textSecondary)
                    }

                    NXDivider(leading: 62)

                    Button {
                        showClearConfirm = true
                    } label: {
                        NXRow(icon: "trash", title: "Очистить кэш",
                              subtitle: "Освободить место, не трогая аккаунт",
                              tint: NXColor.danger, destructive: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func byteString(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: О приложении

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: "О приложении")

            NXCard(padding: 0) {
                VStack(spacing: 0) {
                    NavigationLink {
                        AboutView()
                    } label: {
                        NXRow(icon: "info.circle", title: "О NEXUS",
                              subtitle: "Версия \(BuildStamp.version)",
                              showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NXDivider(leading: 62)

                    NavigationLink {
                        LicensesView()
                    } label: {
                        NXRow(icon: "doc.text", title: "Лицензии", showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NXDivider(leading: 62)

                    NavigationLink {
                        PrivacyView()
                    } label: {
                        NXRow(icon: "hand.raised", title: "Политика конфиденциальности", showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NXDivider(leading: 62)

                    Link(destination: URL(string: "https://github.com/izesf77-ship-it/nexus/issues")!) {
                        NXRow(icon: "lifepreserver", title: "Поддержка",
                              subtitle: "Сообщить о проблеме на GitHub", showsChevron: true)
                    }
                }
            }
        }
    }

    private var signOut: some View {
        Button {
            showSignOutConfirm = true
        } label: {
            Text("Выйти из аккаунта")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(NXColor.danger)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                        .stroke(NXColor.separator, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Фон по умолчанию

struct DefaultBackgroundSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ChatBackgroundStore.shared
    @State private var selected = NXSettings.defaultChatBackground

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Этот фон увидят все диалоги, для которых не выбран отдельный.")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .lineSpacing(2)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 12) {
                        ForEach(NXChatBackgroundPreset.all) { preset in
                            Button {
                                selected = preset.id
                                Haptics.tap()
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack {
                                        LinearGradient(colors: preset.light.map { Color(hex: $0) },
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                                        NXPatternView(pattern: preset.pattern,
                                                      tint: Color(hex: 0x4F46E5).opacity(0.16),
                                                      size: CGSize(width: 96, height: 96))
                                    }
                                    .frame(height: 68)
                                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .stroke(selected == preset.id ? NXColor.accent : NXColor.separator,
                                                    lineWidth: selected == preset.id ? 2 : 1)
                                    }
                                    Text(preset.title)
                                        .font(.system(size: 11, weight: selected == preset.id ? .semibold : .regular))
                                        .foregroundStyle(selected == preset.id ? NXColor.accent : NXColor.textSecondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(NXMetric.screenPadding)
            }
            .background(NXColor.bg.ignoresSafeArea())
            .navigationTitle("Фон по умолчанию")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        NXSettings.defaultChatBackground = selected
                        NXAppearance.shared.bump()
                        Haptics.success()
                        dismiss()
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                }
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

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if isLoading {
                    ProgressView().tint(NXColor.accent).padding(.top, 50)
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
                }
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXColor.bg.ignoresSafeArea())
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
        HStack(spacing: 13) {
            Image(systemName: device.platform == "ios" ? "iphone" : "desktopcomputer")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(device.isRevoked ? NXColor.textTertiary : NXColor.accent)
                .frame(width: 42, height: 42)
                .background((device.isRevoked ? NXColor.field : NXColor.accentSoft),
                            in: RoundedRectangle(cornerRadius: 13, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(NXFont.bodyMedium)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)

                    if device.isRevoked {
                        tag("отозвано", color: NXColor.danger)
                    } else if device.trusted == true {
                        tag("доверенное", color: NXColor.online)
                    }
                }

                Text(String(device.id.prefix(12)) + "…")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(NXColor.textTertiary)
            }

            Spacer(minLength: 6)

            if !device.isRevoked {
                Button {
                    pendingRevoke = device
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(.system(size: 19))
                        .foregroundStyle(NXColor.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(13)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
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
                .padding(.top, 12)

                NXCard(padding: 0) {
                    VStack(spacing: 0) {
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
                    .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
                }
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXColor.bg.ignoresSafeArea())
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
        .padding(.vertical, 12)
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

                ForEach(items, id: \.0) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.0)
                            .font(NXFont.bodyMedium)
                            .foregroundStyle(NXColor.text)
                        Text(item.1)
                            .font(.system(size: 12))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(NXColor.separator, lineWidth: 1)
                    }
                }
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXColor.bg.ignoresSafeArea())
        .navigationTitle("Лицензии")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PrivacyView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                block("Что видит сервер",
                      "Только шифротекст сообщений, username, публичные ключи устройств и время доставки. Содержимое переписки не покидает устройство в открытом виде.")
                block("Что хранится на устройстве",
                      "Ключи устройства и аккаунта — в Keychain. История — в зашифрованном кэше. Recovery key — в Keychain, только если вы вошли на этом устройстве.")
                block("Чего мы не собираем",
                      "Нет email, телефона, адресной книги, геолокации и рекламных идентификаторов. Нет сторонней аналитики.")
                block("Ваши права",
                      "Аккаунт можно удалить вместе со всеми сообщениями. Пока удаление доступно через поддержку — отдельный экран появится позже.")
                block("Контакты",
                      "По вопросам данных: GitHub-issues проекта NEXUS.")
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(NXColor.bg.ignoresSafeArea())
        .navigationTitle("Конфиденциальность")
        .navigationBarTitleDisplayMode(.inline)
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }
}

struct EncryptionInfoView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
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
                .padding(14)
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
        .background(NXColor.bg.ignoresSafeArea())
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }
}
