//
//  EmailSettings.swift
//  NEXUS
//
//  Смена email: код уходит на новый адрес, предупреждение — на старый.
//  Адрес не публичный идентификатор и показывается только владельцу.
//

import SwiftUI

struct EmailSettingsView: View {
    @EnvironmentObject private var session: AppSession

    @State private var newEmail = ""
    @State private var change: APIEmailChangeStart?
    @State private var code = ""
    @State private var resendDeadline: Date?
    @FocusState private var focus: Field?

    private enum Field { case email, code }

    private var cleanEmail: String {
        newEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var emailLooksValid: Bool {
        guard let at = cleanEmail.lastIndex(of: "@"), at != cleanEmail.startIndex else { return false }
        let domain = cleanEmail[cleanEmail.index(after: at)...]
        return domain.contains(".") && !domain.hasSuffix(".") && !cleanEmail.contains(" ")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                currentCard

                if let change {
                    otpCard(change)
                } else {
                    changeForm
                }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(NXColor.textTertiary)
                    Text("Email нужен, чтобы подтвердить адрес и вернуть доступ. Собеседники его не видят — только username.")
                        .font(.system(size: 12))
                        .foregroundStyle(NXColor.textTertiary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(NXColor.bg.ignoresSafeArea())
        .navigationTitle("Email")
        .navigationBarTitleDisplayMode(.inline)
        .task { await session.refreshEmailStatus() }
        .onChange(of: change?.changeId) { _, id in
            focus = id == nil ? .email : .code
        }
    }

    private var currentCard: some View {
        NXCard {
            HStack(spacing: 12) {
                NXIconTile(systemName: "envelope", size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.emailStatus?.email.isEmpty == false
                         ? (session.emailStatus?.email ?? "")
                         : "Email не привязан")
                        .font(NXFont.bodyMedium)
                        .foregroundStyle(NXColor.text)
                    if let status = session.emailStatus, status.verified {
                        Text("Подтверждён")
                            .font(.system(size: 12))
                            .foregroundStyle(NXColor.online)
                    } else if session.emailStatus != nil {
                        Text("Не подтверждён")
                            .font(.system(size: 12))
                            .foregroundStyle(NXColor.warning)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var changeForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            NXSectionHeader(title: "Новый адрес")

            TextField("you@example.com", text: $newEmail)
                .font(.system(size: 17))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .focused($focus, equals: .email)
                .padding(.horizontal, 16)
                .frame(height: NXMetric.fieldHeight)
                .background(NXColor.field, in: RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: NXMetric.controlRadius, style: .continuous)
                        .stroke(NXColor.separator, lineWidth: 1)
                }

            if let error = session.error {
                NXErrorBanner(message: error)
            }

            Button {
                Task {
                    if let started = await session.startEmailChange(email: cleanEmail) {
                        change = started
                        resendDeadline = Date().addingTimeInterval(Double(started.resendAfter))
                        code = ""
                    }
                }
            } label: {
                ZStack {
                    if session.isWorking {
                        ProgressView().tint(.white)
                    } else {
                        Text("Отправить код")
                    }
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(enabled: emailLooksValid))
            .disabled(!emailLooksValid || session.isWorking)
        }
    }

    private func otpCard(_ change: APIEmailChangeStart) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            NXSectionHeader(title: "Подтверждение")

            Text("Код отправлен на \(change.emailMasked).")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)

            TextField("000000", text: $code)
                .font(.system(size: 30, weight: .semibold, design: .monospaced))
                .multilineTextAlignment(.center)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .focused($focus, equals: .code)
                .padding(.horizontal, 16)
                .frame(height: 62)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(code.count == 6 ? NXColor.accent.opacity(0.5) : NXColor.separator, lineWidth: 1)
                }
                .onChange(of: code) { _, value in
                    let digits = value.filter { $0.isNumber }
                    if digits != value || digits.count > 6 {
                        code = String(digits.prefix(6))
                    }
                }

            if let error = session.error {
                NXErrorBanner(message: error)
            }

            Button {
                Task {
                    if await session.confirmEmailChange(changeId: change.changeId, code: code) {
                        self.change = nil
                        self.code = ""
                        self.newEmail = ""
                    }
                }
            } label: {
                ZStack {
                    if session.isWorking {
                        ProgressView().tint(.white)
                    } else {
                        Text("Подтвердить")
                    }
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(enabled: code.count == 6))
            .disabled(code.count != 6 || session.isWorking)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = remainingSeconds(at: context.date)
                Button {
                    Task {
                        if let resent = await session.resendEmailChange(changeId: change.changeId) {
                            resendDeadline = Date().addingTimeInterval(Double(resent.resendAfter))
                            code = ""
                        }
                    }
                } label: {
                    Text(remaining > 0
                         ? "Отправить снова через \(remaining) с"
                         : "Отправить код снова")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(remaining > 0 ? NXColor.textTertiary : NXColor.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                }
                .buttonStyle(.plain)
                .disabled(remaining > 0 || session.isWorking)
            }

            Button("Отмена") {
                self.change = nil
                self.code = ""
                session.error = nil
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(NXColor.textSecondary)
            .frame(maxWidth: .infinity)
        }
    }

    private func remainingSeconds(at date: Date) -> Int {
        guard let deadline = resendDeadline else { return 0 }
        return max(0, Int(deadline.timeIntervalSince(date).rounded(.up)))
    }
}
