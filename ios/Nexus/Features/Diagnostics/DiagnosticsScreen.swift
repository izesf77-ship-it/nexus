//
//  DiagnosticsScreen.swift
//  NEXUS
//
//  Скрытый экран «Диагностика». Открывается только тройным тапом по вкладке
//  «Чаты» (Shell.swift → NXTabBar): в обычной навигации его нет.
//
//  Показывает локальный журнал NexusDiagnostics (кольцо 2000 записей / 5 МБ /
//  7 суток, переживает перезапуск): карточку состояния, фильтры и события.
//  Сеть экран не трогает: «Копировать» кладёт текст в буфер, «Экспорт» отдаёт
//  его в системный share sheet, «Очистить» спрашивает подтверждение. Авто-
//  отправки наружу нет; в записях только безопасные поля и хешированные id.
//

import Foundation
import SwiftUI
import UIKit

/// Строка списка событий: запись + заранее отформатированное время и поля,
/// чтобы не создавать DateFormatter на каждую строку при перерисовке.
private struct DiagnosticsRowModel: Identifiable {
    let id: String
    let time: String
    let level: NexusDiagnosticLevel
    let categoryTitle: String
    let code: String
    let title: String
    let result: String
    let fields: [String]
}

struct DiagnosticsScreen: View {
    @Environment(\.dismiss) private var dismiss

    @State private var filter: NexusDiagnosticFilter = .all
    @State private var rows: [DiagnosticsRowModel] = []
    @State private var status = NexusDiagnosticsStatus()
    @State private var copied = false
    @State private var confirmClear = false
    @State private var exportText = ""

