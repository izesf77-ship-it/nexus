//
//  Restrictions.swift
//  NEXUS
//
//  Ограничения не прячутся. Человек видит уровень, причину, конкретные числа
//  лимитов и может подать апелляцию — иначе «не отправляется» выглядит как
//  поломка приложения, а не как решение модератора.
//

import SwiftUI

struct RestrictionsView: View {
    @EnvironmentObject private var session: AppSession

    @State private var appealText = ""
    @State private var appealSent = false
    @FocusState private var writing: Bool

    private var restrictions: APIRestrictions? { session.restrictions }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                levelCard

                if let restrictions {
                    limitsCard(restrictions)
                    appealCard(restrictions)
                }

                Text("Уровень пересматривается автоматически: старые нарушения перестают учитываться, а новый аккаунт со временем становится обычным.")
                    .font(.system(size: 12))
                    .foregroundStyle(NXColor.textTertiary)
                    .lineSpacing(2)
                    .padding(.horizontal, 4)
            }
            .padding(NXMetric.screenPadding)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(NXColor.bg.ignoresSafeArea())
        .navigationTitle("Ограничения")
        .navigationBarTitleDisplayMode(.inline)
        .task { await session.refreshRestrictions() }
    }

    // MARK: Уровень

    private var levelCard: some View {
        NXCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    NXIconTile(systemName: levelIcon, tint: levelTint, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(levelTitle)
                            .font(NXFont.bodyMedium)
                            .foregroundStyle(NXColor.text)
                        Text(session.restrictionsSummary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                }

                if let reason = restrictions?.reason, !reason.isEmpty {
                    Text(reason)
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let until = restrictions?.restrictedUntil,
                   let date = DateParsing.date(from: until) {
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.system(size: 12))
                        Text("До \(NXDate.full(date))")
                            .font(.system(size: 12.5))
                    }
                    .foregroundStyle(NXColor.textTertiary)
                }
            }
        }
    }

    private var levelIcon: String {
        switch restrictions?.level ?? "" {
        case "blocked": return "xmark.shield"
        case "restricted": return "exclamationmark.shield"
        case "new": return "sparkles"
        default: return "checkmark.shield"
        }
    }

    private var levelTint: Color {
        switch restrictions?.level ?? "" {
        case "blocked": return NXColor.danger
        case "restricted": return NXColor.warning
        case "new": return NXColor.accent
        default: return NXColor.online
        }
    }

    private var levelTitle: String {
        switch restrictions?.level ?? "" {
        case "blocked": return "Аккаунт заблокирован"
        case "restricted": return "Действуют ограничения"
        case "new": return "Новый аккаунт"
        default: return "Ограничений нет"
        }
    }

    // MARK: Лимиты

    private func limitsCard(_ restrictions: APIRestrictions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: "Что это значит на практике")

            NXCard(padding: 0) {
                VStack(spacing: 0) {
                    limitRow("Сообщений в минуту", restrictions.limits.messagesPerMinute)
                    NXDivider(leading: 16)
                    limitRow("Сообщений в час", restrictions.limits.messagesPerHour)
                    NXDivider(leading: 16)
                    limitRow("Сообщений в сутки", restrictions.limits.messagesPerDay)
                    NXDivider(leading: 16)
                    limitRow("Новых диалогов в сутки", restrictions.limits.newChatsPerDay)
                    NXDivider(leading: 16)
                    limitRow("Жалоб в сутки", restrictions.limits.reportsPerDay)
                }
            }
        }
    }

    private func limitRow(_ title: String, _ value: Int) -> some View {
        HStack {
            Text(title)
                .font(NXFont.body)
                .foregroundStyle(NXColor.text)
            Spacer(minLength: 12)
            Text(value > 0 ? "\(value)" : "нет")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(value > 0 ? NXColor.textSecondary : NXColor.danger)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    // MARK: Апелляция

    @ViewBuilder
    private func appealCard(_ restrictions: APIRestrictions) -> some View {
        if let appeal = restrictions.appeal {
            NXCard {
                HStack(spacing: 12) {
                    NXIconTile(systemName: "paperplane", tint: NXColor.accent, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Апелляция отправлена")
                            .font(NXFont.bodyMedium)
                            .foregroundStyle(NXColor.text)
                        Text("Рассматривается · \(shortDate(appeal.createdAt))")
                            .font(.system(size: 12.5))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                }
            }
        } else if restrictions.appealable {
            VStack(alignment: .leading, spacing: 8) {
                NXSectionHeader(title: "Апелляция")

                NXCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Объясните, почему ограничение стоит пересмотреть. Текст увидит только модератор.")
                            .font(NXFont.caption)
                            .foregroundStyle(NXColor.textSecondary)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)

                        ZStack(alignment: .topLeading) {
                            if appealText.isEmpty {
                                Text("Что произошло")
                                    .font(NXFont.body)
                                    .foregroundStyle(NXColor.textTertiary)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                            TextEditor(text: $appealText)
                                .font(NXFont.body)
                                .foregroundStyle(NXColor.text)
                                .scrollContentBackground(.hidden)
                                .frame(minHeight: 96)
                                .focused($writing)
                                .onChange(of: appealText) { _, value in
                                    if value.count > 2000 {
                                        appealText = String(value.prefix(2000))
                                    }
                                }
                        }
                        .padding(8)
                        .background(NXColor.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                        if appealSent {
                            Text("Апелляция принята. Ответ придёт в этот аккаунт.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(NXColor.online)
                        }

                        Button {
                            Task {
                                writing = false
                                appealSent = await session.submitAppeal(
                                    text: appealText.trimmingCharacters(in: .whitespacesAndNewlines))
                                if appealSent { appealText = "" }
                            }
                        } label: {
                            ZStack {
                                if session.isWorking {
                                    ProgressView().tint(.white)
                                } else {
                                    Text("Отправить апелляцию")
                                }
                            }
                        }
                        .buttonStyle(NXPrimaryButtonStyle(enabled: canAppeal))
                        .disabled(!canAppeal || session.isWorking)
                    }
                }
            }
        }
    }

    private var canAppeal: Bool {
        !appealText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func shortDate(_ value: String) -> String {
        guard let date = DateParsing.date(from: value) else { return "" }
        return NXDate.full(date)
    }
}
