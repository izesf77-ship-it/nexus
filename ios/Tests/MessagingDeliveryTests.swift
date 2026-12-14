//
//  MessagingDeliveryTests.swift
//  NexusTests
//
//  Регрессии доставки/статусов сообщений и ленивого личного чата. Проверяется
//  общая (iOS + Android) чистая логика:
//    * локальный черновик личного диалога не является серверным чатом;
//    * обработанные без показа MLS-элементы (NXEK/commit/надгробие) двигают
//      рубеж прочтения, а неразобранный MLS — остаётся барьером;
//    * галочки «доставлено/прочитано» двигает только подтверждение
//      собеседника (не своё и не постороннее), и только по его курсору >= seq.
//

import XCTest
@testable import Nexus

final class MessagingDeliveryTests: XCTestCase {

    // MARK: - Черновик личного чата

    private func user(id: String, username: String = "alice") -> APIUser {
        APIUser(id: id,
                username: username,
                displayName: "Alice",
                bio: nil,
                avatarURL: nil,
                official: nil,
                verified: nil,
                blocked: nil,
                createdAt: nil)
    }

    func testDraftChatIsLocalOnlyAndCarriesPeerProfile() {
        let peer = user(id: "user-peer")
        let draft = NXDirectChatDraft.chat(peer: peer)

        XCTAssertEqual(draft.id, "draft-user-peer")
        XCTAssertEqual(draft.id, NXDirectChatDraft.localID(peerID: "user-peer"))
        XCTAssertTrue(NXDirectChatDraft.isDraft(draft.id))
        XCTAssertEqual(NXDirectChatDraft.peerID(from: draft.id), "user-peer")
        XCTAssertEqual(draft.type, "direct")
        XCTAssertEqual(draft.peer?.id, "user-peer")
        XCTAssertEqual(draft.peer?.username, "alice")
        // Ни unread, ни last_seq, ни галочек у черновика быть не может.
        XCTAssertEqual(draft.unreadCount, 0)
        XCTAssertEqual(draft.lastSeq, 0)
        XCTAssertNil(draft.peerReadSeq)
        XCTAssertNil(draft.peerDeliveredSeq)
        XCTAssertNil(draft.lastMessage)
        XCTAssertNotEqual(draft.isOfficial, true)
    }

    func testServerIdsAreNeverTreatedAsDrafts() {
        let ulid = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
        XCTAssertFalse(NXDirectChatDraft.isDraft(ulid))
        XCTAssertNil(NXDirectChatDraft.peerID(from: ulid))
        XCTAssertNil(NXDirectChatDraft.peerID(from: "draft-"))
        XCTAssertNil(NXDirectChatDraft.peerID(from: ""))
    }

    // MARK: - Рубеж прочтения: NXEK не оставляет unread

    func testHandledServiceElementAdvancesReadCursor() {
        // Последний элемент — обработанный NXEK (seq 7), показанный текст — 5.
        let candidate = MLSChat.readCursorCandidate(displayedMaxSeq: 5, handledMaxSeq: 7)
        XCTAssertEqual(candidate, 7, "обработанный NXEK должен двигать кандидата прочтения")
        XCTAssertEqual(MLSChat.readThroughSeq(displayedMaxSeq: candidate,
                                              unresolvedMinSeq: nil), 7,
                       "сервер считает NXEK непрочитанным, счётчик обязан погаснуть")
    }

    func testUnresolvedCryptoFailureStillBlocksReadCursor() {
        // NXEK/commit на seq 7 обработан, но application на seq 6 не открылся:
        // шагать за него нельзя, иначе непрочитанное сообщение исчезнет навсегда.
        let candidate = MLSChat.readCursorCandidate(displayedMaxSeq: 5, handledMaxSeq: 7)
        XCTAssertEqual(candidate, 7)
        XCTAssertEqual(MLSChat.readThroughSeq(displayedMaxSeq: candidate,
                                              unresolvedMinSeq: 6), 5)
    }

    func testReadCursorWithoutAnyProcessedDataIsNil() {
        XCTAssertNil(MLSChat.readCursorCandidate(displayedMaxSeq: nil, handledMaxSeq: nil))
        XCTAssertNil(MLSChat.readCursorCandidate(displayedMaxSeq: 0, handledMaxSeq: 0))
        XCTAssertEqual(MLSChat.readCursorCandidate(displayedMaxSeq: nil, handledMaxSeq: 9), 9)
        XCTAssertEqual(MLSChat.readCursorCandidate(displayedMaxSeq: 4, handledMaxSeq: nil), 4)
    }

