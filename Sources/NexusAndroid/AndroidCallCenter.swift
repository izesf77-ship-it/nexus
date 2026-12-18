//
//  AndroidCallCenter.swift
//  NexusAndroid
//
//  Мост между общим NXCallService (NexusCallCore) и SwiftUI-экранами Android.
//
//  На iOS SwiftUI наблюдает за сервисом через Combine (`@ObservedObject`: у
//  NXCallService есть objectWillChange). В Swift SDK для Android Combine нет,
//  поэтому UI подписывается на NXCallStateObserving и перерисовывается по
//  @Observable-адаптеру — ровно так, как описано в
//  ios/Nexus/CallsCore/README.md («Наблюдение за состоянием»).
//
//  Здесь НЕТ второго состояния звонка: все поля — копия наблюдаемых полей
//  сервиса (фаза/сессия/ошибка/работа/таймер), действия — прямой вызов
//  NXCallService. Единственная собственная работа: приём-передача WS-событий
//  `call.*` (у Android ещё нет общего realtime-слоя), live-роутинг MLS-конвертов
//  ключа звонка в `MLSChat` (иначе во время звонка они не дошли бы до сервиса:
//  переписка на Android читается через REST) и история звонков для профиля.
//

import Foundation
import Observation
import NexusCore
import NexusCallCore

@Observable
final class AndroidCallCenter: NXCallStateObserving {
    static let shared = AndroidCallCenter()

    // MARK: - Наблюдаемое состояние (копия NXCallService)

    private(set) var phase: NXCallPhase = .idle
    private(set) var session: NXCallSession?
    private(set) var failure: NXCallFailure?
    private(set) var isWorking = false
    private(set) var canRetry = false
    private(set) var elapsed: TimeInterval = 0
    private(set) var history: [APICall] = []
    private(set) var isHistoryLoading = false
    /// Общий NXCallService реально подключён к текущей сессии (`attach` прошёл
    /// после аутентификации). Пока false, кнопки звонка не должны выглядеть
    /// готовыми, а прямой вызов честно проваливается внутри сервиса.
    private(set) var isCallServiceReady = false

    // MARK: - Служебное

    private var bound = false
    private var appSession: Session?
    private var realtime: RealtimeClient?
    /// Поколение realtime-транспорта: растёт на каждом старте и каждой
    /// остановке. Замыкания apply/recover захватывают своё поколение, поэтому
    /// событие старого (уже остановленного или заменённого) клиента не может
    /// примениться к новому входу и не ACK-ится в старом сокете.
    private(set) var realtimeGeneration: UInt64 = 0
    /// Сколько RealtimeClient реально создано. Диагностика/тесты: на один вход
    /// создаётся не больше одного клиента, повторный startRealtime — no-op.
    private(set) var realtimeStartCount = 0

    var isPresenting: Bool { phase != .idle }
    /// Жив ли сейчас созданный WS-клиент. Диагностика/тесты.
    var hasRealtime: Bool { realtime != nil }

    /// Можно ли показывать кнопки звонка активными. `false` до конца
    /// аутентификации/attach и на время выхода, а также во время другого
    /// звонка или сетевого запроса. `phase == .signedIn` у сессии и `bound`
    /// обязательны: даже если сервис почему-то attached, до привязки к
    /// текущей сессии кнопки звонка не активны.
    var canStartCalls: Bool {
        isCallServiceReady && bound && appSession?.phase == .signedIn
            && !isPresenting && !isWorking
    }

    var isMuted: Bool { session?.isMuted ?? false }
    var isSpeakerOn: Bool { session?.isSpeakerOn ?? false }
    var isCameraOn: Bool { session?.isCameraOn ?? false }
    var isE2EE: Bool { session?.isE2EE ?? false }

    /// Собеседник звонка из recipient-specific серверного peer.
    ///
    /// `APICall.peer` сервер считает относительно зрителя: звонящий видит
    /// вызываемого, вызываемый — звонящего (internal/mvp/calls.go,
    /// `fanOutCallEvent`/`callPeer`). Свой профиль в заголовке звонка — это
    /// всегда баг (звонящий увидел бы сам себя), поэтому id, равный текущему
    /// пользователю, считается «собеседник неизвестен» и заменяется нейтральным
    /// текстом, а не чужим/своим именем из кеша.
    var peer: NXCallPeer? {
        guard let peer = session?.peer else { return nil }
        if let myID = appSession?.me?.id, !myID.isEmpty, peer.userID == myID {
            return nil
        }
        return peer
    }

