//
//  RealtimeAckContractTests.swift
//  NexusTests
//
//  Контракт подтверждений realtime-потока: ACK и сдвиг last_seq только после
//  реального применения события. Если применить не удалось (например,
//  MLS-сообщение не открылось), клиент не подтверждает его, пробует
//  восстановление из REST/истории и повторяет; количество попыток ограничено,
//  чтобы один poison-event не остановил весь поток.
//
//  Проверяется чистая политика `RealtimeAckTracker` — без сокета и сети.
//

import Foundation
import XCTest
@testable import Nexus

final class RealtimeAckContractTests: XCTestCase {

    func testAlreadyAcknowledgedEventIsDuplicateAndNeverReapplied() {
        let tracker = RealtimeAckTracker()
        XCTAssertTrue(tracker.isDuplicate(seq: 10, lastAcknowledged: 10),
                      "повтор уже подтверждённого события (потерянный ACK) — дубликат")
        XCTAssertTrue(tracker.isDuplicate(seq: 9, lastAcknowledged: 10))
        XCTAssertFalse(tracker.isDuplicate(seq: 11, lastAcknowledged: 10),
                       "следующее событие — не дубликат")
    }

    func testAckIsNotSentBecauseSeqOneIsTheFirstEvent() {
        // Первое событие устройства имеет seq 1; last_acknowledged = 0.
        // Проверка дубликата не должна считать его повтором.
        let tracker = RealtimeAckTracker()
        XCTAssertFalse(tracker.isDuplicate(seq: 1, lastAcknowledged: 0))
    }

    func testTransientFailureRetriesBoundedThenDropsToUnblockStream() {
        var tracker = RealtimeAckTracker(maxAttempts: 3)
        XCTAssertEqual(tracker.registerFailure(seq: 42), .retryAfterRecovery)
        XCTAssertEqual(tracker.registerFailure(seq: 42), .retryAfterRecovery)
        XCTAssertEqual(tracker.registerFailure(seq: 42), .dropAfterRecovery)
        // После drop счётчик снимается: следующий одноимённый seq (не бывает на
        // практике) снова получит полный лимит, а не мгновенный drop.
        tracker.registerSuccess(seq: 42)
        XCTAssertEqual(tracker.registerFailure(seq: 42), .retryAfterRecovery)
    }

    func testRetryBudgetIsPerEventAndSurvivesReconnect() {
        var tracker = RealtimeAckTracker(maxAttempts: 2)
        XCTAssertEqual(tracker.registerFailure(seq: 5), .retryAfterRecovery)
        // Пока событие 5 не применено, следующее событие 6 не должно тратить
        // его лимит и не должно наследовать его счётчик.
        XCTAssertEqual(tracker.registerFailure(seq: 6), .retryAfterRecovery)
        // «Переподключение»: тот же seq 5 снова не применился — лимит исчерпан.
        XCTAssertEqual(tracker.registerFailure(seq: 5), .dropAfterRecovery)
        XCTAssertEqual(tracker.registerFailure(seq: 6), .dropAfterRecovery)
    }

    func testSuccessClearsRetryCounter() {
        var tracker = RealtimeAckTracker(maxAttempts: 2)
        XCTAssertEqual(tracker.registerFailure(seq: 7), .retryAfterRecovery)
        tracker.registerSuccess(seq: 7)
        XCTAssertEqual(tracker.registerFailure(seq: 7), .retryAfterRecovery,
                       "успешное применение начинает счёт заново")
    }

    func testTrackerDoesNotGrowWithoutBoundOnLongSession() {
        var tracker = RealtimeAckTracker(maxAttempts: 2)
        for seq in Int64(1)...Int64(500) {
            _ = tracker.registerFailure(seq: seq)
        }
        XCTAssertLessThanOrEqual(tracker.attempts.count, 64,
                                 "счётчики старых seq не должны копиться вечно")
    }

