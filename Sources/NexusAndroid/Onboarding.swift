//
//  Onboarding.swift
//  NexusAndroid
//
//  Регистрация: почта → код из письма → ключ восстановления. Тот же порядок,
//  что на iOS, и тот же серверный поток `/v1/registrations`.
//
//  Ключ восстановления показывается последним и один раз: он выводится из
//  случайных байтов на этом устройстве, сервер его не знает (хранит только
//  escrow), поэтому «потом посмотрю в настройках» здесь невозможно — так же,
//  как на iOS.
//

import Foundation
import SwiftUI
import NexusCore

/// Сейф для генерации ключа регистрации. Постоянного хранилища нет намеренно:
/// между отправкой письма и вводом кода ключ живёт в памяти Session, а после
/// успеха человек сохраняет его сам.
struct RegistrationSecretStore: SecretStore {
    static func randomData(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for index in 0..<count {
            bytes[index] = UInt8.random(in: 0...255)
        }
        return Data(bytes)
    }

    func load(_ name: String) -> Data? { nil }
    func saveVerified(_ data: Data, for name: String) throws {}
    func delete(_ name: String) {}
    func random(_ count: Int) throws -> Data { Self.randomData(count) }
}

struct NXOnboardingScreen: View {
    let session: Session
    var onClose: () -> Void

    @Environment(\.nx) var p

    @State var email = ""
    @State var username = ""
    @State var name = ""
    @State var code = ""
    @State var awaitingCode = false
    private var step: Int { session.verifiedRegistration != nil ? 3 : (awaitingCode ? 2 : 1) }
    @State var working = false
    @State var note: String?
    private var recoveryKey: String { session.verifiedRegistration?.keyText ?? "" }
    @State var copied = false

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(step == 1 ? "Создать аккаунт" : (step == 2 ? "Код из письма" : "Ключ восстановления"))
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(p.text)
                        Spacer()
                        if step != 3 {
                            Button("Закрыть") { onClose() }
                                .font(.system(size: 15))
                                .foregroundStyle(p.textSecondary)
                                .disabled(working)
                        }
                    }

                    if step == 1 {
                        stepOne
                    } else if step == 2 {
                        stepTwo
                    } else {
                        stepThree
                    }

                    if let note {
                        Text(note)
                            .font(.system(size: 12.5))
                            .foregroundStyle(p.danger)
                            .lineSpacing(2)
                    }
                }
                .padding(18)
            }
        }
    }

    // MARK: - Шаг 1

    private var usernameValid: Bool {
        let handle = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return handle.range(of: "^[a-z][a-z0-9_]{4,31}$", options: .regularExpression) != nil
    }

    private var emailValid: Bool {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = address.components(separatedBy: "@")
        guard parts.count == 2, !parts[0].isEmpty, address.count <= 254,
              !address.contains(where: { $0.isWhitespace }) else { return false }
        return parts[1].contains(".") && !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".")
    }

    private var canRequestCode: Bool {
        emailValid && usernameValid && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !working
    }

    private var stepOne: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("На почту придёт код подтверждения. Для входа с другого устройства понадобится ключ восстановления. Вы получите его после регистрации.")
                .font(.system(size: 12.5))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)

            field("Почта", text: $email, hint: "you@example.com", plain: true)
            field("Имя пользователя", text: $username, hint: "латиница, от 5 символов", plain: true)
            if !username.isEmpty && !usernameValid {
                Text("Начните с латинской буквы. Можно использовать цифры и подчёркивание. Длина от 5 до 32 символов.")
                    .font(.caption).foregroundStyle(p.textSecondary)
            }
            field("Имя", text: $name, hint: "Как вас показывать")

            Button {
                submit()
            } label: {
                HStack(spacing: 8) {
                    if working { ProgressView().tint(.white) }
                    Text(working ? "Отправляем код…" : "Получить код")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(canRequestCode ? p.accentSolid : p.textTertiary.opacity(0.4),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!canRequestCode)
        }
    }

    // MARK: - Шаг 2

    private var stepTwo: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Код отправлен на \(session.pendingRegistration?.emailMasked ?? "вашу почту"). Он действует ограниченное время; письмо можно запросить снова.")
                .font(.system(size: 12.5))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)

            field("Код", text: $code, hint: "6 цифр", plain: true)
                .onChange(of: code) { _, value in
                    let digits = OTPCode.normalize(value)
                    if digits != value { code = digits }
                }

            Button {
                confirm()
            } label: {
                HStack(spacing: 8) {
                    if working { ProgressView().tint(.white) }
                    Text(working ? "Проверяем…" : "Подтвердить")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(working || code.count != 6 ? p.textTertiary.opacity(0.4) : p.accentSolid,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(working || code.count != 6)

            Button {
                resend()
            } label: {
                Text("Отправить код снова")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(p.accent)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Шаг 3

    private var stepThree: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Сохраните ключ. Это единственный способ войти на новом устройстве и восстановить доступ: сервер хранит только запечатанный слепок, прочитать который без ключа нельзя.")
                .font(.system(size: 12.5))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)

            Text(recoveryKey)
                .font(.system(size: 17, weight: .semibold, design: .monospaced))
                .foregroundStyle(p.text)
                .lineSpacing(5)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            Button {
                UIPasteboard.general.string = recoveryKey
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
            } label: {
                Text(copied ? "Скопировано" : "Скопировать ключ")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                guard !working else { return }
                working = true
                note = nil
                Task {
                    note = await session.finishRegistration()
                    working = false
                }
            } label: {
                Text(working ? "Входим…" : "Я сохранил ключ")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(working)
            if note != nil && !working {
                Button("Перейти ко входу") { onClose() }
            }
        }
    }

    // MARK: - Поля и действия

    private func field(_ title: String, text: Binding<String>, hint: String, plain: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.textSecondary)
            TextField(hint, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(p.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(p.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(p.hairline, lineWidth: 1)
                }
        }
    }

    private func submit() {
        guard canRequestCode else { return }
        working = true
        note = nil
        Task {
            let failure = await session.startRegistration(email: email, username: username, displayName: name)
            working = false
            if let failure {
                note = failure
            } else {
                awaitingCode = true
            }
        }
    }

    private func confirm() {
        guard !working else { return }
        working = true
        note = nil
        Task {
            let failure = await session.verifyRegistration(code: code)
            working = false
            if let failure {
                note = failure
                if session.pendingRegistration == nil { awaitingCode = false }
            }
        }
    }

    private func resend() {
        guard !working else { return }
        working = true
        note = nil
        Task {
            let failure = await session.resendRegistrationCode()
            working = false
            if let failure { note = failure }
        }
    }
}
