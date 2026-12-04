//
//  Settings.swift
//  NEXUS
//
//  Настройки — это хаб, а не свалка строк: аккаунт, оформление, уведомления,
//  безопасность, поддержка, приложение и данные. Каждый переход ведёт на
//  экран с реальными данными; неработающие вещи честно помечены.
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
    @State private var showSignOutConfirm = false
    @State private var cacheSize: Int64 = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: NXMetric.sectionGap) {
                    header
                    profileCard
                    accountSection
                    appearanceSection
                    notificationsSection
                    securitySection
                    supportSection
                    aboutSection
                    dataSection
                    signOut
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 8)
                .padding(.bottom, 120)
            }
            .scrollIndicators(.hidden)
            .background(NXScreenBackground())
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
                await session.refreshEmailStatus()
            }
        }
    }

    private var header: some View {
        HStack {
            Text("Настройки")
                .font(NXFont.largeTitle)
                .tracking(-0.4)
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
            HStack(spacing: 13) {
                AvatarView(name: session.myName, size: 56)

                VStack(alignment: .leading, spacing: 2) {
                    Text(session.myName)
                        .font(.system(size: 17, weight: .semibold))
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
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .padding(14)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                    .stroke(NXColor.hairline, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: Аккаунт

    private var accountSection: some View {
        NXSection("Аккаунт") {
            NXGroup {
                NavigationLink {
                    ProfileView()
                } label: {
                    NXRow(icon: "person.crop.circle", title: "Профиль",
                          subtitle: "Имя и описание", showsChevron: true)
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

                NXDivider(leading: 60)

                NavigationLink {
                    RestrictionsView()
                } label: {
                    NXRow(icon: "shield.lefthalf.filled", title: "Ограничения",
                          subtitle: session.restrictionsSummary, showsChevron: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Внешний вид

    private var appearanceSection: some View {
        NXSection("Внешний вид") {
            NXGroup {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Тема")
                        .font(NXFont.captionMedium)
                        .foregroundStyle(NXColor.textSecondary)

                    HStack(spacing: 6) {
                        themeButton("Светлая", value: "light", icon: "sun.max")
                        themeButton("Тёмная", value: "dark", icon: "moon")
                        themeButton("Система", value: "system", icon: "circle.lefthalf.filled")
                    }

                    Text("Акцент")
                        .font(NXFont.captionMedium)
                        .foregroundStyle(NXColor.textSecondary)
                        .padding(.top, 2)

                    HStack(spacing: 12) {
                        ForEach(NXAccent.allCases) { accent in
                            Button {
                                NXSettings.accent = accent
                                NXAppearance.shared.bump()
                                Haptics.tap()
                            } label: {
                                Circle()
                                    .fill(Color(hex: accent.solid))
                                    .frame(width: 28, height: 28)
                                    .overlay {
                                        if NXSettings.accent == accent {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 11, weight: .bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    .overlay {
                                        Circle()
                                            .stroke(NXColor.text.opacity(NXSettings.accent == accent ? 0.22 : 0),
                                                    lineWidth: 2)
                                            .padding(-3)
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(accent.title)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack {
                        Text("Размер текста")
                            .font(NXFont.captionMedium)
                            .foregroundStyle(NXColor.textSecondary)
                        Spacer()
                        Text(textScaleTitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(NXColor.textTertiary)
                    }
                    .padding(.top, 2)

                    HStack(spacing: 6) {
                        scaleButton("Меньше", value: 0.9)
                        scaleButton("Стандарт", value: 1.0)
                        scaleButton("Больше", value: 1.15)
                    }
                }
                .padding(16)

                NXDivider(leading: 16)

                Button {
                    showDefaultBackground = true
                } label: {
                    NXRow(icon: "photo.on.rectangle.angled",
                          title: "Фон чатов",
                          subtitle: defaultBackgroundTitle,
                          showsChevron: true)
                }
                .buttonStyle(.plain)

                NXDivider(leading: 60)

                Toggle(isOn: $animations) {
                    NXRow(icon: "sparkles", title: "Анимации",
                          subtitle: "Плавные переходы")
                }
                .tint(NXColor.accent)
                .padding(.trailing, 14)
                .onChange(of: animations) { _, value in
                    NXSettings.animations = value
                    NXAppearance.shared.bump()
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
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .foregroundStyle(selected ? NXColor.text : NXColor.textSecondary)
            .background(
                selected ? NXColor.bg : NXColor.field,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(selected ? NXColor.separator : .clear, lineWidth: 1)
            }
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
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .foregroundStyle(selected ? NXColor.accent : NXColor.textSecondary)
                .background(
                    selected ? NXColor.accentSoft : NXColor.field,
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: Уведомления

    private var notificationsSection: some View {
        NXSection("Уведомления") {
            NXGroup {
                Toggle(isOn: $haptics) {
                    NXRow(icon: "hand.tap", title: "Звук и вибрация",
                          subtitle: "Отклик на действия")
                }
                .tint(NXColor.accent)
                .padding(.trailing, 14)
                .onChange(of: haptics) { _, value in
                    NXSettings.haptics = value
                }

                NXDivider(leading: 60)

                NXRow(icon: "bell.badge",
                      title: "Push-уведомления",
                      subtitle: "Ещё не подключены: APNs появится в следующей сборке",
                      tint: NXColor.textSecondary)
            }
        }
    }

    // MARK: Безопасность

    private var securitySection: some View {
        NXSection("Безопасность") {
            NXGroup {
                NavigationLink {
                    SecurityCenterView()
                } label: {
                    NXRow(icon: "lock.shield", title: "Центр безопасности",
                          subtitle: "Ключи, устройства, доступ", showsChevron: true)
                }
                .buttonStyle(.plain)

                NXDivider(leading: 60)

                NavigationLink {
                    DevicesView()
                } label: {
                    NXRow(icon: "iphone.gen3", title: "Устройства",
                          subtitle: "Активные входы", showsChevron: true)
                }
                .buttonStyle(.plain)

                NXDivider(leading: 60)

                Button {
                    Task { await session.presentStoredRecoveryKey() }
                } label: {
                    NXRow(icon: "key.horizontal", title: "Ключ восстановления",
                          subtitle: session.recoveryStatus, showsChevron: true)
                }
                .buttonStyle(.plain)

                NXDivider(leading: 60)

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

                NXDivider(leading: 60)

                NavigationLink {
                    EncryptionInfoView()
                } label: {
                    NXRow(icon: "lock.square.stack", title: "Сквозное шифрование",
                          subtitle: "MLS, ключи только на устройстве", showsChevron: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Поддержка

    private var supportSection: some View {
        NXSection("Поддержка") {
            NXGroup {
                NavigationLink {
                    SupportCenterView()
                } label: {
                    NXRow(icon: "lifepreserver", title: "Центр поддержки",
                          subtitle: "Обращения, апелляции, справка", showsChevron: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: О приложении

    private var aboutSection: some View {
        NXSection("О приложении") {
            NXGroup {
                NavigationLink {
                    AboutView()
                } label: {
                    NXRow(icon: "info.circle", title: "О NEXUS",
                          subtitle: "Версия \(BuildStamp.version)",
                          showsChevron: true)
                }
                .buttonStyle(.plain)

                NXDivider(leading: 60)

                NavigationLink {
                    LicensesView()
                } label: {
                    NXRow(icon: "doc.text", title: "Лицензии", showsChevron: true)
                }
                .buttonStyle(.plain)

                NXDivider(leading: 60)

                NavigationLink {
                    PrivacyView()
                } label: {
                    NXRow(icon: "hand.raised", title: "Конфиденциальность", showsChevron: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Данные

    private var dataSection: some View {
        NXSection("Данные") {
            NXGroup {
                NXRow(icon: "internaldrive", title: "Локальные данные",
                      subtitle: "История и фоны на этом iPhone") {
                    Text(byteString(cacheSize))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(NXColor.textSecondary)
                }

                NXDivider(leading: 60)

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

    private func byteString(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private var signOut: some View {
        Button {
            showSignOutConfirm = true
        } label: {
            Text("Выйти из аккаунта")
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(NXColor.danger)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(NXColor.hairline, lineWidth: 1)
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
                                            .stroke(selected == preset.id ? NXColor.accent : NXColor.hairline,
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
            .scrollIndicators(.hidden)
            .background(NXScreenBackground())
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
