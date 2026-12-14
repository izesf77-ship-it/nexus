//
//  DiagnosticsScreen.swift
//  NexusAndroid
//
//  Скрытый экран «Диагностика» для Android (тройной тап по вкладке «Чаты» в
//  RootView.swift). Тот же локальный журнал NexusDiagnostics, что и на iOS:
//  кольцо 2000 записей / 5 МБ / 7 суток, переживает перезапуск; сеть экран не
//  трогает, «Экспорт» отдаёт текст в системный share sheet, «Копировать» — в
//  буфер обмена, «Очистить» спрашивает подтверждение. Автоотправки нет.
//

import Foundation
import SwiftUI
import NexusCore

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
    /// Закрытие передаёт оболочка: экран открыт `.sheet`-ом из RootView, а
    /// `@Environment(\.dismiss)` в SkipUI ведёт себя неодинаково на версиях.
    var onClose: () -> Void = {}

    @Environment(\.nx) var p

    @State private var filter: NexusDiagnosticFilter = .all
    @State private var rows: [DiagnosticsRowModel] = []
    @State private var status = NexusDiagnosticsStatus()
    @State private var copied = false
    @State private var confirmClear = false
    @State private var exportText = ""

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        statusCard
                        filterBar
                        actions
                        eventList
                        footer
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
        }
        .nxThemed()
        .task {
            configure()
            reload()
            // Локальный буфер перечитывается раз в секунду; сетевых запросов
            // нет. Задача отменяется при закрытии экрана.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                reload()
            }
        }
        .alert("Очистить журнал диагностики?", isPresented: $confirmClear) {
            Button("Очистить", role: .destructive) {
                NexusDiagnostics.clear()
                reload()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Записи журнала будут удалены с этого устройства. Отменить действие нельзя.")
        }
    }

    // MARK: - Шапка

    private var header: some View {
        HStack(spacing: 12) {
            Text("Диагностика")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(p.text)
            Spacer(minLength: 0)
            Button {
                onClose()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Закрыть")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(p.textSecondary)
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background(p.card, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    // MARK: - Состояние

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.accent)
                Text("Состояние")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(p.text)
                Spacer(minLength: 0)
                Text("только на устройстве")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textTertiary)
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
        .background(p.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(p.hairline, lineWidth: 1)
        }
    }

    private func statusRow(_ label: String, _ value: String, danger: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(p.textSecondary)
                .frame(width: 124, alignment: .leading)
            Text(value)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(danger ? p.danger : p.text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func statusChip(_ label: String, _ value: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(p.textTertiary)
            Text(value)
                .font(.system(size: 11))
                .foregroundStyle(ok ? p.online : p.textSecondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(p.field, in: Capsule())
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
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(filter == item ? p.accentText : p.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(filter == item ? p.accentSolid : p.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 1)
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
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
                                tint: p.accent)
                }
                .buttonStyle(.plain)

                ShareLink(item: exportText) {
                    actionLabel("Экспорт", systemImage: "square.and.arrow.up", tint: p.accent)
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                Button {
                    confirmClear = true
                } label: {
                    actionLabel("Очистить", systemImage: "trash", tint: p.danger)
                }
                .buttonStyle(.plain)

                Button {
                    reload()
                } label: {
                    actionLabel("Обновить", systemImage: "arrow.clockwise", tint: p.text)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func actionLabel(_ title: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity)
        .frame(height: 42)
        .background(p.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(p.hairline, lineWidth: 1)
        }
    }

    // MARK: - События

    private var eventList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("События")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(p.text)
                Spacer(minLength: 0)
                Text("\(rows.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textTertiary)
            }

            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 26))
                        .foregroundStyle(p.textTertiary)
                    Text("Пока нет записей. События звонков, E2EE, сообщений и сети появятся здесь.")
                        .font(.system(size: 13))
                        .foregroundStyle(p.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .padding(.horizontal, 16)
                .background(p.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(p.textTertiary)
                levelBadge(row.level)
                Text(row.categoryTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(p.textSecondary)
                Spacer(minLength: 0)
                Text(row.result)
                    .font(.system(size: 11))
                    .foregroundStyle(levelColor(row.level))
                    .lineLimit(1)
            }
            Text(row.code)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(p.text)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            if !row.title.isEmpty {
                Text(row.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.textSecondary)
            }
            if !row.fields.isEmpty {
                Text(row.fields.joined(separator: "  "))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(p.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(p.hairline, lineWidth: 1)
        }
    }

    private func levelColor(_ level: NexusDiagnosticLevel) -> Color {
        switch level {
        case .info: return p.textTertiary
        case .warn: return p.accent
        case .error: return p.danger
        }
    }

    private func levelBadge(_ level: NexusDiagnosticLevel) -> some View {
        let tint = levelColor(level)
        return Text(level.title)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private var footer: some View {
        Text("Журнал хранится только на этом устройстве: до 2000 записей, 5 МБ, 7 суток. Автоматической отправки нет; копирование и экспорт — только по вашему действию. Ключи, конверты и тексты сообщений в журнал не попадают.")
            .font(.system(size: 11))
            .foregroundStyle(p.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Данные

    private func configure() {
        NexusDiagnostics.configure(
            appVersion: NXBuildInfo.version,
            build: "",
            platform: "Android",
            apiBase: NexusConfig.apiURL.absoluteString)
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
