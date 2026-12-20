//
//  AndroidVoice.swift
//  NexusAndroid
//
//  Голосовые сообщения: запись через MediaRecorder, проигрывание через
//  MediaPlayer. Никакого собственного кодека — AAC в контейнере MP4, тот же
//  m4a, что пишет iOS через AVAudioRecorder, поэтому голосовое с iPhone
//  открывается на Android и наоборот.
//
//  Сами MediaRecorder и MediaPlayer живут в Kotlin (`MediaBridge`): нативный
//  Swift не может импортировать android.media. Здесь остаётся то, что должно
//  быть в Swift, — таймер, волна, состояние экрана и жест «удержание / влево —
//  отмена / вверх — фиксация». Панель записи и кнопка удержания —
//  self-contained view, которые композер только размещает у поля ввода.
//

import Foundation
import SwiftUI
import Observation
import NexusCore

/// Чистые правила записи голосового на Android. Значения совпадают с iOS
/// (`VoiceRecordingRules`), чтобы жест и минимальная длина были одинаковыми
/// на обеих платформах.
enum AndroidVoiceFormat {
    static let minimumTakeDuration: Double = 0.35
    static let handsFreeThreshold: Double = 0.5
    /// Предохранитель от забытой кнопки. Пять минут — не продуктовое
    /// ограничение, а защита от случайно оставленной записи.
    static let maximumDuration: Double = 300
    static let cancelSwipe: Double = 90
    static let lockSwipe: Double = 52
    static let liveBars = 48
    static let waveformBars: Int = 48
    static let minimumBar = 10

