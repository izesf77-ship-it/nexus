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
    @AppStorage("nexus.animations") private var animations = true
    @State var showSignUp = false
    @State private var entering = false
    @FocusState var focus: Field?

    enum Field { case username, key }

    private var canSubmit: Bool {
        // Existing accounts may have a four-letter name after a profile rename.
        username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .range(of: "^([a-z]{4}|[a-z][a-z0-9_]{4,31})$", options: .regularExpression) != nil
            && RecoveryKey.parse(key) != nil
            && !session.isWorking
    }

    var body: some View {
        Group {
            if showSignUp || session.verifiedRegistration != nil || session.pendingRegistration != nil {
                NXOnboardingScreen(session: session) {
                    if session.verifiedRegistration != nil { entering = true }
                    session.clearRegistration()
                    showSignUp = false
                }.onAppear { showSignUp = true }
            } else if entering || session.storedSessionAvailable {
                login
            } else {
                NXWelcomeScreen(register: { showSignUp = true }, login: { entering = true })
            }
        }
        .animation(animations ? .spring(response: 0.45, dampingFraction: 0.88) : nil, value: entering)
        .animation(animations ? .spring(response: 0.45, dampingFraction: 0.88) : nil, value: showSignUp)
    }

    private var login: some View {
        NXOnboardingPage(top: 18) {
            VStack(alignment: .leading, spacing: 0) {
                if !session.storedSessionAvailable {
                    NXAuthBack {
                        focus = nil
                        key = ""
                        invalidClipboard = false
                        session.error = nil
                        entering = false
                    }.disabled(session.isWorking)
                }
                header.padding(.top, 8)
                fields.padding(.top, 22)
                if !key.isEmpty && RecoveryKey.parse(key) == nil {
                    Text("Проверьте ключ. Нужно 32 символа, пробелы между группами можно оставить.")
                        .font(.footnote).foregroundStyle(p.textSecondary)
                }
                if let error = session.error {
                    errorBox(error).padding(.top, 14)
                }
                if session.storedSessionAvailable && !session.isWorking {
                    Button {
                        Task { await session.retrySavedSession() }
                    } label: {
                        Text(session.confirmSavedLogin ? "Войти по сохранённому ключу" : "Повторить вход")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(p.accent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                NXAuthButton(title: "Войти", enabled: canSubmit, busy: session.isWorking, action: submit)
                    .padding(.top, 22)
                Text("Ключ проверяется на устройстве. Сервер получит только доказательство владения ключом, а не сам ключ.")
                    .font(.system(size: 11.5)).foregroundStyle(p.textTertiary)
                    .lineSpacing(2).padding(.top, 14)
                if session.storedSessionAvailable {
                    NXAuthButton(title: "Создать аккаунт", primary: false, enabled: !session.isWorking) {
                        focus = nil
                        key = ""
                        session.error = nil
                        showSignUp = true
                    }.padding(.top, 14)
                }
            }
        }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "nx.key").font(.system(size: 28, weight: .medium))
                .foregroundStyle(p.accent).frame(width: 62, height: 62)
                .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 18))
                .accessibilityHidden(true)

            Text("С возвращением")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(p.text)
                .padding(.top, 6)

            Text("Введите username и recovery key, который вы сохранили при регистрации. Ключ расшифрует копию ключа аккаунта на этом устройстве.")
                .font(.system(size: 13))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(3)
        }
    }

    var fields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Username").font(.system(size: 13, weight: .medium)).foregroundStyle(p.textSecondary)
            fieldBox(active: focus == .username) {
                TextField("anna_01", text: $username)
                    .textInputAutocapitalization(.never).keyboardType(.asciiCapable)
                    .autocorrectionDisabled().focused($focus, equals: .username)
                    .submitLabel(.next).onSubmit { focus = .key }
            }
            HStack {
                Text("Recovery key").font(.system(size: 13, weight: .medium)).foregroundStyle(p.textSecondary)
                Spacer()
                Button {
                    guard let input = UIPasteboard.general.string, let parsed = RecoveryKey.parse(input) else {
                        invalidClipboard = true
                        return
                    }
                    invalidClipboard = false
                    AndroidBridge.tapFeedback()
                    key = parsed.grouped
                    focus = nil
                } label: {
                    Text("Вставить").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(p.accent).frame(minWidth: 68, minHeight: 40)
                }.buttonStyle(.plain)
            }
            fieldBox(active: focus == .key, height: 64) {
                TextField("XXXX XXXX XXXX…", text: $key, axis: .vertical)
                    .font(.system(size: 15, weight: .medium, design: .monospaced))
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .lineLimit(3).focused($focus, equals: .key)
                    .submitLabel(.go).onSubmit { submit() }
                    .onChange(of: key) { _, _ in invalidClipboard = false }
            }
            if invalidClipboard {
                Text("В буфере обмена нет подходящего ключа.").font(.caption).foregroundStyle(p.danger)
            }
        }.disabled(session.isWorking)
    }

    private func fieldBox<Content: View>(active: Bool, height: CGFloat = 52,
                                          @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .textFieldStyle(.plain).font(.system(size: 16)).foregroundStyle(p.text)
            .padding(.horizontal, 15)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(p.field, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .stroke(active ? p.accent.opacity(0.55) : p.hairline, lineWidth: active ? 1.5 : 1))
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

    private func submit() {
        guard canSubmit else { return }
        focus = nil
        Task { await session.signIn(username: username, recoveryKey: key) }
    }
}

