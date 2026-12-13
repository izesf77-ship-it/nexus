//
//  NXCallDomain.swift
//  NEXUS / NexusCallCore
//
//  Платформенно-нейтральный домен звонка: фаза, собеседник, состояние медиа и
//  E2EE, аудиомаршрут, ошибка, сессия и человеческий текст причин.
//
//  ЭТОТ ФАЙЛ СОБИРАЕТСЯ ДВАЖДЫ:
//    * iOS-приложение (XcodeGen, ios/project.yml) берёт его из папки
//      ios/Nexus/** в один модуль `Nexus`, где всё internal;
//    * Skip-пакет (Package.swift) собирает те же байты в модуль
//      `NexusCallCore` — для Android и для iOS-прохода метаданных.
//  Поэтому здесь нет UIKit/CallKit/PushKit/AVFoundation/LiveKit/SwiftUI и нет
//  обращений к iOS-классам: только Foundation и типы общего NexusCore.
//
//  Импорт NexusCore нужен только в пакетной сборке. В приложении те же файлы
//  компилируются вместе с NexusCore (Core/API.swift и т.д.) в один модуль,
//  поэтому `canImport(NexusCore)` там false и импорт не нужен.
//

import Foundation
#if canImport(FoundationNetworking)
// На Linux и Android URLError/URLSession живут в отдельном модуле.
import FoundationNetworking
#endif
#if canImport(NexusCore)
import NexusCore
#endif

// MARK: - Фаза

/// Состояние звонка на этом устройстве. Отдельно от APICall.status: сервер
/// говорит, что звонок ringing/active, а фаза описывает, что видит человек
/// (например, «connecting» — уже приняли, но медиа ещё не поднялось).
///
/// Исходные данные сервера не размазываются по фазам: declined/busy/timeout —
/// это причина завершения (`endReason`/`status` + NXCallText), а не отдельные
/// состояния; reconnecting у медиаканала остаётся connecting, пока комната не
/// подтвердит восстановление.
enum NXCallPhase: String, Equatable {
    case idle
    /// Исходящий: запрос на создание ушёл или сервер уже звонит собеседнику.
    case outgoing
    /// Входящий: предложение пришло по WS или VoIP-push, человек ещё не ответил.
    case incoming
    /// Сервер подтвердил соединение, медиа подключается.
    case connecting
    /// Звонок активен: сервер подтвердил и медиа подключено.
    case active
    /// Терминальная карточка с причиной, закрывается человеком или сама.
    case ended
    /// Реальная ошибка: создать/принять не удалось, показываем причину.
    case failed

    var isLive: Bool {
        self == .outgoing || self == .incoming || self == .connecting || self == .active
    }

    var showsSelfTimer: Bool {
        self == .connecting || self == .active
    }
}

// MARK: - Собеседник

/// Кто на другом конце. Для VoIP-push имени нет вообще (ADR-0009: в payload
/// только opaque ids), поэтому name может быть пустым до ответа
/// `GET /v1/calls/{id}`, а UI до этого показывает «Входящий звонок».
struct NXCallPeer: Equatable {
    var userID: String?
    var name: String
    var username: String
    var avatarURL: String?
    var verified: Bool

    init(userID: String? = nil,
         name: String,
         username: String = "",
         avatarURL: String? = nil,
         verified: Bool = false) {
        self.userID = userID
        self.name = name
        self.username = username
        self.avatarURL = avatarURL
        self.verified = verified
    }

    /// Из профиля сервера. Имя и галочка берутся только из ответа сервера;
    /// отсутствующее имя подставляется из чата, а не выдумывается.
    init(user: APIUser?, fallbackName: String, fallbackUsername: String = "",
         fallbackVerified: Bool = false) {
        if let user {
            self.userID = user.id
            self.name = user.displayName.isEmpty ? fallbackName : user.displayName
            self.username = user.username
            self.avatarURL = user.avatarURL
            self.verified = user.verified ?? fallbackVerified
        } else {
            self.userID = nil
            self.name = fallbackName
            self.username = fallbackUsername
            self.avatarURL = nil
            self.verified = fallbackVerified
        }
    }