    static func clock(_ elapsed: Double) -> String {
        let total = max(0, Int(elapsed.rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Готовая запись для отправки. Имена полей совпадают с прежним кортежем
/// `stop()`, поэтому существующий вызов `result.url/.duration/.waveform`
/// продолжает компилироваться.
struct AndroidVoiceTake {
    let url: URL
    let duration: Double
    let waveform: [Int]
}

@Observable
final class AndroidVoiceRecorder {
    private(set) var isRecording = false
    /// Идёт запрос разрешения/старт MediaRecorder. Бар записи в это время ещё
    /// не показываем: `isActive` становится true только когда пишем или когда
    /// готовый take ждёт отправки.
    private(set) var isStarting = false
    /// Палец ещё на кнопке (используется жестом, не для отрисовки бара).
    private(set) var isHolding = false
    private(set) var isLocked = false
    private(set) var cancelArmed = false
    private(set) var elapsed: Double = 0
    private(set) var level: Double = 0
    /// Полная история уровней 0…100 для описания сообщения. Бар рисует
    /// последние 24 столбика, дескриптор получает сжатые 40.
    private(set) var waveform: [Int] = []
    /// Запись автоматически остановлена на лимите и ждёт явной отправки.
    private(set) var pendingTake: AndroidVoiceTake?
    private(set) var error: String?

    private var file: URL?
    private var ticker: Task<Void, Never>?
    private var startedAt: Date?
    /// Поколение запуска: cancel()/повторный старт увеличивают его, поэтому
    /// запоздавший ответ permission-запроса не начнёт запись после отмены.
    private var generation = 0
    /// Жест начался, когда запись уже шла (тап по кнопке «отправить»).
    private var holdStartedWhileRecording = false
    /// Жест нацелен на уже готовый take, а не на новую запись.
    private var holdTargetsPending = false

    var isAvailable: Bool { true }

    /// Панель записи показывается, пока идёт запись или готовый take ждёт
    /// отправки после автоматического лимита.
    var isActive: Bool { isRecording || pendingTake != nil }
    var elapsedText: String { AndroidVoiceFormat.clock(elapsed) }

    // MARK: - Запуск и остановка

    @discardableResult
    func start() async -> Bool {
        if isRecording { return true }
        guard let token = makeStartToken() else { return false }
        return await performStart(token: token)
    }

    private func makeStartToken() -> Int? {
        if isRecording { return nil }
        if pendingTake != nil { discardPendingTake() }
        guard !isStarting else { return nil }
        generation += 1
        isStarting = true
        error = nil
        return generation
    }

    private func performStart(token: Int) async -> Bool {
        guard token == generation else { return false }
        #if os(Android)
        let granted = await UIApplication.shared.requestPermission("android.permission.RECORD_AUDIO")
        guard token == generation else { return false }
        guard granted else {
            isStarting = false
            error = "Нужен доступ к микрофону"
            return false
        }
        // Голосовое и его воспроизведение не должны звучать одновременно:
        // иначе в запись попадёт чужой голос из динамика.
        AndroidVoicePlayer.shared.stop()
        let url = AndroidMediaStore.shared.outboxURL(name: "voice.m4a")
        guard AndroidBridge.startVoice(url.path) else {
            isStarting = false
            try? FileManager.default.removeItem(at: url)
            error = "Микрофон занят другим приложением"
            return false
        }
        guard token == generation else {
            // Отмена пришла, пока ждали разрешение/микрофон.
            AndroidBridge.cancelVoice()
            try? FileManager.default.removeItem(at: url)
            return false
        }
        file = url
        waveform = []
        elapsed = 0
        level = 0
        startedAt = Date()
        isRecording = true
        isStarting = false
        startTicker()
        return true
        #else
        isStarting = false
        error = "Запись доступна только на устройстве"
        return false
        #endif
    }

    /// Останавливает запись и возвращает файл. nil — если писать было нечего
    /// (слишком короткое нажатие или кодек не успел отдать первый кадр).
    func stop() async -> AndroidVoiceTake? {
        if isStarting {
            cancel()
            return nil
        }
        if !isRecording, let take = pendingTake {
            return consumePendingTake()
        }
        #if os(Android)
        guard isRecording, let file else { return nil }
        ticker?.cancel()
        ticker = nil
        isRecording = false
        isHolding = false
        isLocked = false
        cancelArmed = false
        holdStartedWhileRecording = false
        holdTargetsPending = false
        let measured = startedAt.map { Date().timeIntervalSince($0) } ?? elapsed
        let duration = min(AndroidVoiceFormat.maximumDuration, max(elapsed, measured))
        guard duration >= AndroidVoiceFormat.minimumTakeDuration else {
            // Слишком короткое нажатие — не ошибка пользователя: файл просто
            // выбрасываем, не доводя до stop().
            AndroidBridge.cancelVoice()
            self.file = nil
            try? FileManager.default.removeItem(at: file)
            if error == nil { error = "Слишком коротко" }
            return nil
        }
        // stop() возвращает false, если кодек не успел отдать первый кадр.
        // Это не повод ронять экран чата: запись выбрасываем.
        guard AndroidBridge.stopVoice() else {
            self.file = nil
            try? FileManager.default.removeItem(at: file)
            if error == nil { error = "Запись не сохранилась" }
            return nil
        }
        self.file = nil
        elapsed = duration
        return AndroidVoiceTake(url: file,
                                duration: duration,
                                waveform: Self.compact(waveform, count: AndroidVoiceFormat.waveformBars))
        #else
        return nil
        #endif
    }

    func cancel() {
        // Поколение меняется до остановки: start() после permission-запроса
        // увидит чужой token и не начнёт запись.
        generation += 1
        isStarting = false
        ticker?.cancel()
        ticker = nil
        // take после авто-лимита уже не связан с `file` (он обнулён в stop()),
        // поэтому удаляем его файл отдельно.
        discardPendingTake()
        #if os(Android)
        AndroidBridge.cancelVoice()
        if let file { try? FileManager.default.removeItem(at: file) }
        #endif
        file = nil
        isRecording = false
        isHolding = false
        isLocked = false
        cancelArmed = false
        holdStartedWhileRecording = false
        holdTargetsPending = false
        elapsed = 0
        level = 0
        waveform = []
        startedAt = nil
    }

    // MARK: - Жест

    /// Начало удержания. Запускает запись (если ещё не пишем) и запоминает,
    /// что отпускание пальца должно решить: отмена, отправка или фиксация.
    func beginHold() {
        if isRecording {
            isHolding = true
            holdStartedWhileRecording = true
            holdTargetsPending = false
            return
        }
        if pendingTake != nil {
            isHolding = true
            holdTargetsPending = true
            holdStartedWhileRecording = false
            return
        }
        if isStarting {
            isHolding = true
            holdStartedWhileRecording = false
            holdTargetsPending = false
            return
        }
        isHolding = true
        holdStartedWhileRecording = false
        holdTargetsPending = false
        isLocked = false
        cancelArmed = false
        guard let token = makeStartToken() else {
            isHolding = false
            return
        }
        Task { [weak self] in _ = await self?.performStart(token: token) }
    }

    /// Смещение пальца от точки старта (pt). Lock и cancel применяются только
    /// пока палец на кнопке; после lock свайп влево больше не отменяет запись.
    func updateHold(translationX: Double, translationY: Double) {
        guard isHolding, !holdTargetsPending else { return }
        if isLocked {
            cancelArmed = false
            return
        }
        if translationY <= -AndroidVoiceFormat.lockSwipe {
            isLocked = true
            cancelArmed = false
            return
        }
        cancelArmed = translationX <= -AndroidVoiceFormat.cancelSwipe
    }

    /// Отпускание пальца. Возвращает take, если запись нужно отправить сейчас:
    /// после порога hands-free или по тапу на кнопку «отправить». При
    /// cancelArmed запись отменяется, при lock/коротком нажатии продолжается.
    func endHold() async -> AndroidVoiceTake? {
        isHolding = false
        if holdTargetsPending || (!isRecording && pendingTake != nil) {
            holdTargetsPending = false
            return consumePendingTake()
        }
        // Если запись ещё стартует (ждём разрешение), отпускание не должно
        // теряться: дождёмся результата и применим то же правило.
        while isStarting && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        if cancelArmed {
            cancel()
            return nil
        }
        guard isRecording else { return nil }
        if holdStartedWhileRecording {
            holdStartedWhileRecording = false
            return await stop()
        }
        if isLocked { return nil }
        if elapsed >= AndroidVoiceFormat.handsFreeThreshold {
            return await stop()
        }
        return nil
    }

    private func consumePendingTake() -> AndroidVoiceTake? {
        let take = pendingTake
        pendingTake = nil
        isHolding = false
        isLocked = false
        cancelArmed = false
        holdStartedWhileRecording = false
        holdTargetsPending = false
        return take
    }

    private func discardPendingTake() {
        if let take = pendingTake {
            try? FileManager.default.removeItem(at: take.url)
        }
        pendingTake = nil
    }

    // MARK: - Таймер и уровни

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self else { return }
                #if os(Android)
                guard self.isRecording, let startedAt = self.startedAt else { return }
                self.elapsed = min(AndroidVoiceFormat.maximumDuration,
                                   Date().timeIntervalSince(startedAt))
                let amplitude = max(0, AndroidBridge.voiceAmplitude())
                // Шкала Android — до 32767; логарифм делает тихую речь
                // видимой, а крик не превращает в сплошной столб.
                let normalized = min(1.0, log10(Double(amplitude) + 1) / 4.0)
                self.level = normalized
                let bar = max(AndroidVoiceFormat.minimumBar, Int(normalized * 100))
                self.waveform.append(bar)
                if self.waveform.count > 3600 {
                    self.waveform.removeFirst(self.waveform.count - 3600)
                }
                if self.elapsed >= AndroidVoiceFormat.maximumDuration {
                    // Раньше лимит вызывал stop() и терял результат: файл
                    // оставался в outbox без сообщения. Теперь take ждёт
                    // явной отправки/отмены, а бар остаётся на экране.
                    if let take = await self.stop() {
                        self.pendingTake = take
                    }
                    return
                }
                #else
                return
                #endif
            }
        }
    }

    /// Sample 48 evenly spaced levels including both endpoints, like iOS.
    static func compact(_ values: [Int], count: Int = AndroidVoiceFormat.waveformBars) -> [Int] {
        let target = max(1, count)
        guard !values.isEmpty else {
            return Array(repeating: AndroidVoiceFormat.minimumBar, count: target)
        }
        return (0..<target).map { index in
            let position = Double(index) / Double(max(1, target - 1))
            let sample = values[Int(position * Double(values.count - 1))]
            return max(AndroidVoiceFormat.minimumBar, min(100, sample))
        }
    }
}

/// Кнопка микрофона/отправки с удержанием. Self-contained: сама начинает
/// запись по нажатию, ведёт свайпы и отдаёт готовый take в `onTake`.
///
/// Важно для композера: кнопку нельзя размонтировать, пока палец на экране,
/// иначе SwiftUI отменит жест и отпускание не дойдёт до рекордера. Держите её
/// постоянным элементом строки ввода (рядом с баром записи), а не внутри
/// ветки `if recorder.isActive { ... }`. Если размонтирование неизбежно —
/// используйте кнопку «Отправить» на баре: запись не зависнет.
struct AndroidVoiceMicButton: View {
    let recorder: AndroidVoiceRecorder
    let onTake: (AndroidVoiceTake) -> Void
    var diameter: CGFloat = 34

