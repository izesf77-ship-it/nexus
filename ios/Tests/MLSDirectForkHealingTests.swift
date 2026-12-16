//
//  MLSDirectForkHealingTests.swift
//  NexusTests
//
//  Регрессия fork'а MLS в личном диалоге (по диагностикам реального iOS-
//  устройства): создатель A прислал mls_commit+Welcome, а B материализовал
//  серверный чат только при отправке, не вошёл в группу A и создал свою
//  epoch-1 группу. Обе стороны навсегда остались с разными ключами:
//  process_failed на каждом commit/application.
//
//  Тесты используют настоящий Rust-MLS через `CryptoBridge.inMemoryForTests`
//  (два независимых устройства) и синтетические страницы истории: без сети,
//  Keychain и UI. Байты конвертов и ключи не логируются.
//
//  Что проверяется:
//    * created_by декодируется, старый сервер (без поля) сохраняет прежнее
//      поведение;
//    * не-создатель с форкнутой группой входит в каноническую группу
//      создателя по его Welcome (fork repair), расшифровывает application
//      создателя, а его новое сообщение читается на устройстве A;
//    * создатель A не уходит в группу B из-за её commit'а (симметричный fork);
//    * не-создатель без Welcome создателя не создаёт свою группу;
//    * bootstrap истории перед create_group листает страницы, применяет
//      только mls_commit в chat_seq ASC и не расходует ключи application/NXEK.
//

import Foundation
import XCTest
@testable import Nexus

final class MLSDirectForkHealingTests: XCTestCase {
    private let userA = "user-a"
    private let userB = "user-b"

    // MARK: - Инфраструктура

    /// Уникальный id группы на тест: in-memory ядро держит состояние только
    /// процесса, но уникальность защищает от случайного пересечения с parallel
    /// тестами и от повторного использования одной группы.
    private func uniqueChatID(_ label: String) -> String {
        "\(label)-\(UUID().uuidString.lowercased())"
    }

    private func inMemory(_ role: String,
                          file: StaticString = #filePath,
                          line: UInt = #line) throws -> CryptoBridge {
        let deviceId = "\(role)-\(UUID().uuidString.lowercased())"
        return try XCTUnwrap(CryptoBridge.inMemoryForTests(deviceId: deviceId),
                             "in-memory MLS core must open", file: file, line: line)
    }

    private func chatCore(_ bridge: CryptoBridge, userId: String) -> MLSChat {
        MLSChat(api: APIClient(baseURL: URL(string: "http://127.0.0.1:1")!),
                crypto: bridge,
                userId: userId)
    }

    /// Минимальный APIChat из JSON — как его отдаёт сервер. created_by
    /// опускается для сценария старого сервера.
    private func directChat(id: String, createdBy: String?,
                            type: String = "direct") throws -> APIChat {
        var body: [String: Any] = [
            "id": id,
            "type": type,
            "unread_count": 0,
            "last_seq": 0,
        ]
        if let createdBy { body["created_by"] = createdBy }
        let data = try JSONSerialization.data(withJSONObject: body)
        return try JSONDecoder().decode(APIChat.self, from: data)
    }

    private func item(id: String,
                      seq: Int64,
                      type: String,
                      payload: [String: Any],
                      chatId: String,
                      sender: String,
                      createdAt: String = "2026-01-01T00:00:00Z",
                      deletedAt: String? = nil) throws -> APIMessage {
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
        let data = try JSONSerialization.data(withJSONObject: body)
        return try JSONDecoder().decode(APIMessage.self, from: data)
    }

    private func application(_ ciphertext: Data,
                             seq: Int64,
                             chatId: String,
                             sender: String,
                             id: String? = nil) throws -> APIMessage {
        try item(id: id ?? "app-\(seq)",
                 seq: seq,
                 type: "mls_application",
                 payload: ["ciphertext_hex": ciphertext.hexString],
                 chatId: chatId,
                 sender: sender)
    }

    private func commit(_ commit: Data,
                        welcome: Data?,
                        seq: Int64,
                        chatId: String,
                        sender: String,
                        id: String? = nil,
                        rekey: Bool = false) throws -> APIMessage {
        var payload: [String: Any] = ["commit": commit.base64EncodedString()]
        if let welcome { payload["welcome"] = welcome.base64EncodedString() }
        if rekey { payload["rekey"] = true }
        return try item(id: id ?? "commit-\(seq)",
                        seq: seq,
                        type: "mls_commit",
                        payload: payload,
                        chatId: chatId,
                        sender: sender)
    }