    var body: some View {
        NavigationStack {
            ZStack {
                NXColor.bg.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        statusCard
                        filterBar
                        actions
                        eventList
                        footer
                    }
                    .padding(.horizontal, NXMetric.screenPadding)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("Диагностика")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(NXColor.textSecondary)
                            .frame(width: 34, height: 34)
                            .background(NXColor.card, in: Circle())
                    }
                    .accessibilityLabel("Закрыть")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { reload() } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(NXColor.accent)
                            .frame(width: 34, height: 34)
                            .background(NXColor.card, in: Circle())
                    }
                    .accessibilityLabel("Обновить")
                }
            }
        }
        .task {
            configure()
            reload()
            // Пока экран открыт, раз в секунду перечитываем локальный буфер.
            // Сетевых запросов нет: это чтение памяти/файла на устройстве.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                reload()
            }
        }
        .confirmationDialog("Очистить журнал диагностики?",
                            isPresented: $confirmClear,
                            titleVisibility: .visible) {
            Button("Очистить", role: .destructive) {
                NexusDiagnostics.clear()
                reload()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Записи журнала будут удалены с этого устройства. Отменить действие нельзя.")
        }
    }

    // MARK: - Состояние

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(NXColor.accent)
                Text("Состояние")
                    .font(NXFont.headline)
                    .foregroundStyle(NXColor.text)
                Spacer(minLength: 0)
                Text("только на устройстве")
                    .font(NXFont.meta)
                    .foregroundStyle(NXColor.textTertiary)
            }
            statusRow("Версия", "\(display(status.appVersion)) (\(display(status.build)))")
            statusRow("Платформа", display(status.platform))
            statusRow("API", display(status.apiBase))
            HStack(spacing: 8) {
                statusChip("WS", wsLabel(status.wsState), ok: status.wsState == "connected")
                statusChip("Сессия", sessionLabel(status.sessionState), ok: status.sessionState == "signedIn")
            }
            statusRow("Последний звонок", status.lastCallShortID ?? "—")
            statusRow("MLS epoch", status.lastMLSEpoch ?? "—")
            statusRow("E2EE", e2eeLabel(status.e2eeState))
            statusRow("Этап handshake", status.lastHandshakeStage ?? "—")
            statusRow("Последняя ошибка", status.lastError ?? "—",
                      danger: status.lastError != nil)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }

    private func statusRow(_ label: String, _ value: String, danger: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
                .frame(width: 124, alignment: .leading)
            Text(value)
                .font(NXFont.captionMedium)
                .foregroundStyle(danger ? NXColor.danger : NXColor.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func statusChip(_ label: String, _ value: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(NXFont.meta)
                .foregroundStyle(NXColor.textTertiary)
            Text(value)
                .font(NXFont.meta)
                .foregroundStyle(ok ? NXColor.online : NXColor.textSecondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(NXColor.field, in: Capsule())
    }

    // MARK: - Фильтры и действия

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(NexusDiagnosticFilter.allCases) { item in
                    Button {
                        filter = item
                        reload()
                    } label: {
                        Text(item.title)
                            .font(NXFont.captionMedium)
                            .foregroundStyle(filter == item ? Color.white : NXColor.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(filter == item ? NXColor.accent : NXColor.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 1)
        }
    }

    private var actions: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8)],
                  spacing: 8) {
            Button {
                UIPasteboard.general.string = exportText
                copied = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    copied = false
                }
            } label: {
                actionLabel(copied ? "Скопировано" : "Копировать",
                            systemImage: copied ? "checkmark" : "doc.on.doc",
                            tint: NXColor.accent)
            }
            .buttonStyle(.plain)

            ShareLink(item: exportText) {
                actionLabel("Экспорт", systemImage: "square.and.arrow.up", tint: NXColor.accent)
            }
            .buttonStyle(.plain)

            Button {
                confirmClear = true
            } label: {
                actionLabel("Очистить", systemImage: "trash", tint: NXColor.danger)
            }
            .buttonStyle(.plain)

            Button {
                reload()
            } label: {
                actionLabel("Обновить", systemImage: "arrow.clockwise", tint: NXColor.text)
            }
            .buttonStyle(.plain)
        }
    }

    private func actionLabel(_ title: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
            Text(title)
                .font(NXFont.captionMedium)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity)
        .frame(height: 42)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }

    // MARK: - События

    private var eventList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("События")
                    .font(NXFont.headline)
                    .foregroundStyle(NXColor.text)
                Spacer(minLength: 0)
                Text("\(rows.count)")
                    .font(NXFont.meta)
                    .foregroundStyle(NXColor.textTertiary)
            }

            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(NXColor.textTertiary)
                    Text("Пока нет записей. События звонков, E2EE, сообщений и сети появятся здесь.")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .padding(.horizontal, 16)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(rows) { row in
                        eventRow(row)
                    }
                }
            }
        }
    }

    private func eventRow(_ row: DiagnosticsRowModel) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(row.time)
                    .font(NXFont.monoSmall)
                    .foregroundStyle(NXColor.textTertiary)
                levelBadge(row.level)
                Text(row.categoryTitle)
                    .font(NXFont.meta)
                    .foregroundStyle(NXColor.textSecondary)
                Spacer(minLength: 0)
                Text(row.result)
                    .font(NXFont.meta)
                    .foregroundStyle(row.level == .error ? NXColor.danger
                                     : (row.level == .warn ? NXColor.warning : NXColor.textTertiary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Text(row.code)
                .font(NXFont.monoSmall)
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            if !row.title.isEmpty {
                Text(row.title)
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
            }
            if !row.fields.isEmpty {
                Text(row.fields.joined(separator: "  "))
                    .font(NXFont.monoSmall)
                    .foregroundStyle(NXColor.textTertiary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }

    private func levelBadge(_ level: NexusDiagnosticLevel) -> some View {
        let tint: Color
        switch level {
        case .info: tint = NXColor.textSecondary
        case .warn: tint = NXColor.warning
        case .error: tint = NXColor.danger
        }
        return Text(level.title)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private var footer: some View {
        Text("Журнал хранится только на этом устройстве: до 2000 записей, 5 МБ, 7 суток. Автоматической отправки нет; копирование и экспорт — только по вашему действию. Ключи, конверты и тексты сообщений в журнал не попадают.")
            .font(NXFont.meta)
            .foregroundStyle(NXColor.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Данные

    private func configure() {
        NexusDiagnostics.configure(
            appVersion: BuildStamp.version,
            build: BuildStamp.build,
            platform: "iOS " + UIDevice.current.systemVersion,
            apiBase: BuildStamp.apiURL)
    }

    private func reload() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        let records = NexusDiagnostics.records(filter: filter)
        rows = records.map { record in
            DiagnosticsRowModel(
                id: record.id,
                time: formatter.string(from: record.time),
                level: record.level,
                categoryTitle: record.category.title,
                code: record.code,
                title: record.title,
                result: record.result,
                fields: record.fields.keys.sorted().map { key in
                    "\(key)=\(record.fields[key] ?? "")"
                })
        }
        status = NexusDiagnostics.status()
        exportText = NexusDiagnostics.exportText()
    }

    // MARK: - Подписи

    private func display(_ value: String) -> String {
        value.isEmpty ? "—" : value
    }

    private func wsLabel(_ token: String) -> String {
        switch token {
        case "connected": return "подключён"
        case "connecting": return "подключение"
        case "disconnected": return "отключён"
        case "reconnecting": return "переподключение"
        case "error": return "ошибка"
        default: return "—"
        }
    }

    private func sessionLabel(_ token: String) -> String {
        switch token {
        case "signedIn": return "вход выполнен"
        case "signedOut": return "выход"
        case "expired": return "истекла"
        case "offline": return "офлайн"
        default: return "—"
        }
    }

    private func e2eeLabel(_ token: String) -> String {
        switch token {
        case "gate_open": return "гейт открыт (подтверждён)"
        case "gate_closed": return "гейт закрыт"
        case "peer_verified": return "ключ собеседника подтверждён"
        case "sdk_ok": return "SDK подтвердил E2EE"
        case "sdk_failed": return "ошибка SDK"
        case "sdk_inactive": return "SDK неактивен"
        case "timed_out": return "таймаут handshake"
        case "key_unavailable": return "ключ недоступен"
        case "key_exported": return "ключ выведен"
        case "key_export_failed": return "ошибка вывода ключа"
        case "rotating": return "ротация ключа"
        case "rotated": return "ротация применена"
        case "rotation_failed": return "ошибка ротации"
        case "peer_rejected": return "NXEK собеседника отклонён"
        case "send_failed": return "NXEK не отправлен"
        default: return "—"
        }
    }
}