    func testReadReceiptPolicyUsesHandledCursorAndBarrier() {
        // displayed=5 + handled NXEK=7 без барьера — прочитано до 7.
        XCTAssertEqual(NXReadReceiptPolicy.target(processedMaxSeq: 7,
                                                  chatLastSeq: 7,
                                                  unresolvedMinSeq: nil,
                                                  serverConfirmed: 0), 7)
        // Тот же рубеж, но application на 6 не открылся — только до 5.
        XCTAssertEqual(NXReadReceiptPolicy.target(processedMaxSeq: 7,
                                                  chatLastSeq: 7,
                                                  unresolvedMinSeq: 6,
                                                  serverConfirmed: 0), 5)
    }

    // MARK: - Галочки: только подтверждение собеседника

    func testPeerReceiptMustComeFromPeerAndBePositive() {
        XCTAssertTrue(NXReceiptPolicy.acceptsPeerReceipt(viewerID: "me",
                                                         chatType: "direct",
                                                         peerID: "peer",
                                                         receiptUserID: "peer",
                                                         seq: 1))
        // Своё прочтение (другое устройство) не делает сообщение прочитанным.
        XCTAssertFalse(NXReceiptPolicy.acceptsPeerReceipt(viewerID: "me",
                                                          chatType: "direct",
                                                          peerID: "peer",
                                                          receiptUserID: "me",
                                                          seq: 5))
        // Посторонний пользователь не двигает курсор личного диалога.
        XCTAssertFalse(NXReceiptPolicy.acceptsPeerReceipt(viewerID: "me",
                                                          chatType: "direct",
                                                          peerID: "peer",
                                                          receiptUserID: "stranger",
                                                          seq: 5))
        // Нулевой/отрицательный seq — не подтверждение.
        XCTAssertFalse(NXReceiptPolicy.acceptsPeerReceipt(viewerID: "me",
                                                          chatType: "direct",
                                                          peerID: "peer",
                                                          receiptUserID: "peer",
                                                          seq: 0))
        XCTAssertFalse(NXReceiptPolicy.acceptsPeerReceipt(viewerID: "me",
                                                          chatType: "direct",
                                                          peerID: "peer",
                                                          receiptUserID: "peer",
                                                          seq: -3))
        // В группе подтверждение участника (не себя) допустимо.
        XCTAssertTrue(NXReceiptPolicy.acceptsPeerReceipt(viewerID: "me",
                                                         chatType: "group",
                                                         peerID: nil,
                                                         receiptUserID: "member",
                                                         seq: 4))
    }

    func testTicksAreDistinctAndNeverOptimistic() {
        // Неподтверждённое/неотправленное не рисует галочек.
        XCTAssertEqual(NXReceiptPolicy.tick(seq: 0, status: .sending,
                                            peerDeliveredSeq: 9, peerReadSeq: 9), .none)
        XCTAssertEqual(NXReceiptPolicy.tick(seq: 0, status: .sent,
                                            peerDeliveredSeq: 9, peerReadSeq: 9), .none)
        XCTAssertEqual(NXReceiptPolicy.tick(seq: 5, status: .failed,
                                            peerDeliveredSeq: 9, peerReadSeq: 9), .none)
        // Сервер принял, подтверждений собеседника нет — одна галочка.
        XCTAssertEqual(NXReceiptPolicy.tick(seq: 5, status: .sent,
                                            peerDeliveredSeq: nil, peerReadSeq: nil), .sent)
        // Курсор доставки меньше seq — всё ещё «отправлено».
        XCTAssertEqual(NXReceiptPolicy.tick(seq: 5, status: .sent,
                                            peerDeliveredSeq: 4, peerReadSeq: nil), .sent)
        // Доставлено ровно на этот seq — вторая галочка без «прочитано».
        XCTAssertEqual(NXReceiptPolicy.tick(seq: 5, status: .sent,
                                            peerDeliveredSeq: 5, peerReadSeq: 4), .delivered)
        // Прочитано только когда курсор чтения собеседника >= seq.
        XCTAssertEqual(NXReceiptPolicy.tick(seq: 5, status: .sent,
                                            peerDeliveredSeq: 5, peerReadSeq: 5), .read)
        // «Прочитано» подразумевает «доставлено», даже если delivered не пришёл.
        XCTAssertEqual(NXReceiptPolicy.tick(seq: 5, status: .sent,
                                            peerDeliveredSeq: nil, peerReadSeq: 7), .read)
    }
}