    /// Из чата: профиль собеседника в APIChat уже содержит всё нужное.
    init(chat: APIChat) {
        self.init(user: chat.peer,
                  fallbackName: chat.displayTitle,
                  fallbackUsername: chat.peer?.username ?? "",
                  fallbackVerified: chat.peer?.verified ?? false)
    }

    var displayName: String {
        if !name.isEmpty { return name }
        if !username.isEmpty { return "@" + username }
        return "Собеседник"
    }

    /// Известно ли, кто звонит. Для VoIP-push имени нет вообще, и до ответа
    /// `GET /v1/calls/{id}` UI обязан писать «Входящий звонок», а не
    /// придумывать имя.
    var isKnownName: Bool {
        !name.isEmpty
    }

    var handle: String? {
        username.isEmpty ? nil : "@" + username
    }

    /// Догружен ли профиль. Пока false, звонить нельзя: без user_id сервер
    /// не сможет проверить членство в чате.
    var isResolved: Bool {
        if let userID, !userID.isEmpty { return true }
        return false
    }
}

// MARK: - Медиа

/// Состояние медиаканала. Отдельно от фазы: звонок может быть подтверждён
/// сервером, а медиа — недоступно. Приложение обязано показывать это прямо,
/// а не рисовать «говорите».
enum NXCallMediaState: Equatable {
    case pending
    /// Медиа физически невозможно: SDK не подключён или сервер не выдал
    /// параметры. Строка — причина для человека, а не заглушка.
    case unavailable(String)
    case connecting
    case connected
    case failed(String)

    var isConnected: Bool {
        self == .connected
    }

    var isUsable: Bool {
        switch self {
        case .pending, .connecting, .connected: return true
        case .unavailable, .failed: return false
        }
    }

    var shortLabel: String? {
        switch self {
        case .pending: return nil
        case .unavailable(let reason): return reason
        case .connecting: return "Подключаем медиа…"
        case .connected: return nil
        case .failed(let reason): return reason
        }
    }
}

// MARK: - E2EE и аудио

/// Подтверждение прикладного E2EE от SDK. `active` выставляется только после
/// `E2EEState.ok`, а не по факту «ключ передали»: передача ключа ещё не
/// доказывает, что трек реально шифруется.
enum NXCallE2EEState: Equatable {
    case inactive
    case active
    case failed(String)
}

/// Фактический маршрут звука звонка. CallKit и AVAudioSession меняют маршрут
/// сами (подключилась Bluetooth-гарнитура, вынули наушники, включился
/// автомобильный комплект), поэтому UI показывает факт, а не последнюю
/// нажатую кнопку.
enum NXCallAudioRoute: String, Equatable {
    case receiver
    case speaker
    case bluetooth
    case headphones
    case carAudio
    case unknown

    /// Внешнее устройство вывода, а не динамики устройства.
    var isExternal: Bool {
        self == .bluetooth || self == .headphones || self == .carAudio
    }

    var isSpeaker: Bool { self == .speaker }

    /// Подпись для кнопки маршрута. Никаких «Динамик» по умолчанию: пока
    /// сессия не активирована, маршрут неизвестен и честно называется «Звук».
    var shortTitle: String {
        switch self {
        case .receiver: return "Телефон"
        case .speaker: return "Динамик"
        case .bluetooth: return "Bluetooth"
        case .headphones: return "Наушники"
        case .carAudio: return "Авто"
        case .unknown: return "Звук"
        }
    }
}

/// Прерывание аудиосессии системой: входящий GSM-звонок, будильник, Siri.
/// `ended(shouldResume: false)` означает, что система не разрешила вернуть
/// звук, и делать вид, что разговор продолжается, нельзя.
enum NXCallAudioInterruption: Equatable {
    case began
    case ended(shouldResume: Bool)
}

/// Причина завершения звонка на уровне системы/уведомлений. Платформенно
/// нейтральная (на iOS её переводит в CXCallEndedReason адаптер CallKit).
enum NXCallEndReason: Equatable {
    case remoteEnded
    case unanswered
    case declined
    case failed
}