    var peerName: String { peer?.displayName ?? "Собеседник" }
    var peerAvatarURL: String? { peer?.avatarURL }
    var peerVerified: Bool { peer?.verified ?? false }
    var peerHandle: String? { peer?.handle }

    // MARK: - Подключение к общему сервису

    /// Подписывает UI на единственный владелец фазы звонка. Идемпотентно:
    /// повторный вход в аккаунт не добавляет второго слушателя.
    ///
    /// Привязка к ДРУГОЙ сессии сначала снимает старую: транспорт и колбэки
    /// прошлого входа не имеют права пережить смену аккаунта.
    @MainActor
    func bind(to session: Session) {
        // `bound` гарантирует, что колбэки/транспорт относятся к прошлой
        // привязке; другой объект Session — это уже другой вход.
        if bound, appSession !== session {
            unbind()
        }
        appSession = session
        guard !bound else {
            syncFromService()
            return
        }
        NXCallService.shared.addStateListener(self)
        bound = true
        syncFromService()
    }

    /// Привязан ли центр именно к этой сессии (а не к прошлому входу).
    @MainActor
    func isBound(to session: Session) -> Bool {
        bound && appSession === session
    }

    /// Готова ли текущая сессия принимать WS-события: вход завершён
    /// (`phase == .signedIn`), привязка жива, `NXCallService` подключён.
    /// Всё остальное — переходное состояние: событие не ACK-им, а повторяем.
    @MainActor
    var isRealtimeReady: Bool {
        guard bound, let appSession, appSession.phase == .signedIn else { return false }
        return isCallServiceReady && NXCallService.shared.isAttached
    }

    /// Отписывает UI от общего сервиса при выходе из аккаунта. Вызывается ДО
    /// `NXCallService.detach()`: экран выхода не должен получать колбэки от
    /// сервиса, который гасит звонок прошлой сессии. Идемпотентно.
    @MainActor
    func unbind() {
        stopRealtime()
        NXCallService.shared.removeStateListener(self)
        bound = false
        appSession = nil
        phase = .idle
        session = nil
        failure = nil
        isWorking = false
        canRetry = false
        elapsed = 0
        history = []
        isHistoryLoading = false
        isCallServiceReady = false
    }

    /// Колбэк общего сервиса (NXCallStateObserving). Приходит на главном
    /// акторе после каждого изменения наблюдаемого состояния.
    @MainActor
    func callServiceDidChangeState(_ service: NXCallService) {
        copyState(from: service)
    }

    @MainActor
    private func syncFromService() {
        copyState(from: NXCallService.shared)
    }

    @MainActor
    private func copyState(from service: NXCallService) {
        phase = service.phase
        session = service.session
        failure = service.failure
        isWorking = service.isWorking
        canRetry = service.canRetry
        elapsed = service.elapsed
        // Готовность звонков — только после attach: до него transport nil и
        // сервис fail-closed. Флаг наблюдаемый, поэтому кнопки звонка
        // обновляются вместе с состоянием сервиса.
        isCallServiceReady = service.isAttached
    }

    // MARK: - Realtime: входящие звонки и удалённые терминальные события