    @Environment(\.nx) var p
    @State var tracking = false

    private var isSendMode: Bool {
        // Пока идёт запись, кнопка всегда показывает отправку: даже если жест
        // был прерван системным диалогом разрешения, тап по ней завершит и
        // отправит запись (endHold обрабатывает это по elapsed, а не по
        // локальному tracking).
        recorder.pendingTake != nil || recorder.isRecording
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(isSendMode ? p.accentSolid : Color.clear)
            Image(systemName: isSendMode ? "arrow.up" : "mic.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isSendMode ? p.accentText : p.text)
        }
        .frame(width: diameter, height: diameter)
        .frame(width: 44, height: 44).contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !tracking {
                        tracking = true
                        recorder.beginHold()
                    }
                    recorder.updateHold(translationX: Double(value.translation.width),
                                        translationY: Double(value.translation.height))
                }
                .onEnded { _ in
                    tracking = false
                    Task { @MainActor in
                        if let take = await recorder.endHold() {
                            onTake(take)
                        }
                    }
                }
        )
        .accessibilityLabel("Голосовое сообщение")
    }
}

/// Панель активной записи: таймер, живая волна, отмена, отправка и подсказка
/// про свайпы. Заменяет поле ввода, пока идёт запись (или пока take с лимита
/// ждёт отправки). Сама вызывает `recorder.cancel()`/`recorder.stop()`.
struct AndroidVoiceRecordingBar: View {
    let recorder: AndroidVoiceRecorder
    let onTake: (AndroidVoiceTake) -> Void
    /// false — если композер держит собственную постоянную кнопку
    /// микрофона/отправки (`AndroidVoiceMicButton`).
    var showsSend: Bool = true