/// SkipUI may expand a finite maxWidth to that width even on narrower phones.
/// Constrain the margins instead, preserving the 520 pt column on wide screens.
struct NXOnboardingPage<Content: View>: View {
    private let top: CGFloat
    private let content: Content

    init(top: CGFloat = 30, @ViewBuilder content: () -> Content) {
        self.top = top
        self.content = content()
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, max(22, (geometry.size.width - 476) / 2))
                    .padding(.top, top).padding(.bottom, 34)
            }.scrollDismissesKeyboard(.interactively)
        }.background(NXOnboardingBackground())
    }
}

struct NXOnboardingBackground: View {
    @Environment(\.nx) private var p
    var body: some View {
        ZStack {
            p.bg
            RadialGradient(colors: [p.accent.opacity(0.16), .clear],
                           center: .topLeading, startRadius: 20, endRadius: 420)
            RadialGradient(colors: [Color(hex: 0x22D3EE).opacity(0.08), .clear],
                           center: .bottomTrailing, startRadius: 10, endRadius: 380)
        }.ignoresSafeArea().allowsHitTesting(false)
    }
}

struct NXWelcomeScreen: View {
    let register: () -> Void
    let login: () -> Void
    @Environment(\.nx) private var p

    var body: some View {
        NXOnboardingPage {
            VStack(spacing: 0) {
                Spacer(minLength: 18)
                NXBrandMark(size: 84).padding(.bottom, 22)
                Text("NEXUS").font(.system(size: 36, weight: .bold)).tracking(2).foregroundStyle(p.text)
                Text("Приватный мессенджер.\nСервер видит только шифротекст.")
                    .font(.system(size: 15.5)).multilineTextAlignment(.center)
                    .foregroundStyle(p.textSecondary).lineSpacing(4).padding(.top, 10)
                VStack(spacing: 0) {
                    feature("nx.shield.lock", "Сквозное шифрование", "MLS, ключи создаются на устройстве")
                    Rectangle().fill(p.hairline).frame(height: 0.6).padding(.leading, 56)
                    feature("nx.mail.badge", "Email вместо пароля", "Код подтверждает адрес, пароль не нужен")
                    Rectangle().fill(p.hairline).frame(height: 0.6).padding(.leading, 56)
                    feature("nx.quick", "Быстро и офлайн", "История читается без сети")
                }
                .background(p.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.top, 26)
                Spacer(minLength: 26)
                NXAuthButton(title: "Создать аккаунт", action: register)
                NXAuthButton(title: "У меня есть recovery key", primary: false, action: login).padding(.top, 10)
                Text("Продолжая, вы соглашаетесь с правилами сервиса и политикой конфиденциальности.")
                    .font(.system(size: 11.5)).foregroundStyle(p.textTertiary)
                    .multilineTextAlignment(.center).lineSpacing(2).padding(.top, 16)
            }
        }
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                .foregroundStyle(p.accent).frame(width: 34, height: 34)
                .background(p.accentSoft, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(p.text)
                Text(detail).font(.system(size: 12.5)).foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 14).frame(minHeight: 62)
    }
}
