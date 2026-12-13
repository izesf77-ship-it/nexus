//
//  MLSDecodeOrderingTests.swift
//  NexusTests
//
//  Регрессия message loss в `MLSChat.decode`: сервер отдаёт историю от новых
//  сообщений к старым, а MLS обрабатывает commit/welcome и application строго
//  хронологически. Старый код шёл по странице в порядке сервера: application
//  до welcome не открывался, а commit, применённый после более поздних
//  application'ов, менял эпоху задним числом — и эти сообщения терялись
//  навсегда (прошлые эпохи ядро не хранит).
//
//  Тесты используют настоящий Rust-MLS через `CryptoBridge.inMemoryForTests`
//  без сети, Keychain и UI: два устройства (и третье для commit'а) с реальными
//  key package / welcome / application-конвертами.
//
//  Ключевого материала в логах нет: ключи живут только в памяти ядра, тестовые
//  plaintext'ы — обычный текст.
//

import Foundation
import XCTest
@testable import Nexus

final class MLSDecodeOrderingTests: XCTestCase {

    // MARK: - Синтетическая история

    private func directChat(id: String) -> APIChat {
        // APIChat декодируется из ответа сервера; минимальный JSON надёжнее
        // memberwise-инициализатора, который меняется вместе с полями модели.
        let json = #"{"id":"\#(id)","type":"direct","unread_count":0,"last_seq":0}"#
        return try! JSONDecoder().decode(APIChat.self, from: Data(json.utf8))
    }

    private func item(id: String,
                      seq: Int64,
                      type: String,
                      payload: [String: Any],
                      chatId: String,
                      sender: String = "user-a",
                      createdAt: String = "2026-01-01T00:00:00Z",
                      deletedAt: String? = nil) -> APIMessage {
        var body: [String: Any] = [
            "message_id": id,
            "chat_id": chatId,
            "chat_seq": seq,
            "sender_id": sender,
            "type": type,
            "payload": payload,
            "created_at": createdAt,
        ]
        if let deletedAt { body["deleted_at"] = deletedAt }
        let data = try! JSONSerialization.data(withJSONObject: body)
        return try! JSONDecoder().decode(APIMessage.self, from: data)
    }

    private func application(_ ciphertext: Data,
                             seq: Int64,
                             chatId: String,
                             id: String? = nil) -> APIMessage {
        item(id: id ?? "app-\(seq)",
             seq: seq,
             type: "mls_application",
             payload: ["ciphertext_hex": ciphertext.hexString],
             chatId: chatId)
    }

    private func commit(_ commit: Data,
                        welcome: Data?,
                        seq: Int64,
                        chatId: String,
                        id: String? = nil) -> APIMessage {
        var payload: [String: Any] = ["commit": commit.base64EncodedString()]
        if let welcome { payload["welcome"] = welcome.base64EncodedString() }
        return item(id: id ?? "commit-\(seq)",
                    seq: seq,
                    type: "mls_commit",
                    payload: payload,
                    chatId: chatId)
    }

    private func inMemory(_ deviceId: String,
                          file: StaticString = #filePath,
                          line: UInt = #line) throws -> CryptoBridge {
        try XCTUnwrap(CryptoBridge.inMemoryForTests(deviceId: deviceId),
                      "in-memory MLS core must open", file: file, line: line)
    }

    private func chatCore(_ bridge: CryptoBridge, userId: String = "user-b") -> MLSChat {
        MLSChat(api: APIClient(baseURL: URL(string: "http://127.0.0.1:1")!),
                crypto: bridge,
                userId: userId)
    }

    private func payload(_ text: String) throws -> Data {
        try JSONEncoder().encode(NXMessagePayload(text: text, media: nil))
    }

