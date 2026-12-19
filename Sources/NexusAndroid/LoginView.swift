//
//  LoginView.swift
//  NexusAndroid
//
//  Вход по имени и ключу восстановления — та же пара, что на iOS. Пароля нет
//  намеренно: сервер хранит только Argon2id-хеш производной от ключа, поэтому
//  украсть из базы нечего.
//

import SwiftUI
import Foundation
import NexusCore

struct LoginView: View {
    let session: Session
    @Environment(\.nx) var p

    @State var username = ""
    @State var key = ""
    @State private var invalidClipboard = false
    @State var showSignUp = false
    @State private var entering = false
    @FocusState var focus: Field?

    enum Field { case username, key }

    private var canSubmit: Bool {
        !username.trimmingCharacters(in: .whitespaces).isEmpty
            && RecoveryKey.parse(key) != nil
            && !session.isWorking
    }

    var body: some View {
        Group {
            if showSignUp || session.verifiedRegistration != nil {
                NXOnboardingScreen(session: session) {
                    if session.verifiedRegistration != nil { entering = true }
                    session.clearRegistration()
                    showSignUp = false
                }
            } else if entering || session.storedSessionAvailable {
                login
            } else {
                NXWelcomeScreen(register: { showSignUp = true }, login: { entering = true })
            }
        }
    }