    /// Поднимает WS-поток событий и передаёт `call.*` в общий сервис. Без
    /// этого входящий звонок и ответ собеседника не дошли бы до Android-клиента
    /// (у Android-приложения пока нет собственного realtime-слоя). Остальные
    /// события здесь игнорируются: переписка на Android читается через REST.
    ///
    /// Единственная точка старта WS. Вызывается ТОЛЬКО из
    /// `AndroidCallAppWiring.sessionDidBecomeReady` после того, как сессия
    /// стала `.signedIn`, а `NXCallService` подключён. Раньше wiring стартовал
    /// WS до `phase = .signedIn`; первое событие в этом окне applyRealtime
    /// отвечал `.drop`, а RealtimeClient ACK-ил и двигал lastSeq — событие
    /// терялось навсегда.
    ///
    /// Идемпотентно: на вход создаётся максимум один RealtimeClient; повторный
    /// вызов не перезапускает живой транспорт и не плодит второй.
    @discardableResult
    @MainActor
    func startRealtime(api: APIClient) -> Bool {
        // WS имеет смысл только для готовой сессии: signedIn + attach +
        // привязка. В переходном состоянии не стартуем — событие не должно
        // быть получено «в никуда».
        guard isRealtimeReady else {
            NXCallLog.info("realtime: start skipped, session is not ready")
            NexusDiagnostics.record(.wsDisconnected, result: "skipped", fields: [
                .reason: "session_not_ready",
                .wsState: "disconnected",
            ])
            return false
        }
        // Один живой транспорт на вход: повторный вызов — no-op.
        guard realtime == nil else { return true }
        // Инвалидируем колбэки прошлого транспорта ДО создания нового: даже
        // если его задача ещё доигрывает apply, поколение уже не current.
        realtimeGeneration &+= 1
        let generation = realtimeGeneration
        realtimeStartCount += 1
        let client = RealtimeClient(api: api)
        realtime = client
        // Контракт ACK: событие подтверждается только после применения.
        // `.retry` (сессия ещё не готова / MLS не открыл конверт / не
        // разобрался call-пейлоад) сначала лечится восстановлением из
        // REST/истории и повторным применением; если не вышло — RealtimeClient
        // переподключится без ACK, чтобы сервер выдал событие снова.
        // Замыкания слабые и привязаны к поколению: после stopRealtime или
        // нового старта старый клиент не может применить событие к новому входу.
        client.start(apply: { [weak self] event in
            // Центра нет — применить событие некому; не ACK-им (retry ограничен
            // RealtimeAckTracker).
            guard let self else { return .retry }
            return await self.applyRealtime(event, generation: generation)
        }, recover: { [weak self] event in
            guard let self else { return false }
            return await self.recoverRealtimeEvent(event, generation: generation)
        }, onConnectionChange: { _ in })
        return true
    }

    /// Останавливает WS и инвалидирует колбэки текущего/старого транспорта.
    /// Синхронный (MainActor): вызывается из `Session.signOut()` ДО detach,
    /// чтобы событие вышедшего аккаунта не успело прийти и примениться.
    /// Идемпотентно: повторный вызов безопасен.
    @MainActor
    func stopRealtime() {
        // Поколение растёт первым: in-flight apply/recover старого клиента уже
        // не сможет применить событие к новому состоянию и не ACK-ит его.
        realtimeGeneration &+= 1
        let client = realtime
        realtime = nil
        client?.stop()
    }