// MARK: - Ошибка

struct NXCallFailure: Equatable {
    let title: String
    let message: String
    /// Можно ли повторить действие тем же нажатием.
    let retryable: Bool
}

// MARK: - Сессия

/// Один звонок от первого нажатия до закрытия карточки. `clientCallID`
/// стабилен и используется как id в SwiftUI; серверный call_id появляется
/// после ответа на create.
struct NXCallSession: Identifiable, Equatable {
    let clientCallID: String
    var callID: String?
    /// Чат звонка. nil до ответа `POST /v1/chats/direct`, когда звонят из
    /// профиля: сервер сам создаёт/находит диалог, и id появляется позже.
    var chatID: String?
    /// Вид звонка. `var`, потому что VoIP-push не несёт audio/video и вид
    /// уточняется ответом `GET /v1/calls/{id}` до ответа на звонок.
    var kind: APICallKind
    var peer: NXCallPeer
    let isCaller: Bool

    /// Последний статус сервера: ringing | active | ended | missed | declined |
    /// busy | failed.
    var status: String
    var startedAt: Date?
    var answeredAt: Date?
    var ringExpiresAt: Date?
    /// Когда медиа реально подключилось. Таймер длительности считается
    /// отсюда, а не от нажатия: время, пока шло соединение, — не разговор.
    var connectedAt: Date?
    var endedAt: Date?
    var endReason: String?

    var livekit: APICallLiveKit?
    var media: NXCallMediaState

    var isMuted: Bool
    var isSpeakerOn: Bool
    var isCameraOn: Bool
    var isFrontCamera: Bool
    /// Прикладное E2EE реально подтверждено SDK (E2EEState.ok), а не просто
    /// «ключ передали». UI не имеет права писать «E2EE», пока это false.
    var isE2EE: Bool
    /// Фактический маршрут звука. Не выводится из isSpeakerOn: Bluetooth и
    /// наушники — тоже «не динамик», но это разные устройства.
    var audioRoute: NXCallAudioRoute
    /// Аудио приостановлено системой (прерывание). Микрофон в этот момент
    /// выключен, и UI обязан это показать, а не рисовать обычный звонок.
    var isAudioInterrupted: Bool

    /// Пояснение, которое не является ошибкой: например, медиа недоступно,
    /// но карточку звонка уже закрыли.
    var notice: String?

    var id: String { clientCallID }

    init(clientCallID: String = UUID().uuidString,
         chatID: String?,
         kind: APICallKind,
         peer: NXCallPeer,
         isCaller: Bool) {
        self.clientCallID = clientCallID
        self.callID = nil
        self.chatID = chatID
        self.kind = kind
        self.peer = peer
        self.isCaller = isCaller
        self.status = "ringing"
        self.media = .pending
        self.isMuted = false
        self.isSpeakerOn = kind == .video
        self.isCameraOn = kind == .video
        self.isFrontCamera = true
        self.isE2EE = false
        self.audioRoute = kind == .video ? .speaker : .receiver
        self.isAudioInterrupted = false
    }

    /// Длительность разговора. nil — медиа ещё не подключилось, и показывать
    /// «00:07» было бы выдумкой.
    func duration(now: Date = Date()) -> TimeInterval? {
        guard let connectedAt else { return nil }
        return max(0, now.timeIntervalSince(connectedAt))
    }

    var isVideo: Bool { kind == .video }
}

// MARK: - Форматирование и причины

enum NXCallText {
    /// 00:07 / 01:23 / 1:02:03.
    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// Строка статуса для исходящего/входящего звонка. Не обещает больше,
    /// чем сказал сервер.
    static func ringingStatus(_ session: NXCallSession, phase: NXCallPhase) -> String {
        switch phase {
        case .outgoing:
            return session.callID == nil ? "Соединяемся с сервером…" : "Вызываем…"
        case .incoming:
            return session.isVideo ? "Входящий видеозвонок" : "Входящий звонок"
        case .connecting:
            return "Соединяем…"
        case .active:
            return duration(session.duration() ?? 0)
        case .ended:
            return endTitle(session)
        case .failed:
            return "Ошибка"
        case .idle:
            return ""
        }
    }

