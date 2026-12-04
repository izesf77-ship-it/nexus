//
//  Onboarding.swift
//  NEXUS
//
//  Вход в продукт: приветствие, регистрация с подтверждением email, вход по
//  recovery key. Пароля нет: владение почтой доказывает код, владение
//  аккаунтом — ключ.
//

import SwiftUI
import UIKit

struct OnboardingView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Step {
        case welcome, register, otp, login
    }

    @State private var step: Step = .welcome
    @State private var username = ""
    @State private var email = ""
    @State private var otp = ""
    @State private var recoveryKey = ""
    @State private var resendDeadline: Date?
    @FocusState private var focus: Field?

    private enum Field {
        case username, email, key
    }

    private var cleanUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var usernameIsValid: Bool {
        cleanUsername.range(of: "^[a-z][a-z0-9_]{4,31}$", options: .regularExpression) != nil
    }

    private var cleanEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Проверка на клиенте — только чтобы не отправлять заведомо пустое.
    /// Настоящее решение принимает сервер: правила домена сложнее регулярки.
    private var emailIsValid: Bool {
        guard let at = cleanEmail.lastIndex(of: "@"), at != cleanEmail.startIndex else { return false }
        let domain = cleanEmail[cleanEmail.index(after: at)...]
        return !domain.isEmpty && domain.contains(".") && !domain.hasSuffix(".")
            && !cleanEmail.contains(" ") && cleanEmail.count <= 254
    }

    private var canRegister: Bool {
        usernameIsValid && emailIsValid
    }

    private var parsedKey: RecoveryKey? {
        RecoveryKey.parse(recoveryKey)
    }

    private var canSignIn: Bool {
        usernameIsValid && parsedKey != nil
    }

    var body: some View {
        ZStack {
            background

            ScrollView {
                VStack(spacing: 0) {
                    switch step {
                    case .welcome:
                        welcome
                    case .register:
                        registerForm
                    case .otp:
                        otpForm
                    case .login:
                        loginForm
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 30)
                .padding(.bottom, 34)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.88), value: step)
        .onAppear(perform: restorePending)
        .onChange(of: step) { _, newValue in
            session.error = nil
            switch newValue {
            case .register: focus = .username
            case .otp: focus = nil
            default: focus = nil
            }
        }
        .onChange(of: session.pendingRegistration?.intentId) { _, id in
            guard id != nil else { return }
            restorePending()
        }
    }

    /// Приложение закрылось между «отправить код» и вводом. Возвращаемся на
    /// шаг кода, а не начинаем заново: сервер уже отправил письмо.
    private func restorePending() {
        guard let pending = session.pendingRegistration else { return }
        email = pending.email
        username = pending.username
        resendDeadline = pending.resendAvailableAt
        step = .otp
    }

    // MARK: Фон

    private var background: some View {
        ZStack {
            NXColor.bg.ignoresSafeArea()

            RadialGradient(colors: [NXColor.accent.opacity(0.16), .clear],
                           center: .topLeading, startRadius: 20, endRadius: 420)
                .ignoresSafeArea()

            RadialGradient(colors: [Color(hex: 0x22D3EE).opacity(0.08), .clear],
                           center: .bottomTrailing, startRadius: 10, endRadius: 380)
                .ignoresSafeArea()
        }
    }

    // MARK: Приветствие

    private var welcome: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 18)

            NexusMark(size: 84)
                .padding(.bottom, 22)

            Text("NEXUS")
                .font(.system(size: 36, weight: .bold))
                .tracking(2)
                .foregroundStyle(NXColor.text)

            Text("Приватный мессенджер.\nСервер видит только шифротекст.")
                .font(.system(size: 15.5))
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .padding(.top, 10)

            NXGroup {
                feature(icon: "lock.shield.fill", title: "Сквозное шифрование",
                        text: "MLS, ключи создаются на устройстве")
                NXDivider(leading: 56)
                feature(icon: "envelope.badge", title: "Email вместо пароля",
                        text: "Код подтверждает адрес, пароль не нужен")
                NXDivider(leading: 56)
                feature(icon: "bolt.horizontal.circle.fill", title: "Быстро и офлайн",
                        text: "История читается без сети")
            }
            .padding(.top, 26)

            Spacer(minLength: 26)

            VStack(spacing: 10) {
                Button("Создать аккаунт") {
                    step = .register
                }
                .buttonStyle(NXPrimaryButtonStyle())

                Button("У меня есть recovery key") {
                    step = .login
                }
                .buttonStyle(NXSecondaryButtonStyle())
            }

            Text("Продолжая, вы соглашаетесь с правилами сервиса и политикой конфиденциальности.")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .padding(.top, 16)
        }
    }

    private func feature(icon: String, title: String, text: String) -> some View {
        HStack(spacing: 12) {
            NXIconTile(systemName: icon, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(NXFont.captionMedium)
                    .foregroundStyle(NXColor.text)
                Text(text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(NXColor.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 62)
    }

    // MARK: Регистрация

    private var registerForm: some View {
        VStack(alignment: .leading, spacing: 0) {
            backButton

            stepChip("Шаг 1 из 2")
                .padding(.top, 20)

            Text("Создайте аккаунт")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(NXColor.text)
                .padding(.top, 12)

            Text("Username увидят собеседники. Email нужен только для подтверждения и восстановления — его не показывает поиск.")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(3)
                .padding(.top, 7)

            VStack(spacing: 14) {
                inputField("Username",
                           placeholder: "anna",
                           text: $username,
                           field: .username,
                           keyboard: .asciiCapable,
                           contentType: .username,
                           submit: .next) {
                    focus = .email
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(usernameHint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(username.isEmpty ? NXColor.textTertiary
                                         : (usernameIsValid ? NXColor.online : NXColor.danger))
                        .padding(.horizontal, 4)
                }

                inputField("Email",
                           placeholder: "you@example.com",
                           text: $email,
                           field: .email,
                           keyboard: .emailAddress,
                           contentType: .emailAddress,
                           submit: .continue) {
                    if canRegister {
                        Task { await session.startRegistration(email: cleanEmail, username: cleanUsername) }
                    }
                }

                Text("Адрес виден только вам. Собеседники знают username.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(NXColor.textTertiary)
                    .padding(.horizontal, 4)
            }
            .padding(.top, 22)

            if let error = session.error {
                NXErrorBanner(message: error)
                    .padding(.top, 14)
            }

            Button {
                Task { await session.startRegistration(email: cleanEmail, username: cleanUsername) }
            } label: {
                ZStack {
                    if session.isWorking {
                        ProgressView().tint(.white)
                    } else {
                        Text("Получить код")
                    }
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(enabled: canRegister))
            .disabled(!canRegister || session.isWorking)
            .padding(.top, 22)

            Text("Мы отправим шесть цифр на этот адрес. После подтверждения NEXUS создаст ключ шифрования и покажет recovery key.")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)
                .lineSpacing(2)
                .padding(.top, 14)
        }
    }

    private var usernameHint: String {
        if username.isEmpty { return "Латиница, цифры и _, от 5 символов" }
        return usernameIsValid ? "Формат подходит — свободен ли он, сервер скажет при создании" : "Только латиница в нижнем регистре, цифры и _"
    }

    // MARK: Код из письма

    private var otpForm: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                session.cancelRegistration()
                step = .register
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Изменить email")
                        .font(.system(size: 14, weight: .medium))
                }
                .foregroundStyle(NXColor.textSecondary)
            }
            .buttonStyle(.plain)
            .disabled(session.isWorking)

            stepChip("Шаг 2 из 2")
                .padding(.top, 20)

            Image(systemName: "envelope.badge")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(NXColor.accent)
                .frame(width: 62, height: 62)
                .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.top, 20)

            Text("Проверьте почту")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(NXColor.text)
                .padding(.top, 16)

            Text("Мы отправили код на \(session.pendingRegistration?.emailMasked ?? "ваш адрес"). Он действует 15 минут.")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(3)
                .padding(.top, 7)

            NXCodeField(code: $otp)
                .padding(.top, 24)

            if let error = session.error {
                NXErrorBanner(message: error)
                    .padding(.top, 14)
            }

            Button {
                Task { await session.verifyRegistration(code: otp) }
            } label: {
                ZStack {
                    if session.isWorking {
                        ProgressView().tint(.white)
                    } else {
                        Text("Подтвердить")
                    }
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(enabled: otp.count == 6))
            .disabled(otp.count != 6 || session.isWorking)
            .padding(.top, 22)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = resendRemaining(at: context.date)
                Button {
                    otp = ""
                    Task {
                        await session.resendRegistrationCode()
                        if let pending = session.pendingRegistration {
                            resendDeadline = pending.resendAvailableAt
                        }
                    }
                } label: {
                    Text(remaining > 0
                         ? "Отправить снова через \(remaining) с"
                         : "Отправить код снова")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(remaining > 0 ? NXColor.textTertiary : NXColor.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }
                .buttonStyle(.plain)
                .disabled(remaining > 0 || session.isWorking)
            }
            .padding(.top, 6)

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 13))
                    .foregroundStyle(NXColor.textTertiary)
                Text("Код не приходит? Проверьте папку «Спам». Адрес можно изменить — аккаунт ещё не создан.")
                    .font(.system(size: 12))
                    .foregroundStyle(NXColor.textTertiary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 14)
        }
    }

    private func resendRemaining(at date: Date) -> Int {
        guard let deadline = resendDeadline else { return 0 }
        return max(0, Int(deadline.timeIntervalSince(date).rounded(.up)))
    }

    // MARK: Вход

    private var loginForm: some View {
        VStack(alignment: .leading, spacing: 0) {
            backButton

            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(NXColor.accent)
                .frame(width: 62, height: 62)
                .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.top, 20)

            Text("С возвращением")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(NXColor.text)
                .padding(.top, 16)

            Text("Введите username и recovery key, который вы сохранили при регистрации. Ключ расшифрует копию ключа аккаунта на этом устройстве.")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(3)
                .padding(.top, 7)

            VStack(spacing: 14) {
                inputField("Username",
                           placeholder: "anna",
                           text: $username,
                           field: .username,
                           keyboard: .asciiCapable,
                           contentType: .username,
                           submit: .next) {
                    focus = .key
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Recovery key")
                            .font(NXFont.captionMedium)
                            .foregroundStyle(NXColor.textSecondary)
                        Spacer()
                        Button {
                            if let value = UIPasteboard.general.string {
                                recoveryKey = value
                                Haptics.tap()
                            }
                        } label: {
                            Text("Вставить")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(NXColor.accent)
                        }
                        .buttonStyle(.plain)
                    }

                    TextField("XXXX XXXX XXXX…", text: $recoveryKey, axis: .vertical)
                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .lineLimit(2...3)
                        .focused($focus, equals: .key)
                        .padding(13)
                        .frame(minHeight: 64)
                        .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                                .stroke(focus == .key ? NXColor.accent.opacity(0.55) : NXColor.hairline,
                                        lineWidth: focus == .key ? 1.5 : 1)
                        }

                    if !recoveryKey.isEmpty && parsedKey == nil {
                        Text("Ключ должен состоять из 24 символов. Проверьте, что скопировали его целиком.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(NXColor.danger)
                            .padding(.horizontal, 4)
                    }
                }
            }
            .padding(.top, 22)

            if let error = session.error {
                NXErrorBanner(message: error)
                    .padding(.top, 14)
            }

            Button {
                Task { await session.signIn(username: cleanUsername, recoveryKey: recoveryKey) }
            } label: {
                ZStack {
                    if session.isWorking {
                        ProgressView().tint(.white)
                    } else {
                        Text("Войти")
                    }
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(enabled: canSignIn))
            .disabled(!canSignIn || session.isWorking)
            .padding(.top, 22)

            Text("Ключ проверяется на устройстве. Сервер получит только доказательство владения ключом, а не сам ключ.")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)
                .lineSpacing(2)
                .padding(.top, 14)
        }
    }

    // MARK: Общее

    private var backButton: some View {
        Button {
            session.error = nil
            step = .welcome
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                Text("Назад")
                    .font(.system(size: 14, weight: .medium))
            }
            .foregroundStyle(NXColor.textSecondary)
        }
        .buttonStyle(.plain)
    }

    private func stepChip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(NXColor.accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(NXColor.accentSoft, in: Capsule())
    }

    private func inputField(_ title: String,
                            placeholder: String,
                            text: Binding<String>,
                            field: Field,
                            keyboard: UIKeyboardType = .default,
                            contentType: UITextContentType? = nil,
                            submit: SubmitLabel = .next,
                            onSubmit: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(NXFont.captionMedium)
                .foregroundStyle(NXColor.textSecondary)

            TextField(placeholder, text: text)
                .font(NXFont.body)
                .keyboardType(keyboard)
                .textContentType(contentType)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(submit)
                .focused($focus, equals: field)
                .onSubmit(onSubmit)
                .padding(.horizontal, 15)
                .frame(height: NXMetric.fieldHeight)
                .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                        .stroke(focus == field ? NXColor.accent.opacity(0.55) : NXColor.hairline,
                                lineWidth: focus == field ? 1.5 : 1)
                }
                .animation(NXMotion.enabled(NXMotion.quick), value: focus)
        }
    }
}
