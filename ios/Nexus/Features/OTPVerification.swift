//
//  OTPVerification.swift
//  NEXUS
//
//  Экран подтверждения почты. Один прозрачный TextField с
//  `textContentType = .oneTimeCode` и шесть нарисованных ячеек: системное
//  автозаполнение, вставка и Backspace работают как в обычном поле, а
//  выглядит это как продукт, а не как форма.
//

import SwiftUI
import UIKit

struct OTPVerificationView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Возврат к форме регистрации: адрес можно изменить, аккаунт ещё не создан.
    var onChangeEmail: () -> Void

    private enum Status: Equatable {
        case idle
        case submitting
        case invalidCode
        case network
        case expired
        case locked
        case failed(String)
        case verified
    }

    @State private var code = ""
    @State private var ghost = ""
    @State private var status: Status = .idle
    @State private var shake: CGFloat = 0
    @State private var resentAt: Date?
    @FocusState private var focused: Bool

    private var pending: PendingRegistration? { session.pendingRegistration }
    private var isBusy: Bool { status == .submitting }

    private var tone: NXOTPTone {
        switch status {
        case .invalidCode, .failed: return .error
        case .verified: return .success
        case .submitting, .expired, .locked: return .muted
        default: return .normal
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                topBar

                hero
                    .padding(.top, 18)

                Text("Подтвердите почту")
                    .font(.system(size: 30, weight: .bold))
                    .tracking(-0.4)
                    .foregroundStyle(NXColor.text)
                    .padding(.top, 20)

                Text("Мы отправили шесть цифр. Введите их — и аккаунт будет создан.")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)

                emailPill
                    .padding(.top, 20)

                NXOTPField(code: $code,
                           tone: tone,
                           ghost: ghost,
                           isEnabled: !isBusy && !isExpired,
                           focused: $focused)
                    .padding(.top, 22)
                    .offset(x: shake)

                statusRow
                    .padding(.top, 12)

                resendRow
                    .padding(.top, 18)

                footnote
                    .padding(.top, 26)
            }
            .padding(.horizontal, 22)
            .padding(.top, 8)
            .padding(.bottom, 40)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear {
            guard !isExpired else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { focused = true }
        }
        .onChange(of: code) { _, value in
            guard value.count == 6, status != .submitting, status != .verified else { return }
            submit()
        }
        .onChange(of: status) { _, value in
            // Клавиатура остаётся на месте после ошибки: человеку нужно
            // сразу ввести код заново, а не искать поле.
            if value == .invalidCode { focused = true }
        }
    }

    // MARK: Шапка

    private var topBar: some View {
        HStack {
            Button(action: onChangeEmail) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Назад")
                        .font(.system(size: 14, weight: .medium))
                }
                .foregroundStyle(NXColor.textSecondary)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .disabled(isBusy)

            Spacer()

            Text("Шаг 2 из 2")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(NXColor.accent)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(NXColor.accentSoft, in: Capsule())
        }
    }

    private var hero: some View {
        ZStack {
            Circle()
                .fill(NXColor.accent.opacity(0.10))
                .frame(width: 92, height: 92)
                .blur(radius: 14)

            NexusMark(size: 64)
        }
        .frame(width: 92, height: 92)
    }

    // MARK: Адрес

    private var emailPill: some View {
        Button(action: onChangeEmail) {
            HStack(spacing: 11) {
                Image(systemName: "envelope.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .frame(width: 30, height: 30)
                    .background(NXColor.accentSoft, in: Circle())

                VStack(alignment: .leading, spacing: 1) {
                    Text("Код отправлен на")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(NXColor.textTertiary)
                    Text(pending?.email ?? "")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 6)

                Text("Изменить")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(NXColor.hairline, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .accessibilityHint("Вернуться и указать другой адрес")
    }

    // MARK: Статус и таймеры

    private var statusRow: some View {
        HStack(alignment: .top, spacing: 6) {
            statusContent
            Spacer(minLength: 8)
            expiryLabel
        }
        .frame(minHeight: 20, alignment: .leading)
        .animation(NXMotion.enabled(NXMotion.gentle), value: status)
    }

    @ViewBuilder
    private var statusContent: some View {
        switch status {
        case .idle:
            Text("Введите код из письма")
                .foregroundStyle(NXColor.textTertiary)
        case .submitting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).tint(NXColor.accent)
                Text("Проверяем код…")
            }
            .foregroundStyle(NXColor.textSecondary)
        case .invalidCode:
            label("exclamationmark.circle.fill", "Неверный код. Попробуйте ещё раз.", NXColor.danger)
        case .network:
            HStack(spacing: 6) {
                label("wifi.exclamationmark", "Нет связи с сервером.", NXColor.warning)
                Button("Повторить") { submit() }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .buttonStyle(.plain)
            }
        case .expired:
            label("clock.badge.xmark", "Срок действия кода истёк.", NXColor.warning)
        case .locked:
            label("hand.raised.fill", "Слишком много попыток. Запросите новый код.", NXColor.danger)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                label("xmark.octagon.fill", message, NXColor.danger)
                Button("Начать заново") { onChangeEmail() }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                    .buttonStyle(.plain)
            }
        case .verified:
            label("checkmark.circle.fill", "Готово", NXColor.online)
        }
    }

    private func label(_ icon: String, _ text: String, _ color: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .padding(.top, 1)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12.5))
        .foregroundStyle(color)
    }

    @ViewBuilder
    private var expiryLabel: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = expiryRemaining(at: context.date)
            if left > 0 {
                Text(clock(left))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(left < 60 ? NXColor.warning : NXColor.textTertiary)
                    .monospacedDigit()
            } else {
                Text("истёк")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(NXColor.warning)
            }
        }
    }

    // MARK: Повторная отправка

    private var resendRow: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let wait = resendRemaining(at: context.date)
            let justSent = resentAt.map { context.date.timeIntervalSince($0) < 4 } ?? false

            VStack(spacing: 8) {
                if justSent && wait > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Код отправлен повторно")
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(NXColor.online)
                    .transition(.opacity)
                }

                Button {
                    resend()
                } label: {
                    HStack(spacing: 7) {
                        if isBusy {
                            ProgressView().controlSize(.small).tint(NXColor.accent)
                        }
                        Text(wait > 0
                             ? "Отправить снова через \(clock(wait))"
                             : "Отправить код снова")
                            .font(.system(size: 14.5, weight: .semibold))
                    }
                    .foregroundStyle(wait > 0 || isBusy ? NXColor.textTertiary : NXColor.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(wait > 0 ? Color.clear : NXColor.accentSoft)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(wait > 0 ? NXColor.hairline : NXColor.accent.opacity(0.35),
                                    lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
                .disabled(wait > 0 || isBusy)
                .animation(NXMotion.enabled(NXMotion.quick), value: wait > 0)
            }
        }
    }

    private var footnote: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "lock.shield")
                .font(.system(size: 13))
                .foregroundStyle(NXColor.textTertiary)
            Text("Никому не сообщайте код — сотрудники NEXUS никогда его не спрашивают. Если письма нет, проверьте папку «Спам».")
                .font(.system(size: 12))
                .foregroundStyle(NXColor.textTertiary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Действия

    private var isExpired: Bool {
        guard let pending else { return false }
        return pending.expiresAt <= Date()
    }

    private func expiryRemaining(at date: Date) -> Int {
        guard let pending else { return 0 }
        return max(0, Int(pending.expiresAt.timeIntervalSince(date).rounded(.up)))
    }

    private func resendRemaining(at date: Date) -> Int {
        guard let pending else { return 0 }
        return max(0, Int(pending.resendAvailableAt.timeIntervalSince(date).rounded(.up)))
    }

    private func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func submit() {
        guard code.count == 6, status != .submitting, status != .verified else { return }
        status = .submitting
        Task {
            let outcome = await session.verifyRegistration(code: code)
            switch outcome {
            case .verified:
                status = .verified
                Haptics.success()
            case .invalidCode:
                // Код остаётся на экране призраком: человек видит, что ввёл,
                // и первая же цифра начинает новый ввод.
                ghost = code
                code = ""
                status = .invalidCode
                Haptics.error()
                shakeNow()
            case .expired:
                status = .expired
                Haptics.error()
            case .locked:
                status = .locked
                Haptics.error()
            case .network:
                status = .network
                Haptics.error()
            case .failed(let message):
                status = .failed(message)
                Haptics.error()
            }
        }
    }

    private func resend() {
        guard resendRemaining(at: Date()) == 0, !isBusy else { return }
        status = .submitting
        Task {
            let failure = await session.resendRegistrationCode()
            if let failure {
                status = .failed(failure)
                Haptics.error()
                return
            }
            ghost = ""
            code = ""
            status = .idle
            resentAt = Date()
            Haptics.success()
            focused = true
        }
    }

    private func shakeNow() {
        guard !reduceMotion else { return }
        withAnimation(.linear(duration: 0.05).repeatCount(5, autoreverses: true)) {
            shake = 9
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            withAnimation(.easeOut(duration: 0.1)) { shake = 0 }
        }
    }
}
