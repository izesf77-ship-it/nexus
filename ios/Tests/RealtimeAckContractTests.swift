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
}
