import Foundation
import SwiftUI
import NexusCore

struct NXPanel<Content: View>: View {
    @Environment(\.nx) private var p
    let title: String
    let close: () -> Void
    let content: Content

    init(_ title: String, close: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.close = close
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                NXCircleAction(symbol: "chevron.left", label: "Закрыть", action: close)
                Text(title).font(p.font(17, weight: .semibold)).foregroundStyle(p.text)
                    .lineLimit(1).minimumScaleFactor(0.75).frame(maxWidth: .infinity)
                Color.clear.frame(width: 44, height: 44)
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content }
                    .font(.system(size: 15))
                    .foregroundStyle(p.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(p.bg.ignoresSafeArea())
    }
}

extension View {
    func accountCard(_ palette: NXPalette) -> some View {
        padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct NXChoice: View {
    @Environment(\.nx) private var p
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(p.text)
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? p.accent : p.textSecondary)
            }
            .accountCard(p)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(selected ? "\(title), выбрано" : title))
    }
}

struct NXDevicesScreen: View {
    let session: Session
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var selected: String?
    @State private var busy = false
    @State private var notice: String?

    var body: some View {
        NXPanel("Устройства", close: onClose) {
            Text("Отзовите доступ у устройств, которыми больше не пользуетесь.")
                .foregroundStyle(p.textSecondary)
            if let notice { Text(notice) }
            if session.deviceListFailed {
                Button("Не удалось обновить список. Повторить") { Task { await session.loadDevices() } }
                    .foregroundStyle(p.accent)
            } else if session.devices.isEmpty {
                ProgressView().tint(p.accent)
            }
            ForEach(session.devices) { device in
                VStack(alignment: .leading, spacing: 10) {
                    Text(device.name).font(.system(size: 16, weight: .semibold))
                    Text("\(device.platform) · …\(String(device.id.suffix(6)))")
                        .foregroundStyle(p.textSecondary)
                    if device.isRevoked {
                        Text("Доступ отозван").foregroundStyle(p.textSecondary)
                    } else if device.id == session.currentDeviceID {
                        Text("Это устройство").foregroundStyle(p.accent)
                    } else if selected == device.id {
                        Text("Завершить сеанс на этом устройстве? Чтобы войти снова, понадобится ключ восстановления.")
                        if busy {
                            ProgressView()
                        } else {
                            HStack {
                                Button("Отмена") { selected = nil }.foregroundStyle(p.accent)
                                Spacer()
                                Button("Завершить сеанс") { Task { await revoke(device) } }.foregroundStyle(p.danger)
                            }.frame(minHeight: 44)
                        }
                    } else {
                        Button("Отозвать доступ") { selected = device.id; notice = nil }
                            .foregroundStyle(p.danger).disabled(busy)
                    }
                }
                .accountCard(p)
            }
        }
        .task { await session.loadDevices() }
    }

    @MainActor private func revoke(_ device: APIDevice) async {
        guard !busy, selected == device.id else { return }
        busy = true
        defer { busy = false; selected = nil }
        do {
            try await session.revokeOtherDevice(device)
            notice = "Доступ отозван"
        } catch { notice = "Не удалось отозвать доступ. Обновите список устройств." }
    }
}

struct NXEmailScreen: View {
    let session: Session
    @Binding var status: APIEmailStatus?
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var email = ""
    @State private var code = ""
    @State private var pendingID: String?
    @State private var masked = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmed = false
    @State private var remaining = 0
    @State private var deadline: Date?
    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var canStart: Bool {
        !busy && NXEmailAddress.valid(address) && address != status?.email.lowercased()
    }

    var body: some View {
        NXPanel("Email", close: onClose) {
            if let status {
                VStack(alignment: .leading, spacing: 6) {
                    Text(status.email.isEmpty ? "Почта не привязана" : status.email)
                        .font(.system(size: 16, weight: .semibold))
                    if !status.email.isEmpty {
                        Text(status.verified ? "Подтверждён" : "Не подтверждён").foregroundStyle(p.textSecondary)
                    }
                }.accountCard(p)
                Text("Email нужен, чтобы подтвердить адрес и вернуть доступ. Собеседники его не видят — только username.")
                    .font(.caption).foregroundStyle(p.textSecondary)
            }
            if let problem { Text(problem).foregroundStyle(p.danger) }
            if confirmed { Text("Адрес подтверждён").foregroundStyle(p.accent) }
            if busy { ProgressView().tint(p.accent) }
            if let id = pendingID {
                Text("Подтверждение").font(.headline)
                Text("Код отправлен на \(masked).")
                TextField("Шесть цифр", text: $code)
                    .keyboardType(.numberPad)
                    .onChange(of: code) { _, value in
                        let cleaned = OTPCode.normalize(value)
                        if cleaned != value { code = cleaned }
                    }
                    .accountCard(p)
                NXAuthButton(title: "Подтвердить", enabled: !busy && code.count == 6) {
                    Task { await perform(.confirm(id)) }
                }
                Button(remaining > 0 ? "Повторить через \(remaining) с" : "Отправить код ещё раз") {
                    Task { await perform(.resend(id)) }
                }.disabled(busy || remaining > 0)
                Button("Отмена") {
                    pendingID = nil
                    code = ""
                    problem = nil
                }.disabled(busy)
            } else if status != nil {
                Text("Новый адрес").font(.headline)
                TextField("you@example.com", text: $email)
                    .textInputAutocapitalization(.never).autocorrectionDisabled(true)
                    .keyboardType(.emailAddress).accountCard(p)
                    .disabled(busy)
                NXAuthButton(title: "Отправить код", enabled: canStart) {
                    Task { await perform(.start) }
                }
            }
            if !busy && (status == nil || problem != nil) {
                Button("Обновить статус") { Task { await perform(.refresh) } }.foregroundStyle(p.accent)
            }
        }
        .task { await perform(.refresh) }
        .task(id: deadline) {
            guard let end = deadline else { return }
            while !Task.isCancelled && deadline == end {
                remaining = max(0, Int(ceil(end.timeIntervalSinceNow)))
                if remaining == 0 { return }
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }

    private enum Action { case refresh, start, resend(String), confirm(String) }

    @MainActor private func perform(_ action: Action) async {
        guard !busy else { return }
        busy = true
        problem = nil
        confirmed = false
        defer { busy = false }
        do {
            switch action {
            case .refresh:
                let fresh = try await session.api.emailStatus()
                status = fresh
                pendingID = fresh.pendingChange?.changeId
                masked = fresh.pendingChange?.emailMasked ?? ""
                code = ""
            case .start:
                show(try await session.api.startEmailChange(email: address))
            case .resend(let id):
                show(try await session.api.resendEmailChange(changeId: id))
            case .confirm(let id):
                guard OTPCode.normalize(code).count == 6 else { return }
                status = try await session.api.confirmEmailChange(changeId: id, code: code)
                pendingID = nil
                code = ""
                email = ""
                confirmed = true
            }
        } catch {
            problem = (error as? APIError)?.errorDescription ?? "Не удалось обновить почту. Проверьте подключение и статус адреса."
        }
    }

    private func show(_ change: APIEmailChangeStart) {
        pendingID = change.changeId
        masked = change.emailMasked
        remaining = max(0, change.resendAfter)
        deadline = Date().addingTimeInterval(Double(remaining))
        code = ""
    }
}