    func testApplyResultSemanticsAreDistinct() {
        // Контракт для приложения: .drop — осознанный отказ (можно ACK),
        // .retry — временная ошибка (ACK запрещён).
        XCTAssertNotEqual(RealtimeApplyResult.applied, RealtimeApplyResult.retry)
        XCTAssertNotEqual(RealtimeApplyResult.retry, RealtimeApplyResult.drop)
        XCTAssertEqual(RealtimeApplyResult.applied, .applied)
    }

    // MARK: - RealtimeClient ACK decision table (shared RealtimeAckTracker seam)
    //
    // `RealtimeClient` owns its URLSessionWebSocketTask and the whole
    // apply/ACK loop in `ios/Nexus/Core/Realtime.swift`. Production has no
    // injectable transport and QA must not add one, so the testable seam is the
    // extracted policy: `RealtimeAckTracker` + `RealtimeApplyResult`.
    // `RealtimeAckContractDriver` mirrors the decision table of
    // `RealtimeClient.applyEvent` and these tests drive it deterministically.
    // `scripts/android/verify-lifecycle.mjs` (check R1) statically asserts that
    // RealtimeClient still implements exactly these rules:
    //   * duplicate (seq <= lastSeq): re-ACK, never apply, never move lastSeq;
    //   * .applied: registerSuccess, lastSeq = max, exactly one ACK, after the
    //     apply handler ran;
    //   * .drop: registerSuccess, lastSeq = max, one ACK;
    //   * .retry: registerFailure, never ACK, never move lastSeq; after the
    //     bounded budget (dropAfterRecovery) recovery + one ACK.
    // The socket loop itself is still gated by the iOS XCTest CI run; these
    // tests are the always-on policy regression for .retry vs .drop.

    private struct RealtimeAckContractDriver {
        enum Delivery: Equatable {
            case applied
            case dropped
            case retryWithoutAck
            case droppedAfterRetries
            case duplicateReacked
        }

        private(set) var tracker: RealtimeAckTracker
        private(set) var lastSeq: Int64
        private(set) var ackedSeqs: [Int64] = []
        private(set) var appliedSeqs: [Int64] = []
        private(set) var applyCallCount = 0

        init(maxAttempts: Int = 4, sinceSeq: Int64 = 0) {
            self.tracker = RealtimeAckTracker(maxAttempts: maxAttempts)
            self.lastSeq = sinceSeq
        }

        /// One delivery of `seq`: `apply` is the app's apply handler (only
        /// invoked when the event is not a duplicate). The return value is the
        /// resulting ACK decision.
        mutating func deliver(seq: Int64,
                              apply: () -> RealtimeApplyResult) -> Delivery {
            // Duplicate gate runs BEFORE applyHandler: a replay of an already
            // acknowledged event is re-ACKed and never re-applied.
            if tracker.isDuplicate(seq: seq, lastAcknowledged: lastSeq) {
                ackedSeqs.append(seq)
                return .duplicateReacked
            }
            applyCallCount += 1
            switch apply() {
            case .applied:
                tracker.registerSuccess(seq: seq)
                lastSeq = max(lastSeq, seq)
                ackedSeqs.append(seq)
                appliedSeqs.append(seq)
                return .applied
            case .drop:
                tracker.registerSuccess(seq: seq)
                lastSeq = max(lastSeq, seq)
                ackedSeqs.append(seq)
                return .dropped
            case .retry:
                switch tracker.registerFailure(seq: seq) {
                case .retryAfterRecovery:
                    // No ACK, no lastSeq move. Recovery + redelivery follows.
                    return .retryWithoutAck
                case .dropAfterRecovery:
                    // Bounded: one poison event cannot hold the stream forever.
                    tracker.registerSuccess(seq: seq)
                    lastSeq = max(lastSeq, seq)
                    ackedSeqs.append(seq)
                    return .droppedAfterRetries
                }
            }
        }
    }

