//
//  MLSGroupSetupTests.swift
//  NexusTests
//
//  Правила готовности MLS-группы прямого чата (регрессия реального устройства:
//  «собеседник … не подтверждён (участники: )»).
//
//  Проверки не трогают FFI, Keychain и сеть: AppSession подставляет в
//  MLSGroupRoster настоящий состав из строгого CryptoBridge.memberIdentities,
//  а здесь закреплены правила, на которых держится установка группы:
//    * потерянный маркер mls-peer-device-* не заставляет добавлять уже
//      добавленного собеседника: состав из двух устройств сам доказывает пару;
//    * один «свой» лист или несколько чужих устройств не считаются готовностью;
//    * ошибка чтения ростера остаётся ошибкой, а не «пустым составом»;
//    * после add_member Commit не уходит, пока ростер не подтвердил обоих.
//

import Foundation
import XCTest
@testable import Nexus

final class MLSGroupSetupTests: XCTestCase {
    private let own = "device-self"
    private let peer = "device-peer"

    // MARK: - Потерянный маркер при уже существующей группе

    func testMarkerMissingExistingGroupIsReadyAndRemembersPeer() {
        // Маркер потерян (обновление/переустановка), но в группе оба устройства:
        // это готовность, add_member/commit не нужны.
        XCTAssertEqual(MLSGroupRoster.readiness(members: [own, peer],
                                                ownDeviceId: own,
                                                peerMarker: nil),
                       .ready(peerDeviceId: peer, rememberPeer: true))
    }

    func testMarkerMissingExistingGroupIsNotReadyWhenOnlyOwnDeviceIsInside() {
        // Группа есть, но собеседника в ней нет — нужен add.
        XCTAssertEqual(MLSGroupRoster.readiness(members: [own],
                                                ownDeviceId: own,
                                                peerMarker: nil),
                       .peerNotConfirmed)
    }

    func testMarkerMissingMultipleForeignDevicesDoesNotGuess() {
        // Несколько чужих устройств: угадывать, кто из них собеседник, нельзя —
        // путь установки сверит устройство из KeyPackage.
        XCTAssertEqual(MLSGroupRoster.readiness(members: [own, peer, "device-peer-tablet"],
                                                ownDeviceId: own,
                                                peerMarker: nil),
                       .peerNotConfirmed)
    }

    func testOwnDeviceMissingIsExplicitAndNeverBecomesReady() {
        // Своего листа нет: писать в группу нельзя, и маркер тут не помогает.
        XCTAssertEqual(MLSGroupRoster.readiness(members: [peer],
                                                ownDeviceId: own,
                                                peerMarker: peer),
                       .ownDeviceMissing)
        XCTAssertEqual(MLSGroupRoster.readiness(members: [],
                                                ownDeviceId: own,
                                                peerMarker: nil),
                       .ownDeviceMissing)
    }

    func testOwnDeviceMissingProblemNamesActualRoster() {
        let message = MLSGroupRoster.ownDeviceMissingProblem(ownDeviceId: own,
                                                             members: [peer])
        XCTAssertTrue(message.contains(own), "ошибка обязана называть устройство")
        XCTAssertTrue(message.contains(peer), "ошибка обязана называть фактический состав")
        XCTAssertFalse(message.contains("(участники: )"),
                       "пустой состав не должен попадать в текст ошибки")
        XCTAssertTrue(MLSGroupRoster.ownDeviceMissingProblem(ownDeviceId: own,
                                                             members: []).contains("участники: пусто"))
    }

    // MARK: - Собеседник уже в составе

    func testAlreadyPresentPeerWithMarkerIsReadyWithoutRemembering() {
        XCTAssertEqual(MLSGroupRoster.readiness(members: [own, peer],
                                                ownDeviceId: own,
                                                peerMarker: peer),
                       .ready(peerDeviceId: peer, rememberPeer: false))
    }

