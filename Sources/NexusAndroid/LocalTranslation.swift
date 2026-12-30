import SwiftUI
import Foundation
#if os(iOS)
import Translation
#endif

@available(iOS 18.0, *)
struct NXLocalTranslation: View {
    let source:String
    @Environment(\.dismiss) private var dismiss
    @State private var result = ""
    @State private var working = false
    @State private var failed = false
    @State private var request = ""
    #if os(iOS)
    @State private var config:TranslationSession.Configuration?
    #endif

    @Environment(\.nxTools) private var p
    @State private var direction = -1
    var body: some View {
        VStack(spacing: 12) {
            NXToolHeader(title: "Перевод") { dismiss() }
            NXToolTabs(titles: ["EN → Русский", "RU → English"], selected: direction) { index in
                direction = index
                translate(index == 0 ? "en" : "ru", index == 0 ? "ru" : "en")
            }.disabled(working)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if working {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Переводим…").foregroundStyle(p.textSecondary)
                        }.padding(12)
                    }
                    if failed {
                        NXToolHint(icon: "exclamationmark.circle", text: "Не удалось перевести. Проверьте язык и доступность модели.")
                        NXToolAction(title: "Повторить", icon: "arrow.clockwise") {
                            translate(direction == 0 ? "en" : "ru", direction == 0 ? "ru" : "en")
                        }
                    }
                    if !result.isEmpty {
                        Text(direction == 0 ? "Русский" : "English").font(.subheadline.bold()).foregroundStyle(p.textSecondary)
                        NXToolText(text: result, copyable: true)
                    }
                    if direction < 0 { NXToolHint(icon: "arrow.up", text: "Выберите направление перевода") }
                    Text("Оригинал").font(.subheadline.bold()).foregroundStyle(p.textSecondary)
                    NXToolText(text: source, copyable: false)
                    NXToolHint(icon: "lock.fill", text: "Перевод на устройстве. Для первой загрузки языка нужен интернет.")
                }.padding(.vertical, 4)
            }
            #if os(iOS)
            .translationTask(config) { session in
                do {
                    let response = try await session.translate(source)
                    guard !Task.isCancelled else { return }
                    result = response.targetText
                } catch { if !Task.isCancelled { failed = true } }
                working = false
            }
            #endif
        }.padding(16).background(p.bg).tint(p.accent)
        .onDisappear {
            request = ""
            #if os(Android)
            AndroidMediaEventRouter.shared.cancel(channel:"local-translation")
            #endif
        }
    }

    private func translate(_ from:String,_ to:String) {
        failed = false
        result = ""
        working = true
        #if os(iOS)
        if let current = config, current.source == Locale.Language(identifier:from) {
            config?.invalidate()
        } else {
            config = TranslationSession.Configuration(source:Locale.Language(identifier:from),target:Locale.Language(identifier:to))
        }
        #else
        let token = "translation-" + UUID().uuidString
        request = token
        AndroidBridge.translate(token,source,from,to) { output in
            Task { @MainActor in
                guard request == token else { return }
                result = output
                failed = output.isEmpty
                working = false
            }
        }
        #endif
    }
}