    func testRetryResultNeverAcknowledgesOrAdvancesLastSeq() {
        var driver = RealtimeAckContractDriver(maxAttempts: 5)
        var applyRuns = 0

        for _ in 0..<3 {
            let delivery = driver.deliver(seq: 7) {
                applyRuns += 1
                return .retry
            }
            XCTAssertEqual(delivery, .retryWithoutAck)
        }

        XCTAssertEqual(applyRuns, 3, "every redelivery asks the app to apply again")
        XCTAssertEqual(driver.ackedSeqs, [], ".retry must never ACK")
        XCTAssertEqual(driver.lastSeq, 0, ".retry must never move the ACK watermark")
        XCTAssertEqual(driver.applyCallCount, 3)
        XCTAssertEqual(driver.tracker.attemptCount(7), 3)
        XCTAssertFalse(driver.tracker.isDuplicate(seq: 7, lastAcknowledged: driver.lastSeq),
                       "a not-yet-applied seq is not a duplicate and must be retried, not dropped")
        XCTAssertTrue(driver.ackedSeqs.isEmpty, "no ACK before a successful apply")
    }

    func testRetryThenSuccessfulApplyAcknowledgesExactlyOnce() {
        var driver = RealtimeAckContractDriver(maxAttempts: 4)
        var sideEffects = 0

        XCTAssertEqual(driver.deliver(seq: 5) { .retry }, .retryWithoutAck)
        XCTAssertEqual(driver.ackedSeqs, [])
        XCTAssertEqual(driver.lastSeq, 0)

        // Recovery succeeded, the same seq is redelivered and applied once.
        XCTAssertEqual(driver.deliver(seq: 5) {
            sideEffects += 1
            return .applied
        }, .applied)
        XCTAssertEqual(sideEffects, 1)
        XCTAssertEqual(driver.ackedSeqs, [5], "exactly one ACK after the successful apply")
        XCTAssertEqual(driver.lastSeq, 5)
        XCTAssertEqual(driver.appliedSeqs, [5])
        XCTAssertEqual(driver.tracker.attemptCount(5), 0)

        // The stream continues above the new watermark.
        XCTAssertEqual(driver.deliver(seq: 6) {
            sideEffects += 1
            return .applied
        }, .applied)
        XCTAssertEqual(sideEffects, 2)
        XCTAssertEqual(driver.ackedSeqs, [5, 6])
        XCTAssertEqual(driver.lastSeq, 6)
        XCTAssertEqual(driver.applyCallCount, 3)
    }

    func testDuplicateReplayAfterAckIsNotReapplied() {
        var driver = RealtimeAckContractDriver()
        var sideEffects = 0

        XCTAssertEqual(driver.deliver(seq: 3) {
            sideEffects += 1
            return .applied
        }, .applied)
        XCTAssertEqual(sideEffects, 1)

        // Lost ACK / outbox replay: the server re-sends seq 3 after it was
        // applied and acknowledged. It is re-ACKed, never applied again.
        XCTAssertEqual(driver.deliver(seq: 3) {
            sideEffects += 1
            return .applied
        }, .duplicateReacked)
        XCTAssertEqual(sideEffects, 1,
                       "a replayed, already-ACKed event must never reach applyHandler")
        XCTAssertEqual(driver.ackedSeqs, [3, 3],
                       "the duplicate is re-ACKed so the server can retire the outbox row")
        XCTAssertEqual(driver.lastSeq, 3)
        XCTAssertEqual(driver.appliedSeqs, [3])

        // Any older seq is covered by the watermark as well.
        XCTAssertEqual(driver.deliver(seq: 2) {
            sideEffects += 1
            return .applied
        }, .duplicateReacked)
        XCTAssertEqual(sideEffects, 1)
        XCTAssertEqual(driver.lastSeq, 3)

        // seq 4 is fresh and applies normally.
        XCTAssertEqual(driver.deliver(seq: 4) {
            sideEffects += 1
            return .applied
        }, .applied)
        XCTAssertEqual(sideEffects, 2)
        XCTAssertEqual(driver.lastSeq, 4)
        XCTAssertEqual(driver.ackedSeqs, [3, 3, 2, 4])
    }

