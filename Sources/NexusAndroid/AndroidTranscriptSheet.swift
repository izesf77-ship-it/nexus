import Foundation
import SwiftUI
import NexusCore

/// Private by default: one transient result per open sheet, never in the
/// message model, search index, analytics, notifications or draft storage.
struct AndroidTranscriptSheet: View {
    let session: Session
    let media: NXMedia
    let messageID: String
    @Environment(\.nx) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var language = "ru"
    @State private var token = UUID().uuidString
    @State private var download = false
    @State private var words = ""
    @State private var status = "Подготовка…"
    @State private var working = true
    @State private var missing = false
    @State private var progress: Double?
    @State private var copied = false
    @State private var closed = false

    private var valid: Bool {
        !closed && session.phase == .signedIn && session.messages.contains {
            $0.id == messageID && !$0.isDeleted && $0.media?.mediaId == media.mediaId
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Расшифровка").font(.title2.bold())
                Spacer()
                Button("Готово") { closeSheet() }
            }
            HStack(spacing: 4) {
                languageButton("Русский","ru")
                languageButton("English","en")
            }
            .padding(4)
            .background(Color.secondary.opacity(0.10), in: Capsule())
            if let progress { ProgressView(value: progress) }
            if !status.isEmpty {
                HStack(spacing: 10) {
                    if working && progress == nil { ProgressView() }
                    Text(status).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if missing {
                Button {
                    restart(language, install: true)
                } label: {
                    Text(language == "ru" ? "Скачать русский · 46 МБ" : "Скачать английский · 41 МБ")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 34)
                }.buttonStyle(.borderedProminent)
            } else if !working && !status.isEmpty {
                Button("Повторить") { restart(language, install: false) }
            }
            ScrollView {
                Text(words).frame(maxWidth: .infinity, alignment: .leading)
            }
            if !working && !words.isEmpty {
                Button {
                    UIPasteboard.general.string = words
                    copied = true
                } label: {
                    Label(copied ? "Скопировано" : "Копировать текст", systemImage: "doc.on.doc")
                }
            }
            Text("Распознавание на устройстве. Текст не сохраняется в истории.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(20)
        .tint(palette.accent)
        .task(id: token) { await process(token, language, download) }
        .onChange(of: valid) { _, available in
            if !available && !closed { closeSheet() }
        }
        .onDisappear { closed = true; stop() }
    }

    private func languageButton(_ title: String, _ code: String) -> some View {
        Button {
            if language != code { restart(code, install: false) }
        } label: {
            Text(title).font(.subheadline.bold())
                .frame(maxWidth: .infinity, minHeight: 38)
                .foregroundStyle(language == code ? palette.accentText : palette.text)
                .background(language == code ? palette.accentSolid : Color.clear, in: Capsule())
        }.buttonStyle(.plain)
    }

    private func closeSheet() {
        closed = true
        stop()
        dismiss()
    }

    private func stop() {
        _ = AndroidBridge.transcript("cancel",token,language)
        words = ""
        copied = false
    }

    private func restart(_ code: String, install: Bool) {
        stop()
        language = code
        download = install
        missing = false
        working = true
        progress = nil
        status = "Подготовка…"
        token = UUID().uuidString
    }

    @MainActor private func process(_ id: String, _ lang: String, _ install: Bool) async {
        guard token == id, !Task.isCancelled else { return }
        guard valid else { closeSheet(); return }
        defer {
            _ = AndroidBridge.transcript("cancel",id,lang)
            if id == token { progress = nil; working = false }
        }
        var state = AndroidBridge.transcript(install ? "download" : "prepare", id, lang)
        while !Task.isCancelled && token == id && valid {
            if state == "ready" {
                progress = nil
                status = "Открываем сообщение…"
                do {
                    let file = try await session.mediaFile(for: media)
                    guard !Task.isCancelled, token == id, valid else { return }
                    status = "Распознаём речь…"
                    state = AndroidBridge.transcript("recognize",id,lang,file.path)
                    continue
                } catch {
                    if token == id { status = "Не удалось открыть вложение." }
                    return
                }
            } else if state.hasPrefix("download:") {
                let percent = Int(state.dropFirst(9)) ?? 0
                progress = Double(percent)/100
                status = percent == 100 ? "Проверяем языковую модель…" : "Загрузка языка · \(percent)%"
            } else if state.hasPrefix("partial:") {
                words = String(state.dropFirst(8))
            } else if state.hasPrefix("done:") {
                words = String(state.dropFirst(5))
                status = ""
                return
            } else if state != "preparing" && state != "listening" {
                switch state {
                case "missing":
                    missing = true
                    status = "Для первого запуска скачайте языковую модель Vosk. После загрузки распознавание работает без интернета."
                case "empty": status = "Не удалось разобрать речь. Проверьте язык записи."
                case "network": status = "Не удалось скачать язык. Проверьте подключение."
                case "space": status = "Для установки языка освободите 160 МБ."
                case "invalid": status = "Проверка языковой модели не прошла."
                case "limit": status = "Запись слишком большая. Максимум 20 минут и 128 МБ."
                case "unavailable": status = "Распознавание недоступно на этом устройстве."
                default: status = "Не удалось полностью распознать речь."
                }
                return
            }
            do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
            guard !Task.isCancelled, token == id, valid else { return }
            state = AndroidBridge.transcript("poll",id,lang)
        }
    }
}