    @Environment(\.nx) var p
    @State var sending = false

    private let liveBars = 24

    private var bars: [Int] {
        let tail = Array(recorder.waveform.suffix(liveBars))
        return tail.isEmpty
            ? Array(repeating: AndroidVoiceFormat.minimumBar, count: liveBars)
            : tail
    }

    private var waveTint: Color {
        recorder.cancelArmed ? p.danger : p.accent
    }

    var body: some View {
        VStack(spacing: 6) {
            Text(hintText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(recorder.cancelArmed ? p.danger : p.textSecondary)
                .lineLimit(1)

            HStack(spacing: 8) {
                Button {
                    recorder.cancel()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(recorder.cancelArmed ? Color.white : p.danger)
                        .frame(width: 34, height: 34)
                        .background(recorder.cancelArmed ? p.danger : p.danger.opacity(0.12))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Отменить запись")

                Circle()
                    .fill(p.danger)
                    .frame(width: 8, height: 8)
                    .opacity(recorder.isRecording ? 1 : 0.3)

                Text(AndroidVoiceFormat.clock(recorder.elapsed))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.text)
                    .frame(width: 42, alignment: .leading)

                HStack(alignment: .center, spacing: 2) {
                    ForEach(Array(bars.enumerated()), id: \.offset) { _, value in
                        Capsule()
                            .fill(waveTint.opacity(0.85))
                            .frame(width: 2.5, height: max(3, CGFloat(value) / 100 * 26))
                    }
                }
                .frame(height: 26)
                .frame(maxWidth: .infinity, alignment: .leading)

                if recorder.isLocked || recorder.pendingTake != nil {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(p.accent)
                }

                if showsSend {
                    Button {
                        send()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(p.accentSolid)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(sending)
                    .opacity(sending ? 0.5 : 1)
                    .accessibilityLabel("Отправить голосовое")
                }
            }
        }
        .padding(.horizontal, 4)
    }

    private var hintText: String {
        if recorder.cancelArmed { return "Отпустите, чтобы отменить" }
        if recorder.isLocked { return "Запись зафиксирована · нажмите ↑, чтобы отправить" }
        if recorder.pendingTake != nil { return "Достигнут лимит · нажмите ↑, чтобы отправить" }
        if recorder.isRecording {
            return recorder.isHolding
                ? "Вверх — зафиксировать · влево — отмена"
                : "Нажмите ↑, чтобы отправить"
        }
        return "Запись…"
    }

    private func send() {
        guard !sending else { return }
        sending = true
        Task { @MainActor in
            defer { sending = false }
            if let take = await recorder.stop() {
                onTake(take)
            }
        }
    }
}

@Observable
final class AndroidVoicePlayer {
    static let shared = AndroidVoicePlayer()

    private(set) var playingId: String?
    private(set) var progress: Double = 0
    private(set) var paused = false
    private(set) var rate: Double = 1
    private var requestID = UUID()
    private var ticker: Task<Void, Never>?

    func isPlaying(_ id: String) -> Bool { playingId == id && !paused }
    func isCurrent(_ request: UUID) -> Bool { request == requestID }

    func beginRequest() -> UUID {
        stop()
        return requestID
    }

    func play(media: NXMedia, url: URL, request: UUID) -> Bool {
        guard isCurrent(request), AndroidBridge.startVoicePlayback(url.path) else { return false }
        playingId = media.mediaId
        if rate != 1 && !AndroidBridge.setVoiceRate(rate) { rate = 1 }
        startTimer()
        return true
    }

    private func startTimer() {
        let request = requestID
        ticker?.cancel()
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self, self.isCurrent(request), !self.paused else { return }
                let duration = max(AndroidBridge.voiceDuration(), 0.1)
                self.progress = min(1, max(0, AndroidBridge.voicePosition() / duration))
                if !AndroidBridge.voiceIsPlaying() {
                    self.stop()
                    return
                }
            }
        }
    }

