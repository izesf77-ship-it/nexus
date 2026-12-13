//
//  NXCallE2EE.swift
//  NEXUS / NexusCallCore
//
//  Контракт источника E2EE-ключа звонка для общего ядра.
//
//  Настоящий MLS-ключ выводит Rust-ядро через NexusCore (`CryptoBridge`,
//  протокол `NXCallKeyProviding`); общий слой звонка не имеет права трогать
//  MLS-состояние напрямую. Поэтому здесь только протокол + адаптер:
//
//    * `NXCallKeyProviderAdapter` — обёртка над NexusCore `NXCallKeyProviding`
//      (единственный продакшн-путь на iOS и Android). Обе стороны работают на
//      id (groupId/callId), поэтому адаптер — прямой проброс без реконструкции
//      APICall: терминальные переходы знают только id, а не весь payload.
//    * `NXCallE2EEKeyProvider` — легаси-замыкание `(APICall) -> Data?`, которым
//      сегодня NexusApp и юнит-тесты передают ключ. Оно умеет только «дать
//      32 байта»: epoch/envelope/retire у него нет, поэтому сервис обращается
//      к нему напрямую, а не через протокол (см. NXCallService.e2eeKeyMaterial).
//      Такой звонок может стартовать с сырым ключом, но MLS-handshake
//      подтвердить его не может — UI не имеет права показывать «E2EE
//      подтверждён» (docs/calls/E2EE.md §7.5/§8.4).
//
//  Ключ — сырые 32 байта MLS (`NXCallKeyMaterial`), никогда не строка, не
//  логируется и не попадает в NXCallSession/@Published/UI. Ошибка вывода ключа
//  = fail closed: звонок завершается с видимой причиной, plaintext-медиа нет.
//

import Foundation
#if canImport(NexusCore)
import NexusCore
#endif

/// Источник ключа прикладного E2EE для одного звонка.
///
/// Реализация обязана возвращать только проверенный MLS-ключ, привязанный к
/// chat_id/call_id и текущей эпохе. Любая невозможность вывести/проверить ключ
/// — это ошибка, а не nil: «наверное, зашифровано» не E2EE.
@MainActor
protocol NXCallE2EEKeyProviding: AnyObject {
    /// Выводит ключ текущей MLS-эпохи для звонка и его epoch.
    /// `expectedEpoch` — последняя известная эпоха (nil = «текущая»).
    func exportCallKeyMaterial(groupId: String, callId: String,
                               expectedEpoch: UInt64?) throws -> NXCallKeyMaterial
    /// Собирает envelope для handshake через MLS-сообщение (docs/calls/E2EE.md).
    func callKeyEnvelope(groupId: String, callId: String,
                         expectedEpoch: UInt64?) throws -> Data
    /// Проверяет envelope собеседника; возвращает verified материал.
    func acceptCallKeyEnvelope(groupId: String, callId: String,
                               envelope: Data) throws -> NXCallKeyMaterial
    /// Идемпотентное tombstone-действие после любого терминального перехода.
    /// Не бросает: терминальный переход уже случился, ошибка только логируется
    /// реализацией (Rust-ядро tombstones call id идемпотентно).
    func retireCallKey(callId: String)
}

/// Ошибки источника ключа, которые видит человек как причину завершения звонка.
enum NXCallE2EEKeyError: LocalizedError, Equatable {
    case keyUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .keyUnavailable(let reason):
            return "E2EE-ключ звонка недоступен: \(reason) Незашифрованный звонок запрещён."
        }
    }
}

/// Продакшн-адаптер: NexusCore `NXCallKeyProviding` (CryptoBridge) → общий
/// контракт звонка. Сигнатуры совпадают 1:1 (id-базированные), поэтому это
/// прямой проброс: envelope/epoch не теряются, chat_id/call_id не
/// пересобираются из payload.
@MainActor
final class NXCallKeyProviderAdapter: NXCallE2EEKeyProviding {
    private let base: any NXCallKeyProviding

    init(_ base: any NXCallKeyProviding) {
        self.base = base
    }

    func exportCallKeyMaterial(groupId: String, callId: String,
                               expectedEpoch: UInt64?) throws -> NXCallKeyMaterial {
        try base.exportCallKeyMaterial(groupId: groupId,
                                       callId: callId,
                                       expectedEpoch: expectedEpoch)
    }

    func callKeyEnvelope(groupId: String, callId: String,
                         expectedEpoch: UInt64?) throws -> Data {
        try base.callKeyEnvelope(groupId: groupId,
                                 callId: callId,
                                 expectedEpoch: expectedEpoch)
    }

    func acceptCallKeyEnvelope(groupId: String, callId: String,
                               envelope: Data) throws -> NXCallKeyMaterial {
        try base.acceptCallKeyEnvelope(groupId: groupId,
                                       callId: callId,
                                       envelope: envelope)
    }

    func retireCallKey(callId: String) {
        // Идемпотентно по контракту Rust-ядра; ошибку не превращаем в падение
        // звонка: терминальный переход уже случился.
        try? base.retireCallKey(callId: callId)
    }
}

/// Старый вид провайдера: замыкание `(APICall) -> Data?`. Оставлен для
/// source-совместимости: iOS/Android-сборки переходят на протокольный
/// NXCallE2EEKeyProviding, но старый вызов продолжает компилироваться.
///
/// Важно: у замыкания нет эпохи, envelope и retire, поэтому peer-confirmed
/// handshake с ним невозможен — звонок, собранный только на легаси-ключе,
/// провалится по handshake-таймауту (fail closed), а не притворится E2EE.
typealias NXCallE2EEKeyProvider = @MainActor (APICall) -> Data?

/// Отправка готового NXEK-конверта через MLS-сообщение чата.
///
/// `Data` — envelope v1 (docs/calls/E2EE.md §4.1), `String` — groupId MLS
/// (для личного диалога это `chatID`; `callID` уже внутри конверта). Замыкание
/// даёт app/Android-слой: общий сервис не владеет MLS-состоянием и не умеет
/// `crypto.encrypt`/REST, поэтому только передаёт готовые байты.
///
/// Ошибка означает «конверт не ушёл», и для звонка это terminal fail-closed:
/// собеседник не сможет подтвердить эпоху, а без подтверждённой эпохи нет
/// E2EE. Конверт и его байты нельзя логировать, кэшировать в UI/сессии или
/// передавать куда-либо, кроме MLS.
typealias NXCallKeyEnvelopeSender = @MainActor (Data, String) async throws -> Void