    /// Применяет одно событие. Возвращает результат для ACK-контракта:
    /// `.applied` — можно двигать last_seq, `.retry` — событие не применено и
    /// должно прийти снова после восстановления, `.drop` — осознанно не наше.
    @MainActor
    private func applyRealtime(_ event: RealtimeEvent,
                               generation: UInt64) async -> RealtimeApplyResult {
        // Классификация до любой обработки.
        // Нет привязанной сессии — событие не относится ни к кому.
        guard let appSession else { return .drop }
        switch appSession.phase {
        case .signedOut:
            // Аккаунт вышел: call.invite/сессия звонка не должны оживать
            // в signedOut-состоянии. Это осознанный drop.
            return .drop
        case .launching:
            // Вход ещё не завершён (транзиторная фаза). НЕ подтверждаем и не
            // двигаем lastSeq: событие должно прийти снова, когда вход
            // закончится; RealtimeClient ограничит число повторов.
            recordRealtimeRetry(event, reason: "session_transitional")
            return .retry
        case .signedIn:
            break
        }
        // signedIn без attach/привязки — тоже ещё не готово: retry, не drop.
        guard isRealtimeReady else {
            recordRealtimeRetry(event, reason: "call_service_not_ready")
            return .retry
        }
        // Событие от старого (остановленного/заменённого) транспорта: не
        // применяем к новому входу и не ACK-им в старом сокете. Старый клиент
        // уже остановлен, доставку обеспечит новое подключение.
        guard generation == realtimeGeneration else {
            recordRealtimeRetry(event, reason: "stale_realtime_generation")
            return .retry
        }

        if event.type == "message.edited", let item = event.payload,
           await appSession.applySavedEdit(item) { return .applied }

        if event.type == "message.deleted", let deleted = event.deleted {
            await appSession.applyDeletion(chatId: deleted.chatId, messageId: deleted.messageId)
            return .applied
        }

        // Подтверждения прочтения/доставки: своё событие с другого устройства
        // гасит счётчик здесь, чужое двигает галочки. Форма payload отличается
        // от APIMessage, поэтому обрабатывается до остальных веток.
        if event.type == "chat.read" || event.type == "chat.delivered",
           let receipt = event.receipt {
            await appSession.applyReadReceipt(receipt, type: event.type)
            return .applied
        }

        // Пейлоад — APICall без LiveKit-токена (outbox долговечный): токен
        // берётся REST-запросом уже внутри NXCallService.
        if event.type.hasPrefix("call.") {
            guard let call = event.call else {
                // Без call_id пейлоад неприменим и повторить его нечем —
                // состояние звонка всё равно перечитывается из REST. Держать
                // из-за него весь outbox нельзя, поэтому осознанный drop.
                NXCallLog.error("realtime: call event \(event.type) without decodable payload")
                return .drop
            }
            NXCallService.shared.handleRealtimeEvent(type: event.type,
                                                     call: call,
                                                     fallbackChat: fallbackChat(for: call))
            return .applied
        }

        // Обычные сообщения и служебные MLS-конверты (включая NXEK) для ЛЮБОГО
        // известного чата. Раньше вне активного звонка `message.new`
        // подтверждался (`.drop`) без расшифровки: текст не появлялся в
        // открытом чате, а NXEK, пришедший до `call.invite`/сессии, терялся
        // навсегда (на устройстве — «sent=1, received=0» и таймаут handshake).
        // Теперь конверт идёт в `Session.ingestLiveMessage`: MLSChat расшифрует
        // его, статический хук отдаст NXEK в `NXCallService` (там он попадёт в
        // раннюю очередь, даже если звонок ещё не создан), а текст — в кэш/
        // открытый чат. Для активного чата звонка это тот же путь, поэтому
        // отдельный call-only маршрут ниже остаётся только запасным.
        if let payload = event.payload,
           payload.type == "mls_application" || payload.type == "mls_commit" {
            let chatID = event.chatId ?? payload.chatId
            guard !chatID.isEmpty else {
                // Без chat_id MLS-конверт применить нечем; не подтверждаем,
                // чтобы событие не потерялось (RealtimeClient повторит).
                NexusDiagnostics.record(.wsEventRetry, result: "retry", fields: [
                    .eventSeq: String(event.seq),
                    .messageID: payload.id,
                    .transport: "ws",
                    .errorClass: "chat_id_missing"
                ])
                return .retry
            }
            return await routeLiveMLSPayload(payload, chatId: chatID, eventSeq: event.seq)
        }

        // Не-MLS полезная нагрузка в чате активного звонка (например,
        // system_event) — прежний call-only путь как запасной; остальное
        // осознанно подтверждаем, чтобы не держать outbox.
        let fallbackChatID = event.chatId ?? event.payload?.chatId ?? ""
        if !fallbackChatID.isEmpty,
           NXCallService.shared.session?.chatID == fallbackChatID {
            return await routeLiveCallKeyPayload(event)
        }
        return .drop
    }

    /// Диагностика `.retry`: событие не подтверждается и не теряется
    /// (RealtimeClient повторит его после восстановления/переподключения).
    @MainActor
    private func recordRealtimeRetry(_ event: RealtimeEvent, reason: String) {
        NexusDiagnostics.record(.wsEventRetry, result: "retry", fields: [
            .eventSeq: String(event.seq),
            .kind: event.type,
            .transport: "ws",
            .reason: reason,
        ])
    }