    private var login: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !session.storedSessionAvailable {
                        Button {
                            focus = nil
                            key = ""
                            invalidClipboard = false
                            session.error = nil
                            entering = false
                        } label: {
                            Label("Назад", systemImage: "chevron.left").foregroundStyle(p.accent)
                        }.disabled(session.isWorking)
                    }
                    header
                    fields
                    if !key.isEmpty && RecoveryKey.parse(key) == nil {
                        Text("Проверьте ключ. Нужно 32 символа, пробелы между группами можно оставить.")
                            .font(.footnote).foregroundStyle(p.textSecondary)
                    }
                    if let error = session.error {
                        errorBox(error)
                    }
                    if session.storedSessionAvailable && !session.isWorking {
                        Button {
                            Task { await session.retrySavedSession() }
                        } label: {
                            Text("Повторить вход")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(p.accent)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    submitButton
                    signUpButton
                    footer
                }
                .padding(.horizontal, 22)
                .padding(.top, 28)
                .padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            NXBrandMark(size: 60)

            Text("С возвращением")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(p.text)
                .padding(.top, 6)

            Text("Введите имя и ключ восстановления из 32 символов. Ключ остаётся на устройстве.")
                .font(.system(size: 13.5))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)
        }
    }

    var fields: some View {
        VStack(spacing: 12) {
            fieldBox {
                TextField("Имя пользователя", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .username)
                    .submitLabel(.next)
                    .onSubmit { focus = .key }
            }

            fieldBox {
                HStack(spacing: 6) {
                    TextField("Ключ восстановления", text: $key)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .key)
                        .submitLabel(.go)
                        .onSubmit { submit() }
                        .onChange(of: key) { _, _ in invalidClipboard = false }
                    Button {
                        guard let input = UIPasteboard.general.string,
                              let parsed = RecoveryKey.parse(input) else {
                            invalidClipboard = true
                            return
                        }
                        invalidClipboard = false
                        key = parsed.text
                        focus = nil
                    } label: {
                        Text("Вставить").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.accent).frame(minWidth: 68, minHeight: 44)
                    }.buttonStyle(.plain).disabled(session.isWorking)
                }
            }
            if invalidClipboard {
                Text("В буфере обмена нет подходящего ключа.").font(.caption).foregroundStyle(p.danger)
            }
        }
    }

    func fieldBox<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .textFieldStyle(.plain)
            .font(.system(size: 16))
            .foregroundStyle(p.text)
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(p.hairline, lineWidth: 1)
            }
    }

    func errorBox(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(p.danger)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(p.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    var submitButton: some View {
        Button {
            submit()
        } label: {
            HStack(spacing: 8) {
                if session.isWorking {
                    ProgressView().tint(.white)
                }
                Text(session.isWorking ? "Проверяем ключ…" : "Войти")
                    .font(.system(size: 16, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(canSubmit ? p.accentSolid : p.textTertiary.opacity(0.4),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
    }

    var signUpButton: some View {
        Button {
            focus = nil
            key = ""
            showSignUp = true
        } label: {
            Text("Создать аккаунт")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(p.accent)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let note = session.serverNote {
                Text(note)
                    .font(.system(size: 11.5))
                    .foregroundStyle(note.hasPrefix("Сервер доступен") ? p.online : p.textTertiary)
            }
            Button {
                Task { await session.probeServer() }
            } label: {
                Text("Проверить сервер")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(p.accent)
            }
            .buttonStyle(.plain)
            Text("Для регистрации понадобятся почта и код из письма.")
                .font(.system(size: 11.5))
                .foregroundStyle(p.textTertiary)
                .lineSpacing(2)
        }
    }

    private func submit() {
        guard canSubmit else { return }
        focus = nil
        Task { await session.signIn(username: username, recoveryKey: key) }
    }
}

struct NXWelcomeScreen: View {
    let register: () -> Void
    let login: () -> Void
    @Environment(\.nx) private var p

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 18)
                    NXBrandMark(size: 84).padding(.bottom, 22)
                    Text("NEXUS").font(.system(size: 36, weight: .bold)).tracking(2).foregroundStyle(p.text)
                    Text("Приватный мессенджер.\nЛичные сообщения зашифрованы.")
                        .font(.system(size: 15.5)).multilineTextAlignment(.center)
                        .foregroundStyle(p.textSecondary).lineSpacing(4).padding(.top, 10)
                    VStack(spacing: 0) {
                        feature("lock", "Сквозное шифрование", "Ключи создаются на устройстве")
                        Divider().overlay(p.hairline).padding(.leading, 60)
                        feature("envelope", "Email вместо пароля", "Код из письма подтверждает адрес")
                        Divider().overlay(p.hairline).padding(.leading, 60)
                        feature("bolt", "Быстро и офлайн", "Сохранённая история доступна без сети")
                    }
                    .background(p.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.top, 26)
                    Spacer(minLength: 26)
                    welcomeButton("Создать аккаунт", primary: true, action: register)
                    welcomeButton("У меня есть recovery key", primary: false, action: login).padding(.top, 10)
                    Text("Продолжая, вы соглашаетесь с правилами сервиса и политикой конфиденциальности.")
                        .font(.system(size: 11.5)).foregroundStyle(p.textSecondary)
                        .multilineTextAlignment(.center).lineSpacing(2).padding(.top, 16)
                }
                .frame(minHeight: max(0, geometry.size.height - 44))
                .padding(22)
            }
        }.background(p.bg.ignoresSafeArea())
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                if symbol == "bolt" {
                    // Skip's Android icon set falls back to a warning for "bolt".
                    Capsule().fill(p.accent).frame(width: 12, height: 2)
                        .rotationEffect(.degrees(-52)).offset(x: -1.7, y: -4)
                    Capsule().fill(p.accent).frame(width: 12, height: 2)
                        .rotationEffect(.degrees(-12))
                    Capsule().fill(p.accent).frame(width: 12, height: 2)
                        .rotationEffect(.degrees(-52)).offset(x: 1.7, y: 4)
                } else {
                    Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(p.accent)
                }
            }.frame(width: 34, height: 34)
                .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(p.text)
                Text(detail).font(.system(size: 12.5)).foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 14).padding(.vertical, 12)
    }

    private func welcomeButton(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 16, weight: .semibold))
                .foregroundStyle(primary ? p.accentText : p.accent)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(primary ? p.accentSolid : p.accentSoft, in: RoundedRectangle(cornerRadius: 15))
        }.buttonStyle(.plain)
    }
}
