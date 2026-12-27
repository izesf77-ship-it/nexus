//
//  Onboarding.swift
//  NexusAndroid
//
//  Регистрация: почта → код из письма → ключ восстановления. Тот же порядок,
//  что на iOS, и тот же серверный поток `/v1/registrations`.
//
//  Шаг с кодом восстанавливается из Android Keystore после перезапуска.
//

import Foundation
import SwiftUI
import NexusCore

enum NXEmailAddress {
    static func valid(_ email: String) -> Bool {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = address.components(separatedBy: "@")
        guard parts.count == 2, !parts[0].isEmpty, address.count <= 254,
              !address.contains(where: { $0.isWhitespace }) else { return false }
        return parts[1].contains(".") && !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".") && !parts[1].contains("..")
    }
}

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
    @State var code = ""
    @State private var now = Date()
    @State private var resentAt: Date?
    enum Field { case username, email }
    @FocusState private var formFocus: Field?
    @FocusState private var codeFocused: Bool
    private var remaining: Int { session.pendingRegistration?.secondsLeft(at: now) ?? 0 }
    private var wait: Int { session.pendingRegistration?.resendWait(at: now) ?? 0 }
    private var step: Int { session.verifiedRegistration != nil ? 3 : (session.pendingRegistration != nil ? 2 : 1) }
    @State var working = false
    @State var note: String?
    private var recoveryKey: String { session.verifiedRegistration?.keyText ?? "" }
    @State var copied = false

    var body: some View {
        NXOnboardingPage(top: step == 2 ? 8 : 18) {
            VStack(alignment: .leading, spacing: 16) {
                if step == 3 {
                    Text("Ключ восстановления").font(.system(size: 24, weight: .bold)).foregroundStyle(p.text)
                } else {
                    HStack {
                        NXAuthBack {
                            if step == 2 { changeEmail() } else { onClose() }
                        }.disabled(working)
                        Spacer()
                        if step == 2 { stepBadge }
                    }
                }
                if !session.registrationSaved {
                    Text("Не удалось сохранить регистрацию на устройстве. Завершите её до закрытия приложения.")
                        .font(.caption).foregroundStyle(p.danger)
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
                    if step == 2 {
                        Button("Начать заново") { changeEmail() }
                            .foregroundStyle(p.accent).disabled(working)
                    }
                }
            }
        }
        .onAppear {
            if let pending = session.pendingRegistration {
                username = pending.username
                email = pending.email
            }
        }
    }

    private var stepBadge: some View {
        Text(step == 1 ? "Шаг 1 из 2" : "Шаг 2 из 2")
            .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.accent)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(p.accentSoft, in: Capsule())
    }

    // MARK: - Шаг 1

    private var usernameValid: Bool {
        let handle = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return handle.range(of: "^[a-z][a-z0-9_]{4,31}$", options: .regularExpression) != nil
    }

    private var emailValid: Bool { NXEmailAddress.valid(email) }

    private var canRequestCode: Bool {
        emailValid && usernameValid && !working
    }

    private var stepOne: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepBadge.padding(.top, -8)
            Text("Создайте аккаунт").font(.system(size: 28, weight: .bold)).foregroundStyle(p.text)
            Text("Username увидят собеседники. Email нужен только для подтверждения и восстановления — его не показывает поиск.")
                .font(.system(size: 13)).foregroundStyle(p.textSecondary).lineSpacing(3).padding(.top, -6)

            field("Username", text: $username, hint: "anna_01", isEmail: false).padding(.top, 8)
            Text(username.isEmpty ? "Латиница, цифры и _, от 5 символов" :
                    (usernameValid ? "Формат подходит — свободен ли он, сервер скажет при создании" :
                     "Только латиница в нижнем регистре, цифры и _"))
                .font(.system(size: 11.5))
                .foregroundStyle(username.isEmpty ? p.textTertiary : (usernameValid ? p.online : p.danger))
            field("Email", text: $email, hint: "you@example.com", isEmail: true)
            Text("Адрес виден только вам. Собеседники знают username.")
                .font(.system(size: 11.5)).foregroundStyle(p.textTertiary)
            NXAuthButton(title: "Получить код", enabled: canRequestCode, busy: working, action: submit)
                .padding(.top, 8)
            Text("Мы отправим шесть цифр на этот адрес. После подтверждения NEXUS создаст ключ шифрования и покажет recovery key.")
                .font(.system(size: 11.5)).foregroundStyle(p.textTertiary).lineSpacing(2)
        }
    }

    private var stepTwo: some View {
        VStack(alignment: .leading, spacing: 16) {
            ZStack {
                Circle().fill(p.accent.opacity(0.10)).frame(width: 92, height: 92)
                NXBrandMark(size: 64)
            }
            Text("Подтвердите почту").font(.system(size: 30, weight: .bold)).foregroundStyle(p.text)
            Text("Мы отправили шесть цифр. Введите их — и аккаунт будет создан.")
                .font(.system(size: 13)).foregroundStyle(p.textSecondary).lineSpacing(3).padding(.top, -6)
            Button { changeEmail() } label: {
                HStack(spacing: 11) {
                    Image(systemName: "envelope.fill").font(.system(size: 13)).foregroundStyle(p.accent)
                        .frame(width: 30, height: 30).background(p.accentSoft, in: Circle())
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Код отправлен на").font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(p.textTertiary)
                        Text(session.pendingRegistration?.email ?? email)
                            .font(.system(size: 14.5, weight: .medium)).foregroundStyle(p.text).lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    Text("Изменить").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.accent)
                }.padding(.horizontal, 12).padding(.vertical, 10)
                    .background(p.card, in: RoundedRectangle(cornerRadius: 16))
                    .overlay { RoundedRectangle(cornerRadius: 16).stroke(p.hairline, lineWidth: 1) }
            }.buttonStyle(.plain).disabled(working).accessibilityLabel("Изменить адрес почты")

            otpField
            HStack {
                if working { ProgressView().tint(p.accent); Text("Проверяем код…") }
                else if remaining == 0 {
                    Text("Срок действия кода истёк").foregroundStyle(p.danger)
                } else if let resentAt, now.timeIntervalSince(resentAt) < 4 {
                    Text("Код отправлен повторно").foregroundStyle(p.online)
                } else {
                    Text("Введите код из письма").foregroundStyle(p.textSecondary)
                }
                Spacer()
                Text(clock(remaining)).foregroundStyle(remaining < 60 ? p.danger : p.textTertiary)
            }.font(.system(size: 12.5, weight: .medium))

            Button { resend() } label: {
                Text(wait > 0 ? "Отправить снова через " + clock(wait) : "Отправить код снова")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(wait > 0 ? p.textTertiary : p.accent)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(p.card, in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain).disabled(working || wait > 0)
            Text("Никому не сообщайте код — сотрудники NEXUS никогда его не спрашивают. Если письма нет, проверьте папку «Спам».")
                .font(.caption).foregroundStyle(p.textSecondary)
        }
        .task {
            now = Date()
            codeFocused = remaining > 0
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                now = Date()
            }
        }
    }

    private var otpField: some View {
        ZStack {
            TextField("", text: $code)
                .keyboardType(.numberPad).autocorrectionDisabled().focused($codeFocused)
                .textFieldStyle(.plain).opacity(0.02).frame(height: 58)
                .disabled(working || remaining == 0)
                .accessibilityLabel("Шестизначный код из письма")
                .onChange(of: code) { _, value in
                    let digits = OTPCode.normalize(value)
                    if value != digits { code = digits; return }
                    if digits.count == 6 { confirm() }
                }
            HStack(spacing: 7) {
                ForEach(0..<6, id: \.self) { index in
                    Text(String(code.dropFirst(index).prefix(1)))
                        .font(.system(size: 24, weight: .semibold, design: .monospaced))
                        .foregroundStyle(p.text).frame(maxWidth: .infinity, minHeight: 56)
                        .background(p.card, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .stroke(codeFocused && index == code.count ? p.accent : p.hairline, lineWidth: 1.5))
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func changeEmail() {
        guard !working else { return }
        codeFocused = false
        code = ""
        note = nil
        resentAt = nil
        session.clearRegistration()
    }

    private func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: - Шаг 3

    private var stepThree: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Сохраните ключ. Это единственный способ войти на новом устройстве и восстановить доступ: сервер хранит только запечатанный слепок, прочитать который без ключа нельзя.")
                .font(.system(size: 12.5))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)

            NXRecoveryExportButton(username: session.verifiedRegistration?.username ?? username.lowercased(), keyText: recoveryKey)
            Text(RecoveryKey.parse(recoveryKey)?.grouped ?? recoveryKey)
                .font(.system(size: 17, weight: .semibold, design: .monospaced))
                .foregroundStyle(p.text)
                .lineSpacing(5)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            Button {
                copied = AndroidBridge.copyRecovery(recoveryKey)
                if !copied { note = "Не удалось скопировать ключ" }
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

    private func field(_ title: String, text: Binding<String>, hint: String, isEmail: Bool) -> some View {
        let target: Field = isEmail ? .email : .username
        let active = formFocus == target
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(p.textSecondary)
            TextField(hint, text: text)
                .keyboardType(isEmail ? .emailAddress : .asciiCapable)
                .disabled(working).textFieldStyle(.plain)
                .font(.system(size: 16)).foregroundStyle(p.text)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(isEmail ? .continue : .next)
                .focused($formFocus, equals: target)
                .onSubmit {
                    if isEmail { submit() } else { formFocus = .email }
                }
                .padding(.horizontal, 15).frame(height: 52)
                .background(p.field, in: RoundedRectangle(cornerRadius: 14))
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(active ? p.accent.opacity(0.55) : p.hairline, lineWidth: active ? 1.5 : 1)
                }
        }
    }

    private func submit() {
        guard canRequestCode else { return }
        formFocus = nil
        working = true
        note = nil
        Task {
            let handle = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let address = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let failure = await session.startRegistration(email: address, username: handle, displayName: handle)
            working = false
            if let failure {
                note = failure
            } else {
                now = Date()
                code = ""
            }
        }
    }

    private func confirm() {
        guard !working, remaining > 0, code.count == 6 else { return }
        working = true
        note = nil
        Task {
            let failure = await session.verifyRegistration(code: code)
            working = false
            if let failure {
                note = failure
                code = ""
                now = Date()
                codeFocused = remaining > 0
            }
        }
    }

    private func resend() {
        guard !working, wait == 0 else { return }
        working = true
        note = nil
        Task {
            let failure = await session.resendRegistrationCode()
            working = false
            if let failure { note = failure }
            else {
                code = ""
                now = Date()
                resentAt = now
                codeFocused = true
            }
        }
    }
}
