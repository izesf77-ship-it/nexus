//
//  Onboarding.swift
//  NEXUS
//
//  Вход в продукт: приветствие, создание аккаунта, вход по recovery key.
//  Backend не знает паролей и email — только username, ключ устройства и
//  recovery key, поэтому формы именно такие.
//

import SwiftUI
import UIKit

struct OnboardingView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Step {
        case welcome, register, login
    }

    @State private var step: Step = .welcome
    @State private var username = ""
    @State private var recoveryKey = ""
    @FocusState private var focus: Field?

    private enum Field {
        case username, key
    }

    private var cleanUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var usernameIsValid: Bool {
        cleanUsername.range(of: "^[a-z][a-z0-9_]{4,31}$", options: .regularExpression) != nil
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
                    case .login:
                        loginForm
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 34)
                .padding(.bottom, 34)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.88), value: step)
        .onChange(of: step) { _, newValue in
            session.error = nil
            if newValue == .register { focus = .username }
        }
    }

    // MARK: Фон

    private var background: some View {
        ZStack {
            NXColor.bg.ignoresSafeArea()

            // Два мягких световых пятна: фон не должен быть плоским.
            RadialGradient(colors: [NXColor.accent.opacity(0.20), .clear],
                           center: .topLeading, startRadius: 20, endRadius: 420)
                .ignoresSafeArea()

            RadialGradient(colors: [Color(hex: 0x22D3EE).opacity(0.10), .clear],
                           center: .bottomTrailing, startRadius: 10, endRadius: 380)
                .ignoresSafeArea()
        }
    }

    // MARK: Приветствие

    private var welcome: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 26)

            NexusMark(size: 96)
                .padding(.bottom, 26)

            Text("NEXUS")
                .font(.system(size: 38, weight: .bold))
                .tracking(1.5)
                .foregroundStyle(NXColor.text)

            Text("Приватный мессенджер.\nСервер видит только шифротекст.")
                .font(.system(size: 16))
                .foregroundStyle(NXColor.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .padding(.top, 10)

            VStack(spacing: 10) {
                feature(icon: "lock.shield.fill", title: "Сквозное шифрование",
                        text: "MLS, ключи создаются на устройстве")
                feature(icon: "person.crop.circle.badge.checkmark", title: "Без email и пароля",
                        text: "Только username и ключ восстановления")
                feature(icon: "bolt.horizontal.circle.fill", title: "Быстро и офлайн",
                        text: "История читается без сети")
            }
            .padding(.top, 30)

            Spacer(minLength: 30)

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
            NXIconTile(systemName: icon, size: 38)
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
        .padding(12)
        .background(NXColor.card.opacity(0.75), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }

    // MARK: Регистрация

    private var registerForm: some View {
        VStack(alignment: .leading, spacing: 0) {
            backButton

            NexusMark(size: 54)
                .padding(.top, 18)

            Text("Создать аккаунт")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(NXColor.text)
                .padding(.top, 18)

            Text("Имя пользователя видно собеседникам. Изменить его позже нельзя — выбирайте внимательно.")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(3)
                .padding(.top, 7)

            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("@")
                        .font(.system(size: 19, weight: .medium, design: .rounded))
                        .foregroundStyle(usernameIsValid ? NXColor.accent : NXColor.textTertiary)

                    TextField("username", text: $username)
                        .font(.system(size: 19, weight: .medium, design: .rounded))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .focused($focus, equals: .username)
                        .submitLabel(.continue)
                        .onSubmit {
                            if usernameIsValid {
                                Task { await session.createAccount(username: cleanUsername) }
                            }
                        }
                        .onChange(of: username) { _, value in
                            let filtered = value.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" }
                            if filtered != value { username = String(filtered.prefix(32)) }
                        }

                    if usernameIsValid {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(NXColor.online)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: 58)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(username.isEmpty ? NXColor.separator
                                : (usernameIsValid ? NXColor.accent.opacity(0.5) : NXColor.danger.opacity(0.5)),
                                lineWidth: 1)
                }
            }
            .padding(.top, 24)

            Text(usernameHint)
                .font(.system(size: 12))
                .foregroundStyle(username.isEmpty || usernameIsValid ? NXColor.textTertiary : NXColor.danger)
                .padding(.top, 7)
                .padding(.horizontal, 4)

            if let error = session.error {
                NXErrorBanner(message: error)
                    .padding(.top, 14)
            }

            Button {
                Task { await session.createAccount(username: cleanUsername) }
            } label: {
                ZStack {
                    if session.isWorking {
                        ProgressView().tint(.white)
                    } else {
                        Text("Продолжить")
                    }
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(enabled: usernameIsValid))
            .disabled(!usernameIsValid || session.isWorking)
            .padding(.top, 22)

            Text("На следующем шаге NEXUS создаст ключ шифрования и покажет recovery key. Сохраните его — это единственный способ вернуть аккаунт.")
                .font(.system(size: 12))
                .foregroundStyle(NXColor.textTertiary)
                .lineSpacing(2)
                .padding(.top, 18)
        }
    }

    private var usernameHint: String {
        if username.isEmpty { return "От 5 до 32 символов: латиница, цифры, _; начинается с буквы" }
        if usernameIsValid { return "Свободный username проверит сервер при создании" }
        if cleanUsername.count < 5 { return "Слишком коротко — минимум 5 символов" }
        return "Только латиница в нижнем регистре, цифры и _"
    }

    // MARK: Вход

    private var loginForm: some View {
        VStack(alignment: .leading, spacing: 0) {
            backButton

            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(NXColor.accent)
                .frame(width: 64, height: 64)
                .background(NXColor.accentSoft, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.top, 22)

            Text("Вход по ключу")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(NXColor.text)
                .padding(.top, 18)

            Text("Введите username и recovery key, который вы сохранили при регистрации. Ключ расшифрует копию ключа аккаунта на этом устройстве.")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .lineSpacing(3)
                .padding(.top, 7)

            VStack(spacing: 14) {
                NXTextField(title: "Username", placeholder: "anna", text: $username,
                            keyboard: .asciiCapable, contentType: .username)
                    .focused($focus, equals: .username)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Recovery key")
                            .font(NXFont.captionMedium)
                            .foregroundStyle(NXColor.textSecondary)
                        Spacer()
                        Button {
                            if let pasted = UIPasteboard.general.string {
                                recoveryKey = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                Haptics.tap()
                            }
                        } label: {
                            Text("Вставить")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(NXColor.accent)
                        }
                        .buttonStyle(.plain)
                    }

                    // Не SecureField: ключ нужно сверять по символам, а
                    // скрытые точки превращают опечатку в невидимую ошибку.
                    TextField("XXXX XXXX XXXX XXXX XXXX XXXX XXXX XXXX", text: $recoveryKey)
                        .font(NXFont.mono)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .focused($focus, equals: .key)
                        .padding(.horizontal, 16)
                        .frame(height: NXMetric.fieldHeight)
                        .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                                .stroke(NXColor.separator, lineWidth: 1)
                        }
                }
            }
            .padding(.top, 24)

            if let error = session.error {
                NXErrorBanner(message: error)
                    .padding(.top, 14)
            }

            if DeviceIdentity.isBoundToAccount {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(NXColor.warning)
                    Text("На этом устройстве уже есть ключи другого аккаунта. После восстановления они и локальная переписка будут удалены.")
                        .font(.system(size: 12))
                        .foregroundStyle(NXColor.textSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .background(NXColor.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.top, 14)
            }

            Button {
                Task {
                    await session.signIn(username: cleanUsername, recoveryKey: recoveryKey)
                }
            } label: {
                ZStack {
                    if session.isWorking {
                        ProgressView().tint(.white)
                    } else {
                        Text("Восстановить аккаунт")
                    }
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(enabled: canSignIn))
            .disabled(!canSignIn || session.isWorking)
            .padding(.top, 22)

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 13))
                    .foregroundStyle(NXColor.textTertiary)
                Text("Ключ восстанавливает аккаунт на новом устройстве. Сервер хранит ключ аккаунта только в зашифрованном виде и открыть его не может.")
                    .font(.system(size: 12))
                    .foregroundStyle(NXColor.textTertiary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 18)
        }
    }

    private var backButton: some View {
        Button {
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
        .disabled(session.isWorking)
    }
}
