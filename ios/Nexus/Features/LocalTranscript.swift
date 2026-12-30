import SwiftUI
import Speech

/// No dictation service fallback. Never write transcripts into chat history,
/// indexing, logs, or analytics. Decrypt using the normal attachment pipeline.
struct NXTranscript: View {
    let media: NXMedia
    @Environment(\.dismiss) private var dismiss
    @State private var transcript = ""
    @State private var status = "Подготовка…"
    @State private var operation: SFSpeechRecognitionTask?
    @State private var run = UUID()
    @State private var language = "ru-RU"

    @State private var busy = true
    @State private var attempt = UUID()

    var body: some View {
        NXTranscriptPanel(russian: language == "ru-RU", choose: { index in
            let next = index == 0 ? "ru-RU" : "en-US"
            if next != language { language = next; restart() }
        }, status: status, busy: busy, retry: restart, words: transcript, close: { dismiss() })
        .task(id:attempt) { await recognize() }
        .onDisappear { run = UUID(); operation?.cancel(); operation = nil }
    }

    private func restart() {
        run = UUID()
        operation?.cancel()
        transcript = ""
        status = "Подготовка…"
        busy = true
        attempt = UUID()
    }

    @MainActor private func recognize() async {
        let token = UUID()
        run = token
        operation?.cancel()
        operation = nil
        busy = true
        defer { if token == run && operation == nil { busy = false } }
        guard let recognizer = SFSpeechRecognizer(locale:Locale(identifier:language)),
              recognizer.supportsOnDeviceRecognition else {
            status = "Локальное распознавание для этого языка недоступно."
            return
        }
        let permission = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning:$0) }
        }
        guard !Task.isCancelled,token == run else { return }
        guard permission == .authorized else {
            status = "Разрешите распознавание речи в настройках iPhone."
            return
        }
        do {
            let url = try await MediaStore.shared.file(for:media)
            guard !Task.isCancelled,token == run else { return }
            let request = SFSpeechURLRecognitionRequest(url:url)
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            status = "Распознаём речь…"
            operation = recognizer.recognitionTask(with:request) { response,error in
                let words = response?.bestTranscription.formattedString
                let done = response?.isFinal == true
                let failed = error != nil
                Task { @MainActor in
                    guard run == token else { return }
                    if let words { transcript = words }
                    if done || failed {
                        status = done && !transcript.isEmpty ? "" : "Не удалось полностью распознать речь."
                        busy = false
                        operation = nil
                    }
                }
            }
        } catch { if run == token { status = "Не удалось открыть вложение." } }
    }
}