    /// Живой приём MLS-конверта (application/commit) для любого чата.
    ///
    /// `Session.ingestLiveMessage` сам резолвит чат (openChat/chats, при
    /// промахе — reloadChats), дедуплицирует обработанные id, расшифровывает
    /// через `MLSChat.decodeWithReport` (NXEK уходит в call-слой, commit
    /// применяется по порядку), кэширует текст и возвращает:
    ///  * `.applied` — можно ACK-ить;
    ///  * `.retry` — MLS не открыл конверт (нужен resync/повтор);
    ///  * `.notApplicable` — чат не резолвится. После одного reloadChats
    ///    пробуем ещё раз; если чат так и не найден, НЕ подтверждаем событие:
    ///    иначе NXEK/commit потерялся бы навсегда.
    @MainActor
    private func routeLiveMLSPayload(_ payload: APIMessage, chatId: String,
                                      eventSeq: Int64) async -> RealtimeApplyResult {
        guard let appSession else { return .drop }
        // Локальный черновик личного чата (ленивый диалог до первого
        // сообщения) на сервере не существует — событий для него не бывает.
        // Если такое пришло, подтверждаем, но не крутим retry.
        if appSession.isDraftChat(chatId) { return .drop }
        var result = await appSession.ingestLiveMessage(payload, chatId: chatId)
        if result == .notApplicable {
            await appSession.reloadChats()
            result = await appSession.ingestLiveMessage(payload, chatId: chatId)
        }
        switch result {
        case .applied:
            return .applied
        case .retry:
            NexusDiagnostics.record(.wsEventRetry, result: "retry", fields: [
                .eventSeq: String(eventSeq),
                .chatID: chatId,
                .messageID: payload.id,
                .transport: "ws",
                .errorClass: "mls_unresolved"
            ])
            return .retry
        case .notApplicable:
            // Чат не найден даже после reloadChats (ленивый диалог/новый
            // звонок). Не ACK-им: RealtimeClient сначала попробует
            // восстановление (resyncHistory), затем переподключится; лимит
            // попыток не даст вечно держать поток.
            NexusDiagnostics.record(.wsEventRetry, result: "retry", fields: [
                .eventSeq: String(eventSeq),
                .chatID: chatId,
                .messageID: payload.id,
                .transport: "ws",
                .errorClass: "chat_unresolved"
            ])
            return .retry
        }
    }

    /// NXEK-конверт ключа звонка едет обычным MLS-сообщением в чат звонка
    /// (docs/calls/E2EE.md §5.1). Android читает переписку через REST, а экран
    /// звонка перекрывает чат, поэтому без этого live-роутинга конверт не
    /// дошёл бы до MLSChat/`NXCallService` до конца разговора — handshake
    /// всегда падал бы по таймауту. Здесь нет обработки ключей: сообщение
    /// отдаётся в `MLSChat.decode`, который сам направляет NXEK в call-слой
    /// (хуки ставит `NXCallService.attach`), а обычные сообщения сохраняет
    /// `Session.ingestLiveCallMessage`.
    ///
    /// Роутим только сообщения MLS-чата текущего звонка и только пока звонок
    /// жив (входящий/исходящий/соединение/разговор): чужая переписка идёт
    /// прежним REST-путём и не расходует MLS-ключи в обход экрана чата.
    ///
    /// `.retry` возвращается только когда конверт действительно не открылся:
    /// RealtimeClient не подтвердит его, дождётся восстановления истории и
    /// повторит — иначе NXEK потерялся бы, а handshake упал бы по таймауту.
    @MainActor
    private func routeLiveCallKeyPayload(_ event: RealtimeEvent) async -> RealtimeApplyResult {
        guard let payload = event.payload, let appSession else { return .drop }
        let chatID = event.chatId ?? payload.chatId
        guard !chatID.isEmpty,
              let callChatID = NXCallService.shared.session?.chatID,
              callChatID == chatID else { return .drop }
        switch NXCallService.shared.phase {
        case .incoming, .outgoing, .connecting, .active:
            switch await appSession.ingestLiveCallMessage(payload, chatId: chatID) {
            case .applied: return .applied
            case .retry: return .retry
            case .notApplicable: return .drop
            }
        case .idle, .ended, .failed:
            // Звонок уже не идёт: NXEK не нужен, а обычные сообщения придут
            // через REST при открытии чата. Подтверждаем, чтобы не копить
            // реплеи.
            return .drop
        }
    }

    /// Восстановление перед повтором/ACK. Для звонка — REST-перечитывание
    /// звонка (сервер отдаёт recipient-specific peer и актуальный LiveKit);
    /// для MLS-конверта — пересборка истории чата с догрузкой пропущенного
    /// welcome/commit. `false` — восстановить не удалось; RealtimeClient не
    /// подтвердит событие и переподключится.
    @MainActor
    private func recoverRealtimeEvent(_ event: RealtimeEvent,
                                      generation: UInt64) async -> Bool {
        // Восстановление имеет смысл только для того же живого транспорта и
        // готовой сессии. В переходном состоянии или для старого поколения
        // возвращаем false: RealtimeClient не ACK-ит событие и переподключается
        // (число повторов ограничено RealtimeAckTracker).
        guard generation == realtimeGeneration,
              let appSession,
              appSession.phase == .signedIn,
              isRealtimeReady else { return false }
        if event.type.hasPrefix("call."), let call = event.call {
            do {
                let fresh = try await appSession.api.call(id: call.id)
                NXCallService.shared.handleRealtimeEvent(type: event.type,
                                                         call: fresh,
                                                         fallbackChat: fallbackChat(for: fresh))
                return true
            } catch {
                return false
            }
        }
        guard let payload = event.payload else { return false }
        let chatID = event.chatId ?? payload.chatId
        guard !chatID.isEmpty else { return false }
        return await appSession.resyncHistory(chatId: chatID)
    }

