//
//  NexusDiagnosticsTests.swift
//  NEXUSTests
//
//  Тесты общего локального журнала диагностики (ios/Nexus/Core/Log.swift):
//  кольцевой буфер 2000 записей / 5 МБ / 7 суток, сохранение между
//  перезапусками, редактирование секретов/hashing идентификаторов, фильтры,
//  карточка статуса, экспорт без сырых секретов и детектор тройного тапа.
//
//  Живого backend/UI здесь нет: проверяется контракт хранилища, который
//  используют экран «Диагностика», NXCallService и слой сообщений.
//

import Foundation
import XCTest
@testable import Nexus

final class NexusDiagnosticsTests: XCTestCase {

    // MARK: - Хелперы

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nexus-diagnostics-\(UUID().uuidString).json")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - SHA-256 и hashing идентификаторов

    func testHashIDIsTruncatedSHA256() {
        // sha256("abc") = ba7816bf8f01cfea414140de5dae2223...
        XCTAssertEqual(NexusDiagnosticsStore.hashID("abc"), "ba7816bf8f01",
                       "id должен хешироваться SHA-256 и обрезаться до 12 hex")
        XCTAssertEqual(NexusDiagnosticsStore.hashID("call-1").count, 12)
        XCTAssertEqual(NexusDiagnosticsStore.hashID("call-1"),
                       NexusDiagnosticsStore.hashID("call-1"),
                       "хеш детерминирован — по нему можно коррелировать события")
        XCTAssertNotEqual(NexusDiagnosticsStore.hashID("call-1"),
                          NexusDiagnosticsStore.hashID("call-2"))
        XCTAssertEqual(NexusDiagnosticsStore.hashID("   "), "")
        XCTAssertNotEqual(NexusDiagnosticsStore.hashID("call-1"), "call-1")
    }

    // MARK: - Кольцевой буфер 2000

    func testRingKeepsOnlyLatest2000Records() {
        let url = temporaryURL()
        let store = NexusDiagnosticsStore(fileURL: url, now: { self.fixedNow })
        defer {
            store.flush()
            cleanup(url)
        }
        for index in 0..<2005 {
            store.record(.messageReceived, fields: [.messageID: "m-\(index)"])
        }
        XCTAssertEqual(store.totalCount, NexusDiagnosticsStore.maxRecords)
        let all = store.records(filter: .all)
        XCTAssertEqual(all.count, 2000)
        XCTAssertEqual(all.first?.fields["message_id"],
                       NexusDiagnosticsStore.hashID("m-2004"),
                       "новые записи остаются")
        XCTAssertEqual(all.last?.fields["message_id"],
                       NexusDiagnosticsStore.hashID("m-5"),
                       "самые старые вытесняются")
        XCTAssertEqual(all.first?.code, "MESSAGE_RECEIVED")
    }

    // MARK: - 7 суток