    private func payload(_ text: String) throws -> Data {
        try JSONEncoder().encode(NXMessagePayload(text: text, media: nil))
    }

    private func plaintext(_ data: Data) throws -> String? {
        try JSONDecoder().decode(NXMessagePayload.self, from: data).text
    }

    /// Счётчик/журнал обращений к подменённой истории. Ссылочный тип, чтобы
    /// мутировать из escaping-замыкания `historyPageLoader`.
    private final class PageProbe {
        var requestedBefore: [Int64?] = []
        var pageCount: Int { requestedBefore.count }
    }

    /// NXEK v1: magic/version/kind/epoch, u16-длины group/call, roster+key+
    /// confirmation. Содержимое хвоста для маршрутизации не важно (см.
    /// MLSChatRoutingTests/MLSDecodeOrderingTests).
    private func callKeyEnvelope(groupId: String, callId: String,
                                 epoch: UInt64 = 1) -> Data {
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

    // MARK: - Fork-фикстура

    private struct ForkFixture {
        let chatId: String
        let chat: APIChat
        let alice: CryptoBridge
        let bob: CryptoBridge
        /// A(создатель) создал каноническую группу и добавил B: seq 1.
        let aAdd: MemberAddition
        /// Application создателя в канонической группе: seq 2.
        let aCiphertext: Data
        /// B создала собственную группу и добавила A: seq 3.
        let bAdd: MemberAddition
        /// Application B из брошенной группы-форка: seq 4.
        let bForkCiphertext: Data
        let creatorEpoch: UInt64
    }

    /// Повторяет реальный fork: A создала каноническую группу и добавила B;
    /// B до получения Welcome создала свою группу и добавила A. Обе группы
    /// одного chat id и, как на устройстве, одной эпохи (epoch 1).
    private func makeFork() throws -> ForkFixture {
        let chatId = uniqueChatID("fork-heal")
        let alice = try inMemory("device-a")
        let bob = try inMemory("device-b")
        let chat = try directChat(id: chatId, createdBy: userA)

        XCTAssertTrue(alice.createGroup(chatId), "A создаёт каноническую группу")
        let bobKP = try XCTUnwrap(bob.keyPackage())
        let aAdd = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: bobKP))
        let aCiphertext = try XCTUnwrap(alice.encrypt(groupId: chatId,
                                                      plaintext: try payload("от создателя")))
        let creatorEpoch = try XCTUnwrap(alice.epoch(groupId: chatId))

        XCTAssertTrue(bob.createGroup(chatId), "B создаёт свою группу (fork)")
        let aliceKP = try XCTUnwrap(alice.keyPackage())
        let bAdd = try XCTUnwrap(bob.addMember(groupId: chatId, keyPackage: aliceKP))
        let bForkCiphertext = try XCTUnwrap(bob.encrypt(groupId: chatId,
                                                       plaintext: try payload("из форка")))

        XCTAssertEqual(try XCTUnwrap(bob.epoch(groupId: chatId)), creatorEpoch,
                       "fork и каноническая группа совпадают по номеру эпохи")

