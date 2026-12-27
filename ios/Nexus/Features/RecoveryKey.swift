//
//  RecoveryKey.swift
//  NEXUS
//
//  Ключ восстановления — единственный секрет, который пользователь обязан
//  сохранить сам. Приложение показывает его на отдельном экране, не закрывает
//  по таймеру, даёт скопировать и выгрузить в Files и требует осознанного
//  подтверждения. Ключ хранится в Keychain (ThisDeviceOnly), чтобы его можно
//  было показать повторно из настроек; в логи и на сервер он не попадает.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers
import LocalAuthentication

// MARK: - Хранилище

enum RecoveryKeyStore {
    private static let tag = "recoveryKey"
    private static let userTag = "recoveryKey.user"

    /// Ключ привязан к username: после входа в другой аккаунт старый ключ
    /// нельзя показывать как действующий.
    static func save(_ key: String, username: String) {
        do {
            try KeychainStore.saveVerified(Data(key.utf8), for: tag)
            try KeychainStore.saveVerified(Data(username.utf8), for: userTag)
        } catch {
            NexusLog.error("recovery key not persisted: \(error.localizedDescription)")
        }
    }

    static func load(username: String) -> String? {
        guard let userData = KeychainStore.load(userTag),
              let storedUser = String(data: userData, encoding: .utf8),
              storedUser == username,
              let data = KeychainStore.load(tag)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hasKey(for username: String) -> Bool {
        load(username: username) != nil
    }

    static func delete() {
        KeychainStore.delete(tag)
        KeychainStore.delete(userTag)
    }
}

// MARK: - Файл

enum RecoveryKeyFile {
    static let filename = "NEXUS_Recovery_Key.txt"

    /// В файл попадает только то, что нужно человеку. Ни access token, ни
    /// refresh token, ни ключи MLS сюда не добавляются.
    static func contents(username: String, key: String, createdAt: Date) -> String {
        let date = NXDate.full(createdAt)
        return """
        NEXUS — ключ восстановления аккаунта
        ====================================

        Username:     @\(username)
        Recovery key: \(key)
        Создан:       \(date)

        Что это
        -------
        Это единственный способ вернуть доступ к аккаунту, если телефон
        потеряется, сломается или приложение будет удалено.

        Как хранить
        -----------
        • В менеджере паролей (1Password, Bitwarden, Keychain) — как пароль.
        • Или распечатанным в надёжном месте.
        • Не отправляйте файл в мессенджеры и не храните в открытых облаках.

        Предупреждение
        --------------
        Любой, у кого есть этот ключ, получит доступ к аккаунту.
        NEXUS никогда не попросит прислать ключ в поддержку.

        Файл создан приложением NEXUS \(BuildStamp.version) (\(BuildStamp.build)).
        """
    }
}

struct RecoveryKeyDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }

    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

// MARK: - Биометрия

enum NXBiometrics {
    /// Возвращает true, если владелец подтвердил личность. На устройстве без
    /// пароля/биометрии не блокирует доступ навсегда.
    static func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return true
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication,
                                                    localizedReason: reason)
        } catch {
            return false
        }
    }
}

// MARK: - Экран

struct RecoveryKeyView: View {
    let key: String
    let username: String
    var readOnly: Bool = false
    var onFinish: () -> Void
    /// Ждёт вход, начатый после подтверждения кода. Возвращает текст ошибки
    /// или nil. Если не задан, экран закрывается сразу.
    var onContinue: (() async -> String?)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var confirmed = false
    @State private var showExporter = false
    @State private var showRiskDialog = false
    @State private var copied = false
    @State private var shareURL: URL?
    @State private var appeared = false
    @State private var finishing = false
    @State private var continueError: String?

    private var groupedKey: String {
        stride(from: 0, to: key.count, by: 4).map { offset in
            let start = key.index(key.startIndex, offsetBy: offset)
            let end = key.index(start, offsetBy: min(4, key.count - offset))
            return String(key[start..<end])
        }.joined(separator: " ")
    }

    private var fileText: String {
        RecoveryKeyFile.contents(username: username, key: key, createdAt: Date())
    }

    var body: some View {
        ZStack {
            NXColor.bg.ignoresSafeArea()

            // Мягкое свечение сверху: экран не должен выглядеть как форма.
            RadialGradient(colors: [NXColor.accent.opacity(0.18), .clear],
                           center: .top, startRadius: 10, endRadius: 380)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            ScrollView {
                VStack(spacing: 22) {
                    header
                    keyCard
                    actions
                    warning
                    if !readOnly { confirmation }
                    footer
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 18)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
        }
        .interactiveDismissDisabled(!readOnly)
        .fileExporter(isPresented: $showExporter,
                      document: RecoveryKeyDocument(text: fileText),
                      contentType: .plainText,
                      defaultFilename: RecoveryKeyFile.filename) { result in
            if case .success = result {
                confirmed = true
                Haptics.success()
            }
        }
        .confirmationDialog("Закрыть без сохранения?",
                            isPresented: $showRiskDialog,
                            titleVisibility: .visible) {
            Button("Сохранить сейчас", role: .cancel) {}
            Button("Продолжить без сохранения", role: .destructive) {
                NXSettings.recoveryConfirmed = false
                finish()
            }
        } message: {
            Text("Без сохранённого ключа аккаунт не вернуть: сервер не сможет открыть вашу копию ключа. Пока приложение установлено, ключ можно посмотреть в настройках.")
        }
        .onAppear {
            prepareShareFile()
            guard !reduceMotion else { appeared = true; return }
            withAnimation(.easeOut(duration: 0.45)) { appeared = true }
        }
    }

    // MARK: Части

    private var header: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(NXColor.accentSoft)
                    .frame(width: 96, height: 96)
                Circle()
                    .stroke(NXColor.accent.opacity(0.2), lineWidth: 1)
                    .frame(width: 96, height: 96)
                Image(systemName: "key.horizontal.fill")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(NXColor.accent)
            }
            .scaleEffect(appeared ? 1 : 0.86)
            .opacity(appeared ? 1 : 0)

