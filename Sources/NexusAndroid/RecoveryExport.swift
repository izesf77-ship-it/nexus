import Foundation
import SwiftUI
import NexusCore

struct NXRecoveryExportButton: View {
    let username: String
    let keyText: String
    @Environment(\.nx) private var p
    @State private var warning = false
    @State private var failed = false

    var body: some View {
        VStack(spacing: 4) {
            Button("Сохранить в Файлы") { warning = true }
                .foregroundStyle(p.accent).frame(minHeight: 44)
                .disabled(username.isEmpty || keyText.isEmpty)
            if failed {
                Text("Не удалось открыть выбор файла.").font(.footnote).foregroundStyle(p.danger)
            }
        }
        .frame(maxWidth: .infinity)
        .confirmationDialog("Файл содержит секрет", isPresented: $warning, titleVisibility: .visible) {
            Button("Сохранить на устройстве") {
                guard let key = RecoveryKey.parse(keyText), !username.isEmpty else { failed = true; return }
                let document = """
                NEXUS — ключ восстановления аккаунта

                Username:     @\(username)
                Recovery key: \(key.text)

                Любой, у кого есть этот ключ, получит доступ к аккаунту.
                Храните файл в надёжном месте. Никому его не отправляйте.
                NEXUS никогда не попросит прислать ключ в поддержку.
                """
                failed = !AndroidBridge.saveRecoveryDocument(document)
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Файл содержит ключ в открытом виде. Любой, кто его прочитает, получит доступ к аккаунту. Выберите защищённое место на устройстве.")
        }
    }
}