    func testPresentMarkerAmongSeveralForeignDevicesIsReady() {
        // Маркер доказывает присутствие конкретного устройства собеседника,
        // даже если в группе есть и другие его устройства.
        XCTAssertEqual(MLSGroupRoster.readiness(members: [own, peer, "device-peer-tablet"],
                                                ownDeviceId: own,
                                                peerMarker: peer),
                       .ready(peerDeviceId: peer, rememberPeer: false))
    }

    func testStaleMarkerIsNotProofAndNeedsKeyPackageCheck() {
        // Маркер указывает на прежнее устройство собеседника: сам по себе он
        // ничего не доказывает, решение принимается по составу.
        XCTAssertEqual(MLSGroupRoster.readiness(members: [own, "device-peer-new"],
                                                ownDeviceId: own,
                                                peerMarker: "device-peer-old"),
                       .peerNotConfirmed)
    }

    func testAlreadyPresentDeviceIsDetectedForKeyPackagePath() {
        // Устройство из KeyPackage уже в ростере (маркер был потерян или
        // устарел) — именно этот факт запрещает add_member/commit.
        XCTAssertTrue(MLSGroupRoster.alreadyPresent(members: [own, peer], deviceId: peer))
        XCTAssertFalse(MLSGroupRoster.alreadyPresent(members: [own], deviceId: peer))
        XCTAssertFalse(MLSGroupRoster.alreadyPresent(members: [], deviceId: peer))
    }

    // MARK: - Ошибка чтения ростера не превращается в пустой состав

    func testRosterReadErrorPropagatesInsteadOfEmptyList() {
        struct RosterFailure: LocalizedError {
            var errorDescription: String? { "malformed roster JSON" }
        }
        XCTAssertThrowsError(try MLSGroupRoster.read(chatId: "chat-1") { _ in
            throw RosterFailure()
        }) { error in
            XCTAssertTrue(error is NXError, "ошибка чтения обязана дойти как NXError")
            XCTAssertTrue(error.localizedDescription.contains("malformed roster JSON"),
                          "причина обязана дойти до сообщения: \(error.localizedDescription)")
            XCTAssertFalse(error.localizedDescription.contains("(участники: )"),
                           "пустой состав не должен маскировать ошибку чтения")
        }
    }

    func testRosterReadReturnsActualMemberships() throws {
        XCTAssertEqual(try MLSGroupRoster.read(chatId: "chat-1") { _ in [own, peer] },
                       [own, peer])
    }

    // MARK: - Проверка после add_member, до Commit/Welcome

    func testPostAddVerificationAcceptsConfirmedPair() {
        XCTAssertNil(MLSGroupRoster.postAddProblem(members: [own, peer],
                                                   ownDeviceId: own,
                                                   peerDeviceId: peer))
    }

    func testPostAddVerificationRejectsMissingPeerAndShowsActualRoster() throws {
        let problem = try XCTUnwrap(MLSGroupRoster.postAddProblem(members: [own],
                                                                  ownDeviceId: own,
                                                                  peerDeviceId: peer))
        XCTAssertTrue(problem.contains(own), "ошибка обязана называть фактический состав")
        XCTAssertTrue(problem.contains(peer), "ошибка обязана называть ожидаемое устройство")
        XCTAssertFalse(problem.contains("(участники: )"))
    }

    func testPostAddVerificationRejectsEmptyRosterWithExplicitWord() throws {
        let problem = try XCTUnwrap(MLSGroupRoster.postAddProblem(members: [],
                                                                  ownDeviceId: own,
                                                                  peerDeviceId: peer))
        XCTAssertTrue(problem.contains("участники: пусто"),
                      "пустой ростер описывается словом, а не пустой строкой: \(problem)")
        XCTAssertFalse(problem.contains("(участники: )"))
    }

    func testPostAddVerificationRejectsMissingOwnDeviceEvenIfPeerPresent() throws {
        let problem = try XCTUnwrap(MLSGroupRoster.postAddProblem(members: [peer],
                                                                  ownDeviceId: own,
                                                                  peerDeviceId: peer))
        XCTAssertTrue(problem.contains(own))
        XCTAssertTrue(problem.contains(peer))
    }
}