    func testRetryBudgetIsBoundedAndEventuallyAcknowledges() {
        var driver = RealtimeAckContractDriver(maxAttempts: 3)

        XCTAssertEqual(driver.deliver(seq: 9) { .retry }, .retryWithoutAck)
        XCTAssertEqual(driver.deliver(seq: 9) { .retry }, .retryWithoutAck)
        XCTAssertEqual(driver.ackedSeqs, [], "below the budget the event is never ACKed")
        XCTAssertEqual(driver.lastSeq, 0)

        // Third failure exhausts maxAttempts: dropAfterRecovery + one ACK.
        XCTAssertEqual(driver.deliver(seq: 9) { .retry }, .droppedAfterRetries)
        XCTAssertEqual(driver.ackedSeqs, [9])
        XCTAssertEqual(driver.lastSeq, 9)
        XCTAssertEqual(driver.applyCallCount, 3)

        // The poison event does not stall the stream: the next event applies.
        XCTAssertEqual(driver.deliver(seq: 10) { .applied }, .applied)
        XCTAssertEqual(driver.lastSeq, 10)

        // A different event gets its own fresh budget.
        XCTAssertEqual(driver.deliver(seq: 11) { .retry }, .retryWithoutAck)
        XCTAssertEqual(driver.ackedSeqs, [9, 10])
        XCTAssertEqual(driver.lastSeq, 10)
    }

    // MARK: - One-shot MLS application key across retry/replay (real in-memory MLS)
    //
    // Existing seams only: `CryptoBridge.inMemoryForTests` + `MLSChat.decodeWithReport`
    // (two real MLS devices, no network/Keychain/UI) and the shared ACK policy
    // above. This is the client-side consequence of `.retry` not being ACKed:
    // the application event is redelivered and must still decrypt, while a
    // replayed ACKed event must never reach the one-shot MLS key again.

    private func ackChat(_ id: String) -> APIChat {
        let json = #"{"id":"\#(id)","type":"direct","unread_count":0,"last_seq":0}"#
        return try! JSONDecoder().decode(APIChat.self, from: Data(json.utf8))
    }

    private func ackMessage(_ id: String, seq: Int64, type: String,
                            payload: [String: Any], chatId: String,
                            sender: String = "user-a") -> APIMessage {
        let body: [String: Any] = [
            "message_id": id,
            "chat_id": chatId,
            "chat_seq": seq,
            "sender_id": sender,
            "type": type,
            "payload": payload,
            "created_at": "2026-01-01T00:00:00Z",
        ]
        let data = try! JSONSerialization.data(withJSONObject: body)
        return try! JSONDecoder().decode(APIMessage.self, from: data)
    }

    private func ackApplication(_ ciphertext: Data, id: String, seq: Int64,
                                chatId: String) -> APIMessage {
        ackMessage(id, seq: seq, type: "mls_application",
                   payload: ["ciphertext_hex": ciphertext.hexString], chatId: chatId)
    }

    private func ackCommit(_ commit: Data, welcome: Data, id: String, seq: Int64,
                           chatId: String) -> APIMessage {
        ackMessage(id, seq: seq, type: "mls_commit",
                   payload: ["commit": commit.base64EncodedString(),
                             "welcome": welcome.base64EncodedString()],
                   chatId: chatId)
    }

