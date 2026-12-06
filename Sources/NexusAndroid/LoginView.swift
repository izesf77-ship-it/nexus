//
//  LoginView.swift
//  NexusAndroid
//
//  Вход по имени и ключу восстановления — та же пара, что на iOS. Пароля нет
//  намеренно: сервер хранит только Argon2id-хеш производной от ключа, поэтому
//  украсть из базы нечего.
//

import SwiftUI

struct LoginView: View {
    let session: Session
    @Environment(\.nx) private var p

    @State private var username = ""
    @State private var key = ""
    @FocusState private var focus: Field?

    private enum Field { case username, key }

    private var canSubmit: Bool {
        !username.trimmingCharacters(in: .whitespaces).isEmpty
            && key.trimmingCharacters(in: .whitespaces).count >= 32
            && !session.isWorking
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    fields
                    if let error = session.error {
                        errorBox(error)
                    }
                    submitButton
                    footer
                }
                .padding(.horizontal, 22)
                .padding(.top, 28)
                .padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("N")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 54, height: 54)
                .background(NXPalette.brandGradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Text("С возвращением")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(p.text)
                .padding(.top, 6)

            Text("Введите имя и ключ восстановления из 32 символов. Ключ не покидает устройство: на сервер уходит только производная от него.")
                .font(.system(size: 13.5))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)
        }
    }

    private var fields: some View {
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
                TextField("Ключ восстановления", text: $key)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .key)
                    .submitLabel(.go)
                    .onSubmit { submit() }
            }
        }
    }

    private func fieldBox<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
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

    private func errorBox(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(p.danger)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(p.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var submitButton: some View {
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

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let note = session.serverNote {
                Text(note)
                    .font(.system(size: 11.5))
                    .foregroundStyle(note.hasPrefix("Сервер доступен") ? p.online : p.textTertiary)
            }
            Text("Нет аккаунта? Регистрация появится в следующей сборке — сейчас Android-клиент входит в существующие аккаунты NEXUS.")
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