    @MainActor
    private func fallbackChat(for call: APICall) -> APIChat? {
        guard let session = appSession else { return nil }
        let chat = (session.openChat?.id == call.chatId ? session.openChat : nil)
            ?? session.chats.first { $0.id == call.chatId }
        // Профиль собеседника из чата — только если это не текущий
        // пользователь: имя звонящего не должно подменяться «собой».
        if let myID = session.me?.id, chat?.peer?.id == myID { return nil }
        return chat
    }

    // MARK: - Действия (все — один вызов общего сервиса)

    /// Исходящий звонок из открытого диалога. Сервер — арбитр: клиент не
    /// изображает звонок до ответа сервера.
    @MainActor
    func startAudioCall(chat: APIChat) {
        NXCallService.shared.startCall(chat: chat, kind: .audio)
    }

    @MainActor
    func startVideoCall(chat: APIChat) {
        NXCallService.shared.startCall(chat: chat, kind: .video)
    }

    /// Перезвонить из истории: сначала ищем открытый/известный чат, иначе
    /// звонок из профиля (сервер сам создаст/найдёт диалог).
    @MainActor
    func callBack(_ call: APICall) {
        if let session = appSession,
           let chat = session.chats.first(where: { $0.id == call.chatId }) {
            NXCallService.shared.startCall(chat: chat, kind: call.kind)
            return
        }
        // peer сервера recipient-specific: для исходящего это вызываемый.
        // Проверка viewer-relative общая с iOS (`APICall.viewerRelativePeer`):
        // свой профиль означал бы звонок самому себе, а неверный peer у
        // входящего — не того человека. Молча не звоним и не подставляем кеш.
        let resolved = call.viewerRelativePeer(viewerID: appSession?.me?.id)
        if let issue = resolved.issue {
            NXCallLog.error("call back: peer rejected (\(issue.rawValue))")
        }
        if let peer = resolved.peer {
            NXCallService.shared.startCall(with: peer, kind: call.kind, existingChat: nil)
        }
    }

    @MainActor
    func accept() {
        NXCallService.shared.acceptIncoming()
    }

    @MainActor
    func reject() {
        NXCallService.shared.rejectIncoming()
    }

    /// Завершение текущего звонка в зависимости от фазы: звонит — отмена,
    /// идёт — end. Одна кнопка на всех экранах.
    @MainActor
    func hangup() {
        switch phase {
        case .outgoing:
            NXCallService.shared.cancelOutgoing()
        case .incoming:
            NXCallService.shared.rejectIncoming()
        case .connecting, .active:
            NXCallService.shared.endActiveCall()
        case .ended, .failed:
            NXCallService.shared.dismiss()
        case .idle:
            break
        }
    }

    @MainActor
    func dismiss() {
        NXCallService.shared.dismiss()
    }

    @MainActor
    func retry() {
        NXCallService.shared.retry()
    }

    @MainActor
    func toggleMute() {
        NXCallService.shared.toggleMute()
    }

    @MainActor
    func toggleSpeaker() {
        NXCallService.shared.toggleSpeaker()
    }

    @MainActor
    func toggleCamera() {
        NXCallService.shared.toggleCamera()
    }

    @MainActor
    func flipCamera() {
        NXCallService.shared.flipCamera()
    }

    // MARK: - История звонков

    /// `GET /v1/calls/history` через общий сервис. Токенов медиа в истории нет
    /// по контракту: «перезвонить» — это новый create, а не оживление старого.
    @MainActor
    func loadHistory() async {
        guard !isHistoryLoading else { return }
        isHistoryLoading = true
        history = await NXCallService.shared.loadHistory(limit: 20)
        isHistoryLoading = false
    }
}