    func testRecordsOlderThanSevenDaysAreEvicted() {
        var clock = fixedNow
        let url = temporaryURL()
        let store = NexusDiagnosticsStore(fileURL: url, now: { clock })
        defer {
            store.flush()
            cleanup(url)
        }
        store.record(.callCreated, fields: [.callID: "old"])
        // Сутки спустя запись ещё жива.
        clock = fixedNow.addingTimeInterval(24 * 60 * 60)
        store.record(.callCreated, fields: [.callID: "middle"])
        XCTAssertEqual(store.records(filter: .all).count, 2)
        // Восемь суток спустя первая запись старше 7 суток и вытесняется.
        clock = fixedNow.addingTimeInterval(8 * 24 * 60 * 60)
        let all = store.records(filter: .all)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.fields["call_id"],
                       NexusDiagnosticsStore.hashID("middle"))
        XCTAssertEqual(store.totalCount, 1)
    }

    // MARK: - 5 МБ

    func testByteCapEvictsOldestRecords() {
        let url = temporaryURL()
        let store = NexusDiagnosticsStore(fileURL: url, now: { self.fixedNow })
        defer {
            store.flush()
            cleanup(url)
        }
        // 160-символьные значения без длинных hex/base64-серий: санитайзер их
        // не редактирует, но запись получается объёмной.
        let large = Array(repeating: "lorem ipsum", count: 13).joined(separator: " ")
        var template: [NexusDiagnosticField: String] = [:]
        for field in NexusDiagnosticField.allCases.filter({ !$0.isIdentifier }).prefix(20) {
            template[field] = large
        }
        for index in 0..<2000 {
            var fields = template
            fields[.messageID] = "m-\(index)"
            store.record(.messageReceived, fields: fields)
        }
        XCTAssertLessThanOrEqual(store.storedByteCount, NexusDiagnosticsStore.maxBytes,
                                 "суммарный размер записей не имеет права превышать 5 МБ")
        XCTAssertLessThan(store.totalCount, NexusDiagnosticsStore.maxRecords,
                          "5 МБ должны вытеснить часть записей раньше лимита в 2000")
        XCTAssertGreaterThan(store.totalCount, 0)
        XCTAssertEqual(store.records(filter: .all).first?.fields["message_id"],
                       NexusDiagnosticsStore.hashID("m-1999"),
                       "самая новая запись остаётся")
    }

    // MARK: - Перезапуск

    func testPersistsAcrossRestartAndClearSurvivesRestart() {
        let url = temporaryURL()
        defer { cleanup(url) }
        let clock = fixedNow
        let first = NexusDiagnosticsStore(fileURL: url, now: { clock })
        first.configure(appVersion: "1.2.3", build: "45",
                        platform: "iOS 18.0", apiBase: "https://api.example.test")
        let record = first.record(.callCreated, fields: [
            .callID: "call-1",
            .chatID: "chat-1",
            .kind: "audio"
        ])
        XCTAssertEqual(record.fields["call_id"], NexusDiagnosticsStore.hashID("call-1"))
        XCTAssertFalse(record.fields.values.contains("call-1"),
                       "сырой id не имеет права попасть в запись")
        first.record(.nxekPeerVerified, fields: [.callID: "call-1", .epoch: "1"])
        first.flush()

        let second = NexusDiagnosticsStore(fileURL: url, now: { clock })
        XCTAssertEqual(second.totalCount, 2, "журнал обязан пережить перезапуск")
        let all = second.records(filter: .all)
        XCTAssertEqual(all.first?.code, "NXEK_PEER_VERIFIED")
        XCTAssertEqual(all.first?.fields["call_id"], NexusDiagnosticsStore.hashID("call-1"))
        XCTAssertEqual(all.first?.fields["epoch"], "1")
        let status = second.status()
        XCTAssertEqual(status.appVersion, "1.2.3")
        XCTAssertEqual(status.build, "45")
        XCTAssertEqual(status.platform, "iOS 18.0")
        XCTAssertEqual(status.apiBase, "https://api.example.test")
        XCTAssertEqual(status.lastCallShortID,
                       String(NexusDiagnosticsStore.hashID("call-1").prefix(8)))
        XCTAssertEqual(status.lastMLSEpoch, "1")
        XCTAssertEqual(status.e2eeState, "peer_verified")

        second.clear()
        let third = NexusDiagnosticsStore(fileURL: url, now: { clock })
        XCTAssertEqual(third.totalCount, 0, "очистка обязана пережить перезапуск")
        XCTAssertEqual(third.status().appVersion, "1.2.3",
                       "clear сохраняет сведения о сборке")
    }

    // MARK: - Секреты и allowlist полей

    func testSecretsAreRedactedAndIDsAreHashed() {
        let url = temporaryURL()
        let store = NexusDiagnosticsStore(fileURL: url, now: { self.fixedNow })
        defer {
            store.flush()
            cleanup(url)
        }
        store.configure(appVersion: "1.0", build: "1", platform: "test",
                        apiBase: "https://user:pass@api.example.test/v1?token=abc123")
        let longHex = String(repeating: "ab", count: 32)
        let base64 = "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVphYmNkZWZnaGlqaw=="
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        let cases: [(String, String)] = [
            ("user@example.com", "[redacted]"),
            (longHex, "[redacted]"),
            (base64, "[redacted]"),
            (jwt, "[redacted]"),
            ("Bearer abc.def.ghi", "[redacted]"),
            ("https://api.test/v1?token=secret", "[redacted]"),
            ("NXEK-конверт не логируется", "NXEK-конверт не логируется")
        ]
        for (index, pair) in cases.enumerated() {
            let record = store.record(.messageSendFailed, fields: [
                .reason: pair.0,
                .messageID: "raw-message-\(index)",
                .clientMessageID: "raw-client-\(index)"
            ])
            XCTAssertEqual(record.fields["reason"], pair.1,
                           "значение \(index) должно быть отредактировано/сохранено")
            XCTAssertEqual(record.fields["message_id"],
                           NexusDiagnosticsStore.hashID("raw-message-\(index)"))
            XCTAssertEqual(record.fields["client_msg_id"],
                           NexusDiagnosticsStore.hashID("raw-client-\(index)"))
            XCTAssertNotEqual(record.fields["message_id"], "raw-message-\(index)")
        }

        // В запись нельзя положить ключ вне allowlist: ключи — перечисление,
        // а сохранённые поля — только его rawValue.
        let allowed = Set(NexusDiagnosticField.allCases.map(\.rawValue))
        for record in store.records() {
            XCTAssertTrue(Set(record.fields.keys).isSubset(of: allowed))
        }

        // API base: без query/userinfo; сырые секреты не сохранены.
        let api = store.status().apiBase
        XCTAssertFalse(api.contains("token="), api)
        XCTAssertFalse(api.contains("pass"), api)
        XCTAssertTrue(api.hasPrefix("https://api.example.test"), api)

        // Экспорт не содержит сырых идентификаторов и секретов.
        let export = store.exportText()
        XCTAssertFalse(export.contains("raw-message-0"), export)
        XCTAssertFalse(export.contains("raw-client-0"), export)
        XCTAssertFalse(export.contains("user@example.com"), export)
        XCTAssertFalse(export.contains(longHex), export)
        XCTAssertFalse(export.contains(jwt), export)
        XCTAssertTrue(export.contains("MESSAGE_SEND_FAILED"))
        XCTAssertTrue(export.contains(NexusDiagnosticsStore.hashID("raw-message-0")))
    }

    func testFreeTextIsSanitizedAndTruncated() {
        let url = temporaryURL()
        let store = NexusDiagnosticsStore(fileURL: url, now: { self.fixedNow })
        defer {
            store.flush()
            cleanup(url)
        }
        let long = String(repeating: "word ", count: 60)
        let record = store.record(.messageSendFailed, fields: [
            .reason: "line1\nline2\t\u{0007}end",
            .missing: long
        ])
        XCTAssertEqual(record.fields["reason"], "line1 line2 end",
                       "управляющие символы вырезаются, пробелы схлопываются")
        let missing = record.fields["missing"] ?? ""
        XCTAssertEqual(missing.count, 161, "160 символов + многоточие")
        XCTAssertTrue(missing.hasSuffix("…"))
        // Обычная короткая строка не портится.
        let short = store.record(.messageReceived, fields: [.reason: "ok, 2 items"])
        XCTAssertEqual(short.fields["reason"], "ok, 2 items")
    }

    // MARK: - Фильтры и поиск

    func testFiltersSelectByCategoryLevelAndSearch() {
        let url = temporaryURL()
        let store = NexusDiagnosticsStore(fileURL: url, now: { self.fixedNow })
        defer {
            store.flush()
            cleanup(url)
        }
        store.record(.callCreated, fields: [.callID: "c1"])
        store.record(.callFailed, result: "failed", fields: [.callID: "c1", .reason: "network"])
        store.record(.e2eeGateOpened, fields: [.callID: "c1"])
        store.record(.mlsDecryptStarted)
        store.record(.nxekPeerVerified, fields: [.callID: "c1"])
        store.record(.messageReceived, fields: [.messageID: "m1"])
        store.record(.messageSendFailed, result: "failed", fields: [.messageID: "m1"])
        store.record(.readReceiptSent, fields: [.chatID: "chat-1"])
        store.record(.wsEventReceived, fields: [.eventSeq: "7"])
        store.record(.sessionSignedIn)

        XCTAssertEqual(store.records(filter: .all).count, 10)
        XCTAssertEqual(Set(store.records(filter: .errors).map(\.code)),
                       ["CALL_FAILED", "MESSAGE_SEND_FAILED"])
        XCTAssertEqual(Set(store.records(filter: .calls).map(\.code)),
                       ["CALL_CREATED", "CALL_FAILED", "E2EE_GATE_OPENED"])
        XCTAssertEqual(Set(store.records(filter: .e2eeMLS).map(\.code)),
                       ["MLS_DECRYPT_STARTED", "NXEK_PEER_VERIFIED"])
        XCTAssertEqual(Set(store.records(filter: .messages).map(\.code)),
                       ["MESSAGE_RECEIVED", "MESSAGE_SEND_FAILED"])
        XCTAssertEqual(Set(store.records(filter: .deliveryRead).map(\.code)),
                       ["READ_RECEIPT_SENT"])
        XCTAssertEqual(Set(store.records(filter: .network).map(\.code)),
                       ["WS_EVENT_RECEIVED", "SESSION_SIGNED_IN"])
        XCTAssertEqual(store.records(filter: .all, search: "NXEK").map(\.code),
                       ["NXEK_PEER_VERIFIED"])
        XCTAssertEqual(store.records(filter: .all, search: "WS_EVENT_RECEIVED").map(\.code),
                       ["WS_EVENT_RECEIVED"])
        XCTAssertTrue(store.records(filter: .all, search: "нет-такого-события").isEmpty)
    }

    // MARK: - Статус и счётчики по call_id

    func testStatusDerivesFromLatestEventsAndCountsByCallID() {
        let url = temporaryURL()
        let store = NexusDiagnosticsStore(fileURL: url, now: { self.fixedNow })
        defer {
            store.flush()
            cleanup(url)
        }
        store.configure(appVersion: "2.0", build: "7",
                        platform: "iOS", apiBase: "https://api.test")
        store.record(.sessionRestored)
        store.record(.wsConnected)
        store.record(.callCreated, fields: [.callID: "call-1", .chatID: "chat-1"])
        store.record(.mlsCallKeyExported, fields: [.callID: "call-1", .epoch: "1"])
        store.record(.nxekSendStarted, fields: [.callID: "call-1", .epoch: "1"])
        store.record(.nxekParsed, fields: [.callID: "call-1", .epoch: "1"])
        store.record(.nxekParsed, fields: [.callID: "call-1", .epoch: "1"])
        store.record(.nxekPeerVerified, fields: [.callID: "call-1", .epoch: "1"])
        store.record(.e2eeGateOpened, fields: [.callID: "call-1", .epoch: "1"])

        var status = store.status()
        XCTAssertEqual(status.appVersion, "2.0")
        XCTAssertEqual(status.wsState, "connected")
        XCTAssertEqual(status.sessionState, "signedIn")
        XCTAssertEqual(status.lastCallShortID,
                       String(NexusDiagnosticsStore.hashID("call-1").prefix(8)))
        XCTAssertEqual(status.lastMLSEpoch, "1")
        XCTAssertEqual(status.e2eeState, "gate_open")
        XCTAssertEqual(status.lastHandshakeStage, "E2EE_GATE_OPENED")
        XCTAssertNil(status.lastError)
        XCTAssertEqual(store.totalCount(.nxekParsed, idField: .callID, idValue: "call-1"), 2)
        XCTAssertEqual(store.totalCount(.nxekParsed, idField: .callID, idValue: "call-2"), 0)
        XCTAssertEqual(store.totalCount(.nxekParsed), 2)

        store.record(.e2eeHandshakeTimeout, result: "timeout",
                     fields: [.callID: "call-1", .epoch: "1"])
        status = store.status()
        XCTAssertEqual(status.e2eeState, "timed_out")
        XCTAssertEqual(status.lastError, "E2EE_HANDSHAKE_TIMEOUT: timeout")
        XCTAssertEqual(status.lastHandshakeStage, "E2EE_HANDSHAKE_TIMEOUT")

        // Пустой configure не затирает уже известные сведения о сборке.
        store.configure()
        XCTAssertEqual(store.status().appVersion, "2.0")
        XCTAssertEqual(store.status().platform, "iOS")
    }

    // MARK: - Тройной тап

    func testTripleTapDetector() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var detector = NexusTripleTapDetector(window: 1.0)
        XCTAssertFalse(detector.registerTap(at: t0))
        XCTAssertFalse(detector.registerTap(at: t0.addingTimeInterval(0.2)))
        XCTAssertTrue(detector.registerTap(at: t0.addingTimeInterval(0.4)),
                      "третий тап в окне открывает диагностику")
        // После срабатывания серия начинается заново.
        XCTAssertFalse(detector.registerTap(at: t0.addingTimeInterval(0.5)))
        XCTAssertFalse(detector.registerTap(at: t0.addingTimeInterval(0.6)))
        XCTAssertTrue(detector.registerTap(at: t0.addingTimeInterval(0.7)))

        // Медленные тапы не считаются тройным тапом.
        var slow = NexusTripleTapDetector(window: 0.5)
        XCTAssertFalse(slow.registerTap(at: t0))
        XCTAssertFalse(slow.registerTap(at: t0.addingTimeInterval(0.6)))
        XCTAssertFalse(slow.registerTap(at: t0.addingTimeInterval(1.2)))
        XCTAssertFalse(slow.registerTap(at: t0.addingTimeInterval(1.4)))
        XCTAssertTrue(slow.registerTap(at: t0.addingTimeInterval(1.6)))

        // Одиночный и двойной тап ничего не открывают (обычное поведение
        // вкладки «Чаты» сохраняется).
        var single = NexusTripleTapDetector()
        XCTAssertFalse(single.registerTap(at: t0))
        XCTAssertFalse(single.registerTap(at: t0.addingTimeInterval(0.3)))
        single.reset()
        XCTAssertFalse(single.registerTap(at: t0.addingTimeInterval(0.4)))
        XCTAssertFalse(single.registerTap(at: t0.addingTimeInterval(0.5)))
        XCTAssertTrue(single.registerTap(at: t0.addingTimeInterval(0.6)))
    }

    // MARK: - Фасад

    func testFacadeRecordsAndFindsBySearch() {
        let token = "facade-\(UUID().uuidString.prefix(8))"
        NexusDiagnostics.record(.nxekPeerVerified, result: "ok", fields: [
            .callID: token,
            .epoch: "3"
        ])
        let found = NexusDiagnostics.records(filter: .all,
                                             search: NexusDiagnostics.hashID(token))
        XCTAssertTrue(found.contains { $0.code == "NXEK_PEER_VERIFIED" && $0.fields["epoch"] == "3" },
                      "запись фасада должна находиться по хешированному call_id")
        XCTAssertFalse(found.contains { $0.fields.values.contains(token) },
                       "сырой идентификатор не должен встречаться в полях")
    }
}