    /// Заголовок терминальной карточки. Никогда не пустой: пользователь уже
    /// потратил время на звонок и должен понять, чем он закончился.
    static func endTitle(_ session: NXCallSession) -> String {
        switch (session.endReason ?? "").lowercased() {
        case "canceled", "cancelled":
            return "Звонок отменён"
        case "declined":
            return session.isCaller ? "Собеседник отклонил звонок" : "Вы отклонили звонок"
        case "timeout":
            return session.isCaller ? "Собеседник не ответил" : "Пропущенный звонок"
        case "busy":
            return "Собеседник сейчас разговаривает"
        case "hangup":
            return "Звонок завершён"
        case "failed":
            return "Не удалось соединиться"
        default:
            break
        }
        switch session.status {
        case "missed": return "Пропущенный звонок"
        case "declined": return session.isCaller ? "Собеседник отклонил звонок" : "Вы отклонили звонок"
        case "busy": return "Собеседник сейчас разговаривает"
        case "failed": return "Не удалось соединиться"
        case "ended": return "Звонок завершён"
        default:
            return session.isCaller ? "Звонок завершён" : "Звонок окончен"
        }
    }

    /// Подпись длительности на терминальной карточке: только если разговор
    /// действительно был.
    static func endSubtitle(_ session: NXCallSession) -> String? {
        guard let started = session.connectedAt, let ended = session.endedAt else {
            return nil
        }
        return "Длительность " + duration(ended.timeIntervalSince(started))
    }

    /// Причина, по которой LiveKit-медиа недоступно. Общая строка, чтобы UI и
    /// лог не расходились.
    static let mediaFeatureName = "LiveKit"

    /// Честный текст ошибки сервера. Коды — из internal/mvp/calls.go.
    static func message(for error: Error) -> String {
        if let apiError = error as? APIError {
            switch apiError.code {
            case "busy":
                // 409 busy значит «занят кто-то из участников»: сервер не
                // уточняет, кто именно, и клиент не должен додумывать.
                return "Звонок невозможен: вы или собеседник уже разговариваете по другому звонку."
            case "call_not_ringing":
                return "Звонок уже не звонит: возможно, его отменили или он завершился."
            case "livekit_unavailable":
                return "Сервер звонков не настроен: LiveKit не сконфигурирован, медиа поднять нечем."
            case "calls_not_supported":
                return "Звонки в группах пока не поддерживаются — только личные диалоги."
            case "system_chat":
                return "Официальный канал NEXUS нельзя вызвать: он принимает только сообщения."
            case "call_not_found", "not_found":
                return "Звонок не найден на сервере."
            case "invalid_kind", "invalid_client_call_id", "invalid_reason", "invalid_before", "invalid_limit":
                return "Клиент передал неверные параметры звонка — обновите приложение."
            case "blocked":
                return "Позвонить этому человеку нельзя: он или вы в блокировке."
            case "forbidden":
                return "Нет доступа к этому звонку."
            case "http_404":
                return "Сервер ещё не поддерживает звонки: эндпоинт /v1/calls не найден."
            case "http_503":
                return "Сервер звонков временно недоступен."
            default:
                return apiError.errorDescription ?? "Сервер отклонил звонок."
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "Нет интернета. Проверьте соединение и попробуйте снова."
            case .timedOut:
                return "Сервер звонков не ответил вовремя."
            case .cannotFindHost, .cannotConnectToHost:
                return "Сервер вообще недоступен: звонок невозможен."
            default:
                return "Сеть подвела: \(urlError.localizedDescription)"
            }
        }
        return error.localizedDescription
    }
}

// MARK: - Лог

/// Отдельный namespace, чтобы сообщения о звонках было легко отфильтровать и
/// они никогда не содержали токенов: сюда передаются только причины.
enum NXCallLog {
    static func info(_ message: String) {
        NexusLog.info("call: \(message)")
    }

    static func error(_ message: String) {
        NexusLog.error("call: \(message)")
    }
}