    func testMLSApplicationKeyNotConsumedOnRetryAndNeverUsedTwice() throws {
        let chatId = "ack-retry-mls"
        let alice = try XCTUnwrap(CryptoBridge.inMemoryForTests(deviceId: "ack-retry-a"))
        let bob = try XCTUnwrap(CryptoBridge.inMemoryForTests(deviceId: "ack-retry-b"))
        XCTAssertTrue(alice.createGroup(chatId))
        let keyPackage = try XCTUnwrap(bob.keyPackage())
        let addition = try XCTUnwrap(alice.addMember(groupId: chatId,
                                                     keyPackage: keyPackage))
        let plaintext = try JSONEncoder().encode(
            NXMessagePayload(text: "retry survives", media: nil))
        let ciphertext = try XCTUnwrap(alice.encrypt(groupId: chatId, plaintext: plaintext))
        let chat = ackChat(chatId)
        let mls = MLSChat(api: APIClient(baseURL: URL(string: "http://127.0.0.1:1")!),
                          crypto: bob, userId: "user-b")
        let application = ackApplication(ciphertext, id: "ack-retry-app", seq: 2, chatId: chatId)
        let welcome = ackCommit(addition.commit, welcome: addition.welcome,
                                id: "ack-retry-welcome", seq: 1, chatId: chatId)
        var driver = RealtimeAckContractDriver(maxAttempts: 4)

        // 1) Bob has not seen the welcome yet (it sits on an older page), so
        //    the application cannot be decrypted. `NexusApp` maps this report
        //    to `.retry`: no ACK, no lastSeq move, and the key must survive.
        var unresolvedOnFirstAttempt = false
        let first = driver.deliver(seq: 21) {
            let report = mls.decodeWithReport([application], chat: chat, transport: "ws")
            unresolvedOnFirstAttempt = report.messages.isEmpty
                && report.unresolvedApplications.map(\.id) == [application.id]
            return unresolvedOnFirstAttempt ? .retry : .applied
        }
        XCTAssertEqual(first, .retryWithoutAck)
        XCTAssertTrue(unresolvedOnFirstAttempt,
                      "an application without its welcome must be a retry, not applied/drop")
        XCTAssertEqual(driver.ackedSeqs, [])
        XCTAssertEqual(driver.lastSeq, 0)

        // 2) Recovery loads the older page: the welcome/commit joins the group.
        let recovery = mls.decodeWithReport([welcome], chat: chat, transport: "rest")
        XCTAssertTrue(recovery.unresolvedCommits.isEmpty)
        XCTAssertEqual(recovery.appliedCommitCount, 1)
        XCTAssertTrue(recovery.messages.isEmpty,
                      "the welcome page alone has no application to render")

        // 3) The same outbox event is redelivered. If the failed attempt had
        //    burned the one-shot MLS application key, this decryption would
        //    fail. It succeeds: exactly one ACK, lastSeq advances once.
        var appliedOnRetry = false
        let second = driver.deliver(seq: 21) {
            let report = mls.decodeWithReport([application], chat: chat, transport: "ws")
            appliedOnRetry = report.messages.map(\.text) == ["retry survives"]
                && report.unresolvedApplications.isEmpty
            return appliedOnRetry ? .applied : .retry
        }
        XCTAssertEqual(second, .applied)
        XCTAssertTrue(appliedOnRetry,
                      "retry must still decrypt: the failed attempt did not consume the key")
        XCTAssertEqual(driver.ackedSeqs, [21], "exactly one ACK for the successful apply")
        XCTAssertEqual(driver.lastSeq, 21)

        // 4) Lost ACK: the server replays the same seq. The duplicate gate
        //    re-ACKs without invoking apply again, so the now-consumed key is
        //    never touched a second time.
        var reappliedOnDuplicate = false
        let duplicate = driver.deliver(seq: 21) {
            reappliedOnDuplicate = true
            let report = mls.decodeWithReport([application], chat: chat, transport: "ws")
            return report.messages.isEmpty ? .retry : .applied
        }
        XCTAssertEqual(duplicate, .duplicateReacked)
        XCTAssertFalse(reappliedOnDuplicate,
                       "duplicate replay must not invoke apply (the MLS key is one-shot)")
        XCTAssertEqual(driver.ackedSeqs, [21, 21], "only the duplicate is re-ACKed")
        XCTAssertEqual(driver.lastSeq, 21)

        // 5) Control proving the key really is one-shot: a second decryption of
        //    the same ciphertext fails, which is exactly why step 4 must not
        //    reach the crypto layer again (it would degrade into a .retry loop).
        let replayed = mls.decodeWithReport([application], chat: chat, transport: "ws")
        XCTAssertTrue(replayed.messages.isEmpty,
                      "MLS application key must not decrypt the same ciphertext twice")
        XCTAssertEqual(replayed.unresolvedApplications.map(\.id), [application.id])
    }
}