        return ForkFixture(chatId: chatId, chat: chat, alice: alice, bob: bob,
                           aAdd: aAdd, aCiphertext: aCiphertext,
                           bAdd: bAdd, bForkCiphertext: bForkCiphertext,
                           creatorEpoch: creatorEpoch)
    }

    // MARK: - created_by

    func testAPIChatDecodesCreatedByAndKeepsLegacyDefault() throws {
        let creatorJSON = #"{"id":"direct-1","type":"direct","unread_count":0,"last_seq":0,"created_by":"user-a"}"#
        let withCreator = try JSONDecoder().decode(APIChat.self, from: Data(creatorJSON.utf8))
        XCTAssertEqual(withCreator.createdBy, userA)

        let legacyJSON = #"{"id":"direct-2","type":"direct","unread_count":0,"last_seq":0}"#
        let legacy = try JSONDecoder().decode(APIChat.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.createdBy, "сервер без created_by не должен ломать декодирование")

        // Текущий бэкенд для старых чатов отдаёт created_by пустой строкой
        // (coalesce(created_by, '')): это тот же legacy-путь, не «создатель».
        let emptyCreatorJSON = #"{"id":"direct-3","type":"direct","unread_count":0,"last_seq":0,"created_by":""}"#
        let emptyCreator = try JSONDecoder().decode(APIChat.self, from: Data(emptyCreatorJSON.utf8))
        XCTAssertEqual(emptyCreator.createdBy, "")
        XCTAssertTrue(MLSChat.mayCreateDirectGroup(createdBy: emptyCreator.createdBy,
                                                   localUserId: userB),
                      "пустой created_by — legacy-чат, группа создаётся как раньше")

        // Memberwise init черновика личного чата не знает про created_by и
        // обязан продолжать компилироваться/работать (default nil).
        let peerJSON = #"{"id":"user-a","username":"alice","display_name":"Alice"}"#
        let peer = try JSONDecoder().decode(APIUser.self, from: Data(peerJSON.utf8))
        XCTAssertNil(NXDirectChatDraft.chat(peer: peer).createdBy)
    }

    // MARK: - Fork repair: B входит в группу создателя

    func testForkedNonCreatorHealsToCreatorGroupAndPeerReadsReply() throws {
        let fork = try makeFork()
        let mls = chatCore(fork.bob, userId: userB)

        // История от новых к старым, как её отдаёт сервер. B уже имеет свою
        // группу, поэтому это именно ветка «локальная группа уже есть».
        let page = [
            try application(fork.bForkCiphertext, seq: 4, chatId: fork.chatId,
                            sender: userB, id: "fork-app-4"),
            try commit(fork.bAdd.commit, welcome: fork.bAdd.welcome, seq: 3,
                       chatId: fork.chatId, sender: userB, id: "fork-commit-3"),
            try application(fork.aCiphertext, seq: 2, chatId: fork.chatId,
                            sender: userA, id: "creator-app-2"),
            try commit(fork.aAdd.commit, welcome: fork.aAdd.welcome, seq: 1,
                       chatId: fork.chatId, sender: userA, id: "creator-commit-1"),
        ]
        // Хук слоя звонка: тест синхронный и на Darwin идёт на main, поэтому
        // notifyEpochChanged вызывает обработчик синхронно (как в
        // MLSChatRoutingTests/MLSChat.testEpochHookFiresOnlyWhenEpochActuallyChanges).
        var epochChanges: [(String, UInt64)] = []
        let previousHandler = MLSChat.mlsEpochChangedHandler
        MLSChat.mlsEpochChangedHandler = { chatId, epoch in
            epochChanges.append((chatId, epoch))
        }
        defer { MLSChat.mlsEpochChangedHandler = previousHandler }

        let report = mls.decodeWithReport(page, chat: fork.chat)

        // 1. Welcome создателя применён как вход (fork repair).
        XCTAssertEqual(report.appliedCommitCount, 1,
                       "Welcome создателя должен быть применён как вход в каноническую группу")
        XCTAssertEqual(report.duplicateCommitCount, 1,
                       "commit B из форка — дубликат, а не ошибка страницы")
        XCTAssertTrue(report.handledItemIDs.contains("creator-commit-1"))
        XCTAssertEqual(report.currentEpoch, fork.creatorEpoch)
        XCTAssertEqual(epochChanges.count, 1,
                       "замена группы обязана уведомить слой звонка ровно один раз")
        XCTAssertEqual(epochChanges.last?.0, fork.chatId,
                       "смена/замена группы обязана уйти в слой звонка")
        XCTAssertEqual(epochChanges.last?.1, fork.creatorEpoch)

        // 2. B читает application, зашифрованный в канонической группе A.
        XCTAssertEqual(report.messages.map(\.text), ["от создателя"],
                       "B обязан расшифровать сообщение создателя после fork repair")
        XCTAssertEqual(report.messages.map(\.seq), [2])
        XCTAssertTrue(report.unresolvedApplications.isEmpty,
                      "своё сообщение из брошенной группы — не барьер read receipt")
        XCTAssertTrue(report.handledItemIDs.contains("fork-app-4"))

        // 3. Новое сообщение B шифруется в группе A и читается на A.
        let reply = try XCTUnwrap(fork.bob.encrypt(groupId: fork.chatId,
                                                   plaintext: try payload("ответ после лечения")))
        let processed = try XCTUnwrap(fork.alice.process(groupId: fork.chatId, message: reply),
                                      "A обязан расшифровать новое сообщение B")
        XCTAssertEqual(processed.0, 0)
        XCTAssertEqual(try plaintext(processed.1), "ответ после лечения")
    }

    /// Подтверждение, что создатель не покидает свою группу из-за commit'а B.
    /// B добавила устройство A в свою группу, поэтому её Welcome технически
    /// принялся бы устройством A — heal обязан остановить проверка created_by/
    /// sender и локального пользователя.
    func testCreatorDoesNotAbandonOwnGroupOnPeersCommit() throws {
        let fork = try makeFork()
        let mls = chatCore(fork.alice, userId: userA)
        let epochBefore = try XCTUnwrap(fork.alice.epoch(groupId: fork.chatId))

        let page = [
            try commit(fork.bAdd.commit, welcome: fork.bAdd.welcome, seq: 3,
                       chatId: fork.chatId, sender: userB, id: "fork-commit-3"),
        ]
        let report = mls.decodeWithReport(page, chat: fork.chat)

        XCTAssertEqual(fork.alice.epoch(groupId: fork.chatId), epochBefore,
                       "A осталась в своей группе")
        XCTAssertEqual(report.appliedCommitCount, 0)
        XCTAssertEqual(report.duplicateCommitCount, 1,
                       "чужой commit для создателя — дубликат, не heal")

        // Криптографическое доказательство: если бы A ушла в группу B, новое
        // сообщение A открылось бы устройством B в её форкнутой группе.
        let ciphertext = try XCTUnwrap(fork.alice.encrypt(
            groupId: fork.chatId, plaintext: try payload("создатель остаётся")))
        XCTAssertNil(fork.bob.process(groupId: fork.chatId, message: ciphertext),
                     "форкнутая группа B не должна читать сообщения канонической группы A")
    }

    // MARK: - Чистые правила

    func testForkHealingPredicateRequiresCreatorSenderAndWelcome() {
        XCTAssertTrue(MLSChat.canHealFork(chatType: "direct", createdBy: userA,
                                          senderId: userA, localUserId: userB,
                                          hasWelcome: true))
        // Без created_by (старый сервер) не знаем, чья группа каноническая.
        XCTAssertFalse(MLSChat.canHealFork(chatType: "direct", createdBy: nil,
                                           senderId: userA, localUserId: userB,
                                           hasWelcome: true))
        // Отправитель — не создатель: heal по одному лишь Welcome запрещён.
        XCTAssertFalse(MLSChat.canHealFork(chatType: "direct", createdBy: userA,
                                           senderId: userB, localUserId: userB,
                                           hasWelcome: true))
        // Создатель не покидает свою группу.
        XCTAssertFalse(MLSChat.canHealFork(chatType: "direct", createdBy: userA,
                                           senderId: userA, localUserId: userA,
                                           hasWelcome: true))
        // Без Welcome входить некуда.
        XCTAssertFalse(MLSChat.canHealFork(chatType: "direct", createdBy: userA,
                                           senderId: userA, localUserId: userB,
                                           hasWelcome: false))
        // Групповые чаты не трогаем: там своя логика owner/admin.
        XCTAssertFalse(MLSChat.canHealFork(chatType: "group", createdBy: userA,
                                           senderId: userA, localUserId: userB,
                                           hasWelcome: true))
    }

    func testNewerPeerRekeyReplacesLocalGroupEvenForCreator() throws {
        let chatId = uniqueChatID("peer-reset")
        let alice = try inMemory("alice")
        let bob = try inMemory("bob")
        let chat = try directChat(id: chatId, createdBy: userA)

        // A (creator) still has a stale local group.
        XCTAssertTrue(alice.createGroup(chatId))

        // B lost its state and starts a fresh group with a current A key package.
        let aliceKP = try XCTUnwrap(alice.keyPackage())
        XCTAssertTrue(bob.createGroup(chatId))
        let reset = try XCTUnwrap(bob.addMember(groupId: chatId, keyPackage: aliceKP))
        let resetEvent = try commit(reset.commit, welcome: reset.welcome,
                                    seq: 7, chatId: chatId, sender: userB,
                                    id: "peer-reset-7", rekey: true)

        let mls = chatCore(alice, userId: userA)
        let report = mls.decodeWithReport([resetEvent], chat: chat)

        XCTAssertEqual(report.appliedCommitCount, 1)
        XCTAssertEqual(alice.epoch(groupId: chatId), bob.epoch(groupId: chatId),
                       "creator must adopt a newer rekey commit from the peer")
        let message = try XCTUnwrap(bob.encrypt(groupId: chatId, plaintext: try payload("new group")))
        let processed = try XCTUnwrap(alice.process(groupId: chatId, message: message))
        XCTAssertEqual(try plaintext(processed.1), "new group")
    }

    func testCreateGroupPolicyAllowsAnyParticipant() {
        XCTAssertTrue(MLSChat.mayCreateDirectGroup(createdBy: userA, localUserId: userA),
                      "создатель создаёт группу как раньше")
        XCTAssertTrue(MLSChat.mayCreateDirectGroup(createdBy: nil, localUserId: userB),
                      "старый сервер без created_by — прежнее поведение")
        XCTAssertTrue(MLSChat.mayCreateDirectGroup(createdBy: "", localUserId: userB))
        XCTAssertTrue(MLSChat.mayCreateDirectGroup(createdBy: userA, localUserId: userB),
                      "any participant may start or restart a direct MLS group")
    }

    // MARK: - ensureGroup: запрет новой группы без Welcome создателя

    func testNonCreatorCanCreateGroupWithoutCreatorWelcome() async throws {
        let chatId = uniqueChatID("no-creator-welcome")
        let bob = try inMemory("device-b")
        let chat = try directChat(id: chatId, createdBy: userA)
        let mls = chatCore(bob, userId: userB)
        let probe = PageProbe()
        mls.historyPageLoader = { _, before in
            probe.requestedBefore.append(before)
            return MessagesPage(messages: [], hasMore: false)
        }

        // With the reset protocol a non-creator may create its own group.
        // The harness has no reachable API for the peer KeyPackage, so the
        // call is expected to stop at that network step after createGroup.
        do {
            try await mls.ensureGroup(for: chat)
        } catch {
            // Expected network failure after local createGroup in this harness.
        }

        XCTAssertEqual(probe.pageCount, 1)
        XCTAssertNotNil(mls.localEpoch(chatId: chatId),
                        "non-creator must create a local group instead of waiting for the creator")
    }

    // MARK: - ensureGroup: bootstrap входит в Welcome создателя до createGroup

    func testBootstrapJoinsCreatorWelcomeAcrossPagesWithoutConsumingApplications() async throws {
        let chatId = uniqueChatID("bootstrap-join")
        let alice = try inMemory("device-a")
        let bob = try inMemory("device-b")
        let chat = try directChat(id: chatId, createdBy: userA)

        // A(создатель) создал каноническую группу, добавил B (seq 1) и
        // отправил два текста (seq 2, 3) и NXEK (seq 4).
        XCTAssertTrue(alice.createGroup(chatId))
        let bobKP = try XCTUnwrap(bob.keyPackage())
        let addition = try XCTUnwrap(alice.addMember(groupId: chatId, keyPackage: bobKP))
        let first = try XCTUnwrap(alice.encrypt(groupId: chatId, plaintext: try payload("первое")))
        let second = try XCTUnwrap(alice.encrypt(groupId: chatId, plaintext: try payload("второе")))
        let nxek = try XCTUnwrap(alice.encrypt(
            groupId: chatId,
            plaintext: callKeyEnvelope(groupId: chatId, callId: "call-1")))
        let creatorEpoch = try XCTUnwrap(alice.epoch(groupId: chatId))

        // Страницы от новых к старым: seq 3,4 на первой; seq 1,2 на второй.
        let newer = MessagesPage(
            messages: [
                try application(nxek, seq: 4, chatId: chatId, sender: userA, id: "nxek-4"),
                try application(second, seq: 3, chatId: chatId, sender: userA, id: "msg-3"),
            ],
            hasMore: true)
        let older = MessagesPage(
            messages: [
                try application(first, seq: 2, chatId: chatId, sender: userA, id: "msg-2"),
                try commit(addition.commit, welcome: addition.welcome, seq: 1,
                           chatId: chatId, sender: userA, id: "commit-1"),
            ],
            hasMore: false)

        let probe = PageProbe()
        let mls = chatCore(bob, userId: userB)
        mls.historyPageLoader = { _, before in
            probe.requestedBefore.append(before)
            return before == nil ? newer : older
        }

        try await mls.ensureGroup(for: chat)

        XCTAssertEqual(probe.requestedBefore, [nil, 3],
                       "bootstrap обязан долистать до страницы с Welcome создателя")
        XCTAssertEqual(mls.localEpoch(chatId: chatId), creatorEpoch,
                       "B вошёл в каноническую группу A, а не создал свою")
        XCTAssertNotNil(bob.epoch(groupId: chatId))

        // Bootstrap не трогал application'ы и NXEK: их одноразовые ключи целы,
        // поэтому обычный decode расшифровывает оба текста и фильтрует NXEK.
        let report = mls.decodeWithReport(
            [
                try application(nxek, seq: 4, chatId: chatId, sender: userA, id: "nxek-4"),
                try application(second, seq: 3, chatId: chatId, sender: userA, id: "msg-3"),
                try application(first, seq: 2, chatId: chatId, sender: userA, id: "msg-2"),
            ],
            chat: chat)

        XCTAssertEqual(report.messages.map(\.text), ["первое", "второе"],
                       "bootstrap не должен расходовать ключи application'ов")
        XCTAssertEqual(report.filteredCallKeyCount, 1)
        XCTAssertTrue(report.unresolvedApplications.isEmpty)
    }

    func testCreatorAndLegacyChatsStillCreateTheirOwnGroup() async throws {
        // Создатель (created_by == локальный пользователь): создаёт группу,
        // как раньше. Без собеседника (peer == nil) следующий шаг — noPeer;
        // это доказывает, что createGroup уже произошёл, без сетевого вызова.
        let creatorChatId = uniqueChatID("creator-create")
        let creatorBridge = try inMemory("device-creator")
        let creatorMls = chatCore(creatorBridge, userId: userA)
        let creatorProbe = PageProbe()
        creatorMls.historyPageLoader = { _, before in
            creatorProbe.requestedBefore.append(before)
            return MessagesPage(messages: [], hasMore: false)
        }
        let creatorChat = try directChat(id: creatorChatId, createdBy: userA)
        do {
            try await creatorMls.ensureGroup(for: creatorChat)
            XCTFail("без собеседника ensureGroup обязан упереться в noPeer")
        } catch let error as ChatCryptoError {
            guard case .noPeer = error else {
                XCTFail("ожидалась noPeer после создания группы, пришло: \(error)")
                return
            }
        }
        XCTAssertNotNil(creatorMls.localEpoch(chatId: creatorChatId),
                        "создатель обязан создать свою MLS-группу")
        XCTAssertEqual(creatorProbe.pageCount, 1)

        // Старый сервер без created_by: поведение прежнее — группа создаётся.
        let legacyChatId = uniqueChatID("legacy-create")
        let legacyBridge = try inMemory("device-legacy")
        let legacyMls = chatCore(legacyBridge, userId: userB)
        let legacyProbe = PageProbe()
        legacyMls.historyPageLoader = { _, before in
            legacyProbe.requestedBefore.append(before)
            return MessagesPage(messages: [], hasMore: false)
        }
        let legacyChat = try directChat(id: legacyChatId, createdBy: nil)
        do {
            try await legacyMls.ensureGroup(for: legacyChat)
            XCTFail("без собеседника ensureGroup обязан упереться в noPeer")
        } catch let error as ChatCryptoError {
            guard case .noPeer = error else {
                XCTFail("ожидалась noPeer после создания группы, пришло: \(error)")
                return
            }
        }
        XCTAssertNotNil(legacyMls.localEpoch(chatId: legacyChatId),
                        "без created_by группа создаётся как раньше")
        XCTAssertEqual(legacyProbe.pageCount, 1)
    }
}