            VStack(spacing: 7) {
                Text(readOnly ? "Ваш ключ восстановления" : "Сохраните ключ")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(NXColor.text)

                Text(readOnly
                     ? "Он всё ещё нужен, чтобы вернуть аккаунт на новом устройстве."
                     : "Это единственный способ вернуть аккаунт, если телефон потеряется. Ключ показывается один раз — сохраните его сейчас.")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .frame(maxWidth: 330)
            }
        }
    }

    private var keyCard: some View {
        VStack(spacing: 14) {
            Text("RECOVERY KEY")
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(1.6)
                .foregroundStyle(NXColor.textTertiary)

            Text(groupedKey)
                .font(.system(size: 19, weight: .medium, design: .monospaced))
                .foregroundStyle(NXColor.text)
                .multilineTextAlignment(.center)
                .lineSpacing(8)
                .textSelection(.enabled)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 4)

            Text("@\(username)")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
        }
        .padding(.vertical, 22)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                .stroke(NXColor.accent.opacity(0.22), lineWidth: 1)
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                actionButton(icon: copied ? "checkmark" : "doc.on.doc",
                             title: copied ? "Скопировано" : "Копировать",
                             tint: NXColor.accent) {
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: key]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                    copied = true
                    Haptics.success()
                    Task {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        copied = false
                    }
                }

                actionButton(icon: "folder.badge.plus",
                             title: "В Файлы",
                             tint: NXColor.accent) {
                    showExporter = true
                }
            }

            if let shareURL {
                ShareLink(item: shareURL) {
                    HStack(spacing: 8) {
                        Image(systemName: "square.and.arrow.up")
                        Text("Поделиться файлом")
                    }
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(NXColor.field, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                }
            }
        }
    }

    private func actionButton(icon: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var warning: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 18))
                .foregroundStyle(NXColor.warning)

            VStack(alignment: .leading, spacing: 4) {
                Text("Файл содержит секрет")
                    .font(NXFont.captionMedium)
                    .foregroundStyle(NXColor.text)
                Text("Кто угодно с этим ключом получит доступ к аккаунту. Не отправляйте файл в чаты и не храните его в открытых облачных папках.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(NXColor.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NXColor.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var confirmation: some View {
        VStack(spacing: 14) {
            Button {
                confirmed.toggle()
                Haptics.tap()
            } label: {
                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: confirmed ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 21))
                        .foregroundStyle(confirmed ? NXColor.accent : NXColor.textTertiary)

                    Text("Я сохранил ключ в надёжном месте и понимаю, что без него аккаунт не восстановить.")
                        .font(.system(size: 14))
                        .foregroundStyle(NXColor.text)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(confirmed ? NXColor.accent.opacity(0.4) : NXColor.separator, lineWidth: 1)
                }
            }
            .buttonStyle(.plain)

            Button {
                NXSettings.recoveryConfirmed = true
                Haptics.success()
                finish()
            } label: {
                HStack(spacing: 8) {
                    if finishing {
                        ProgressView().controlSize(.small).tint(.white)
                    }
                    Text(finishing ? "Входим…" : "Продолжить")
                }
            }
            .buttonStyle(NXPrimaryButtonStyle(enabled: confirmed && !finishing))
            .disabled(!confirmed || finishing)

            if let continueError {
                Text(continueError)
                    .font(.system(size: 12.5))
                    .foregroundStyle(NXColor.danger)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button("Напомнить позже") {
                showRiskDialog = true
            }
            .font(NXFont.caption)
            .foregroundStyle(NXColor.textSecondary)
            .padding(.top, 2)
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if readOnly {
                Button("Готово") { finish() }
                    .buttonStyle(NXPrimaryButtonStyle())
            }

            Text("Сам ключ остаётся на устройстве. Сервер хранит только зашифрованную копию ключа аккаунта — без этого ключа её не открыть.")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
        }
    }

    private func finish() {
        guard !finishing else { return }
        if readOnly {
            prepareShareFile()
            onFinish()
            dismiss()
            return
        }
        finishing = true
        continueError = nil
        Task {
            // Сначала доводим вход до конца: закрывать экран раньше — значит
            // показать за ним OTP, хотя аккаунт уже создан.
            if let onContinue, let message = await onContinue() {
                continueError = message
                finishing = false
                Haptics.error()
                return
            }
            prepareShareFile()
            onFinish()
        }
    }

    /// Готовим файл для ShareLink заранее: share sheet должен открыться сразу,
    /// без заметной паузы на запись.
    private func prepareShareFile() {
        guard shareURL == nil else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(RecoveryKeyFile.filename)
        do {
            try Data(fileText.utf8).write(to: url, options: .atomic)
            shareURL = url
        } catch {
            NexusLog.error("recovery share file: \(error.localizedDescription)")
        }
    }
}