    /// NXEK v1: magic/version/kind/epoch, u16-длины group/call, roster+key+
    /// confirmation. Для проверки маршрутизации содержимое хвоста не важно.
    private func callKeyEnvelope(groupId: String, callId: String, epoch: UInt64 = 7) -> Data {
        let group = Data(groupId.utf8)
        let call = Data(callId.utf8)
        var data = Data()
        data.append(contentsOf: [UInt8(ascii: "N"), UInt8(ascii: "X"),
                                 UInt8(ascii: "E"), UInt8(ascii: "K")])
        data.append(UInt8(1)) // version
        data.append(UInt8(1)) // kind: call-key confirmation
        var bigEndianEpoch = epoch.bigEndian
        withUnsafeBytes(of: &bigEndianEpoch) { data.append(contentsOf: $0) }
        data.append(UInt8((group.count >> 8) & 0xff))
        data.append(UInt8(group.count & 0xff))
        data.append(UInt8((call.count >> 8) & 0xff))
        data.append(UInt8(call.count & 0xff))
        data.append(group)
        data.append(call)
        data.append(Data(repeating: 0, count: 96))
        return data
    }

    // MARK: - Главный дефект: порядок страницы

    func testWelcomeIsAppliedBeforeApplicationsEvenWhenPageIsNewestFirst() throws {
        let chatId = "order-welcome-chat"
        let alice = try inMemory("order-welcome-a")
        let bob = try inMemory("order-welcome-b")
        XCTAssertTrue(alice.createGroup(chatId))
        let kp = try XCTUnwrap(bob.keyPackage())
        let addition = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: kp))

        let first = try XCTUnwrap(alice.encrypt(groupId: chatId,
                                                plaintext: try payload("first")))
        let second = try XCTUnwrap(alice.encrypt(groupId: chatId,
                                                 plaintext: try payload("second")))

        // Сервер отдаёт страницу от новых к старым: welcome едет последним
        // элементом массива. Старый decode открывал application'ы до того, как
        // группа появилась, — оба сообщения терялись.
        let page = [
            application(second, seq: 3, chatId: chatId),
            application(first, seq: 2, chatId: chatId),
            commit(addition.commit, welcome: addition.welcome, seq: 1, chatId: chatId),
        ]
        let chat = directChat(id: chatId)
        let mls = chatCore(bob)

        let report = mls.decodeWithReport(page, chat: chat)
        XCTAssertEqual(report.messages.map(\.text), ["first", "second"])
        XCTAssertEqual(report.messages.map(\.seq), [2, 3])
        XCTAssertTrue(report.unresolvedApplications.isEmpty)
        XCTAssertTrue(report.unresolvedCommits.isEmpty)
        XCTAssertEqual(report.appliedCommitCount, 1, "welcome должен быть применён один раз")
        XCTAssertEqual(report.currentEpoch, alice.epoch(groupId: chatId))

        // Публичный контракт `decode` возвращает те же сообщения по seq ASC.
        // Повторно тот же ciphertext не декодируем: MLS-ключи одноразовые.
        XCTAssertEqual(mls.decode([], chat: chat), [])
    }

    func testCommitBetweenApplicationsIsProcessedChronologically() throws {
        let chatId = "order-commit-chat"
        let alice = try inMemory("order-commit-a")
        let bob = try inMemory("order-commit-b")
        let charlie = try inMemory("order-commit-c")
        XCTAssertTrue(alice.createGroup(chatId))

        // bob входит в группу (эпоха 2).
        let bobKP = try XCTUnwrap(bob.keyPackage())
        let welcome1 = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: bobKP))
        XCTAssertTrue(bob.joinGroup(groupId: chatId, welcome: welcome1.welcome))

        // Сообщение «до commit'а» шифруется в эпохе 2.
        let before = try XCTUnwrap(alice.encrypt(groupId: chatId,
                                                 plaintext: try payload("before commit")))

        // Ростер меняется: commit поднимает эпоху до 3 у alice и bob.
        let charlieKP = try XCTUnwrap(charlie.keyPackage())
        let welcome2 = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: charlieKP))
        let after = try XCTUnwrap(alice.encrypt(groupId: chatId,
                                                plaintext: try payload("after commit")))

        // DESC-страница: [app(epoch 3), commit(epoch 2→3), app(epoch 2)].
        // Без хронологической сортировки app(epoch 3) не открывается до commit,
        // а app(epoch 2) — уже после commit (прошлая эпоха стёрта).
        let page = [
            application(after, seq: 4, chatId: chatId),
            commit(welcome2.commit, welcome: welcome2.welcome, seq: 3, chatId: chatId),
            application(before, seq: 2, chatId: chatId),
        ]
        let report = chatCore(bob).decodeWithReport(page, chat: directChat(id: chatId))

        XCTAssertEqual(report.messages.map(\.text), ["before commit", "after commit"])
        XCTAssertEqual(report.messages.map(\.seq), [2, 4],
                       "порядок сообщений для UI остаётся хронологическим")
        XCTAssertTrue(report.unresolvedApplications.isEmpty)
        XCTAssertEqual(report.appliedCommitCount, 1, "commit эпохи 2→3 применён ровно один раз")
    }

    // MARK: - Пропущенный welcome/commit

    func testApplicationWithoutWelcomeIsReportedForBackfillAndNeverRendered() throws {
        let chatId = "order-missing-welcome"
        let alice = try inMemory("order-missing-welcome-a")
        let bob = try inMemory("order-missing-welcome-b")
        XCTAssertTrue(alice.createGroup(chatId))
        let kp = try XCTUnwrap(bob.keyPackage())
        _ = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: kp))
        let ciphertext = try XCTUnwrap(alice.encrypt(groupId: chatId,
                                                     plaintext: try payload("lost?")))

        let mls = chatCore(bob)
        XCTAssertNil(mls.localEpoch(chatId: chatId), "welcome ещё не применён")

        // Страница начинается с application: welcome остался на старой
        // странице. Сообщение не показываем, но и пустым пузырём не рисуем —
        // вызывающий слой получает сигнал догрузить историю.
        let report = mls.decodeWithReport([application(ciphertext, seq: 7, chatId: chatId)],
                                          chat: directChat(id: chatId))
        XCTAssertTrue(report.messages.isEmpty)
        XCTAssertEqual(report.unresolvedApplications.map(\.id), ["app-7"])
        XCTAssertEqual(report.unresolvedMinSeq, 7)
        XCTAssertTrue(report.needsHistoryBackfill)
    }

    func testCommitWithoutWelcomeOnDeviceWithoutGroupRequestsBackfill() throws {
        let chatId = "order-missing-commit-welcome"
        let alice = try inMemory("order-missing-welcome-commit-a")
        let bob = try inMemory("order-missing-welcome-commit-b")
        XCTAssertTrue(alice.createGroup(chatId))
        let kp = try XCTUnwrap(bob.keyPackage())
        let addition = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: kp))

        let report = chatCore(bob).decodeWithReport(
            [commit(addition.commit, welcome: nil, seq: 1, chatId: chatId)],
            chat: directChat(id: chatId)
        )
        XCTAssertEqual(report.unresolvedCommits.map(\.id), ["commit-1"])
        XCTAssertTrue(report.needsHistoryBackfill)
        XCTAssertEqual(report.unresolvedMinSeq, 1)
    }

    func testBackfillThenReprocessingRecoversApplicationInsteadOfLosingIt() throws {
        let chatId = "order-resync-chat"
        let alice = try inMemory("order-resync-a")
        let bob = try inMemory("order-resync-b")
        XCTAssertTrue(alice.createGroup(chatId))
        let kp = try XCTUnwrap(bob.keyPackage())
        let addition = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: kp))
        let ciphertext = try XCTUnwrap(alice.encrypt(groupId: chatId,
                                                     plaintext: try payload("recovered")))

        // Первая страница пришла без welcome: сообщение не открывается, но
        // вызывающий слой получает unresolved и догружает более старую историю.
        let mls = chatCore(bob)
        let chat = directChat(id: chatId)
        let firstPage = [application(ciphertext, seq: 2, chatId: chatId)]
        let first = mls.decodeWithReport(firstPage, chat: chat)
        XCTAssertTrue(first.messages.isEmpty)
        XCTAssertTrue(first.needsHistoryBackfill)

        // Повторный проход после догрузки: welcome (более старый) + тот же
        // application, без повторной расшифровки уже обработанного.
        let second = mls.decodeWithReport(
            [
                application(ciphertext, seq: 2, chatId: chatId),
                commit(addition.commit, welcome: addition.welcome, seq: 1, chatId: chatId),
            ],
            chat: chat
        )
        XCTAssertEqual(second.messages.map(\.text), ["recovered"])
        XCTAssertTrue(second.unresolvedApplications.isEmpty)
        XCTAssertTrue(second.unresolvedCommits.isEmpty)
        XCTAssertEqual(second.unresolvedMinSeq, nil)
    }

    // MARK: - Дубликаты и старые эпохи

    func testReplayedWelcomeCommitIsDuplicateAndFollowingMessageStillDecodes() throws {
        let chatId = "order-duplicate-chat"
        let alice = try inMemory("order-duplicate-a")
        let bob = try inMemory("order-duplicate-b")
        XCTAssertTrue(alice.createGroup(chatId))
        let kp = try XCTUnwrap(bob.keyPackage())
        let addition = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: kp))
        XCTAssertTrue(bob.joinGroup(groupId: chatId, welcome: addition.welcome))
        let ciphertext = try XCTUnwrap(alice.encrypt(groupId: chatId,
                                                     plaintext: try payload("still here")))

        // bob уже в группе, а страница повторно содержит commit, по которому он
        // входил. Это не ошибка и не повод чинить страницу: сообщение после
        // него обязано расшифроваться.
        let report = chatCore(bob).decodeWithReport(
            [
                application(ciphertext, seq: 2, chatId: chatId),
                commit(addition.commit, welcome: addition.welcome, seq: 1, chatId: chatId),
            ],
            chat: directChat(id: chatId)
        )
        XCTAssertEqual(report.messages.map(\.text), ["still here"])
        XCTAssertEqual(report.duplicateCommitCount, 1)
        XCTAssertTrue(report.unresolvedApplications.isEmpty)
        XCTAssertFalse(report.needsHistoryBackfill)
    }

    // MARK: - NXEK и «пустые» конверты

    func testCallKeyEnvelopeIsHandledButNeverBecomesChatMessage() throws {
        let chatId = "order-nxek-chat"
        let alice = try inMemory("order-nxek-a")
        let bob = try inMemory("order-nxek-b")
        XCTAssertTrue(alice.createGroup(chatId))
        let kp = try XCTUnwrap(bob.keyPackage())
        let addition = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: kp))
        XCTAssertTrue(bob.joinGroup(groupId: chatId, welcome: addition.welcome))

        let envelope = callKeyEnvelope(groupId: chatId, callId: "call-1")
        let ciphertext = try XCTUnwrap(alice.encrypt(groupId: chatId, plaintext: envelope))
        MLSChat.callKeyEnvelopeHandler = nil
        defer { MLSChat.callKeyEnvelopeHandler = nil }

        let report = chatCore(bob).decodeWithReport(
            [application(ciphertext, seq: 2, chatId: chatId)],
            chat: directChat(id: chatId)
        )
        XCTAssertTrue(report.messages.isEmpty, "NXEK — служебный конверт, не сообщение чата")
        XCTAssertEqual(report.filteredCallKeyCount, 1)
        XCTAssertTrue(report.handledItemIDs.contains("app-2"))
        XCTAssertTrue(report.unresolvedApplications.isEmpty)
    }

    func testEmptyJSONEnvelopeDoesNotRenderBlankBubble() throws {
        let chatId = "order-empty-chat"
        let alice = try inMemory("order-empty-a")
        let bob = try inMemory("order-empty-b")
        XCTAssertTrue(alice.createGroup(chatId))
        let kp = try XCTUnwrap(bob.keyPackage())
        let addition = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: kp))
        XCTAssertTrue(bob.joinGroup(groupId: chatId, welcome: addition.welcome))

        // v2-конверт без текста и без медиа — не сообщение: пустой пузырь
        // выглядел бы как «не расшифровалось», но им не является.
        let empty = try JSONEncoder().encode(NXMessagePayload(text: nil, media: nil))
        let ciphertext = try XCTUnwrap(alice.encrypt(groupId: chatId, plaintext: empty))
        let report = chatCore(bob).decodeWithReport(
            [application(ciphertext, seq: 2, chatId: chatId)],
            chat: directChat(id: chatId)
        )
        XCTAssertTrue(report.messages.isEmpty)
        XCTAssertTrue(report.unresolvedApplications.isEmpty,
                      "пустой JSON — не повод догружать историю и не потеря ключа")
    }

    func testTombstoneIsHandledWithoutTryingToDecryptItAgain() throws {
        let chatId = "order-tombstone-chat"
        let tombstone = item(id: "deleted-1",
                             seq: 4,
                             type: "mls_application",
                             payload: [:],
                             chatId: chatId,
                             deletedAt: "2026-01-01T00:01:00Z")
        let bridge = try XCTUnwrap(CryptoBridge.inMemoryForTests(deviceId: "order-tombstone"))
        let report = chatCore(bridge).decodeWithReport([tombstone],
                                                       chat: directChat(id: chatId))
        XCTAssertTrue(report.messages.isEmpty)
        XCTAssertTrue(report.handledItemIDs.contains("deleted-1"))
        XCTAssertTrue(report.unresolvedApplications.isEmpty)
        XCTAssertFalse(report.needsHistoryBackfill)
    }

    // MARK: - Read receipt bar

    func testReadThroughSeqNeverPassesUndecodedMLSItem() {
        XCTAssertNil(MLSChat.readThroughSeq(displayedMaxSeq: nil, unresolvedMinSeq: nil))
        XCTAssertNil(MLSChat.readThroughSeq(displayedMaxSeq: 0, unresolvedMinSeq: nil))
        XCTAssertEqual(MLSChat.readThroughSeq(displayedMaxSeq: 12, unresolvedMinSeq: nil), 12)
        // Неразобранное сообщение ниже рубежа: отметить можно только до него.
        XCTAssertEqual(MLSChat.readThroughSeq(displayedMaxSeq: 12, unresolvedMinSeq: 8), 7)
        // Барьер в самом начале: отмечать нечего.
        XCTAssertNil(MLSChat.readThroughSeq(displayedMaxSeq: 12, unresolvedMinSeq: 1))
        // Барьер выше показанного рубежа не мешает: непоказанное и так не read.
        XCTAssertEqual(MLSChat.readThroughSeq(displayedMaxSeq: 5, unresolvedMinSeq: 9), 5)
        // Одинаковые seq (битые данные): не подтверждаем сам барьер.
        XCTAssertEqual(MLSChat.readThroughSeq(displayedMaxSeq: 12, unresolvedMinSeq: 12), 11)
    }

    func testChronologicalSortIsStableAndAscending() {
        let chatId = "order-sort-chat"
        let items = [
            item(id: "c", seq: 3, type: "mls_application", payload: [:], chatId: chatId),
            item(id: "a", seq: 1, type: "mls_commit", payload: [:], chatId: chatId),
            item(id: "b", seq: 2, type: "mls_application", payload: [:], chatId: chatId),
        ]
        XCTAssertEqual(MLSChat.chronological(items).map(\.id), ["a", "b", "c"])
        // Равные seq не должны зависеть от порядка массива.
        let tied = [
            item(id: "z", seq: 5, type: "mls_application", payload: [:], chatId: chatId,
                 createdAt: "2026-01-01T00:00:02Z"),
            item(id: "y", seq: 5, type: "mls_application", payload: [:], chatId: chatId,
                 createdAt: "2026-01-01T00:00:01Z"),
        ]
        XCTAssertEqual(MLSChat.chronological(tied + Array(tied.reversed())).map(\.id),
                       ["y", "y", "z", "z"])
    }
}