    func togglePause() -> Bool {
        guard playingId != nil else { return false }
        if paused && progress >= 0.999 { seek(fraction: 0) }
        guard AndroidBridge.pauseVoice(!paused) else { stop(); return false }
        paused.toggle()
        if paused {
            ticker?.cancel()
        } else {
            if !AndroidBridge.setVoiceRate(rate) { rate = 1 }
            startTimer()
        }
        return true
    }

    func cycleRate() {
        guard playingId != nil else { return }
        let next: Double = rate == 1 ? 1.5 : (rate == 1.5 ? 2 : 1)
        // Setting PlaybackParams on a paused MediaPlayer would resume it.
        if paused || AndroidBridge.setVoiceRate(next) { rate = next }
    }

    func seek(fraction: Double) {
        #if os(Android)
        guard playingId != nil else { return }
        let duration = AndroidBridge.voiceDuration()
        guard duration > 0 else { return }
        let target = max(0, min(duration, duration * min(1, max(0, fraction))))
        AndroidBridge.seekVoice(target)
        progress = target / duration
        #endif
    }

    func stop() {
        requestID = UUID()
        paused = false
        ticker?.cancel()
        ticker = nil
        #if os(Android)
        AndroidBridge.stopVoicePlayback()
        #endif
        playingId = nil
        progress = 0
    }
}
