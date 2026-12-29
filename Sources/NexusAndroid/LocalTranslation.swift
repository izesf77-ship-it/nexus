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

    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Text("Перевод").font(.title2.bold())
                Spacer()
                Button("Готово") { dismiss() }
            }
            ScrollView {
                VStack(alignment:.leading,spacing:18) {
                    Text(source).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
                    if working { ProgressView() }
                    if !result.isEmpty {
                        Divider()
                        Text(result).font(.body).frame(maxWidth:.infinity,alignment:.leading)
                    }
                    if failed {
                        Text("Не удалось перевести. Проверьте язык и доступность языковой модели.").foregroundStyle(Color.red)
                    }
                }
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
            Text("Перевод на устройстве. Для первой загрузки языковой модели может понадобиться интернет.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack(spacing:8) {
                button("EN → Русский","en","ru")
                button("RU → English","ru","en")
            }.disabled(working)
        }.padding(20)
        .onDisappear {
            request = ""
            #if os(Android)
            AndroidMediaEventRouter.shared.cancel(channel:"local-translation")
            #endif
        }
    }

    private func button(_ title:String,_ from:String,_ to:String) -> some View {
        Button {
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
        } label: {
            Text(title).font(.subheadline.bold()).frame(maxWidth:.infinity,minHeight:34)
        }.buttonStyle(.borderedProminent)
    }
}
