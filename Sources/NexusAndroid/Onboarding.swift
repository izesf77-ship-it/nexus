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
    @State var step = 1
    @State var working = false
    @State var note: String?
    @State var recoveryKey = ""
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
                        Button("Закрыть") { onClose() }
                            .font(.system(size: 15))
                            .foregroundStyle(p.textSecondary)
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

    private var stepOne: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Аккаунт создаётся на этом устройстве: ключ шифрования рождается здесь и уходит на сервер только запечатанным. Почта нужна для кода подтверждения и восстановления доступа.")
                .font(.system(size: 12.5))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)

            field("Почта", text: $email, hint: "you@example.com", plain: true)
            field("Имя пользователя", text: $username, hint: "латиница, от 5 символов", plain: true)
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
                .background(working ? p.textTertiary.opacity(0.4) : p.accentSolid,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(working)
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
                .background(working ? p.textTertiary.opacity(0.4) : p.accentSolid,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(working)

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
                onClose()
            } label: {
                Text("Я сохранил ключ")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Поля и действия

    private func field(_ title: String, text: Binding<String>, hint: String, plain: Bool = false) -> some View {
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

    private func submit() {
        guard !working else { return }
        working = true
        note = nil
        Task {
            let failure = await session.startRegistration(email: email, username: username, displayName: name)
            working = false
            if let failure {
                note = failure
            } else {
                step = 2
            }
        }
    }

    private func confirm() {
        guard !working else { return }
        // Ключ нужен на третьем шаге, а Session очищает его при успехе.
        recoveryKey = session.pendingRegistration?.keyText ?? ""
        working = true
        note = nil
        Task {
            let failure = await session.verifyRegistration(code: code)
            working = false
            if let failure {
                note = failure
            } else {
                step = 3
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
