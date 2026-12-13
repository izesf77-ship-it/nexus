//
//  MLSRosterBridgeTests.swift
//  NexusTests
//
//  Strict MLS roster contract (CryptoBridge.swift).
//
//  Регрессия: `nexus_members_json` отдаёт массив объектов
//  [{leaf_index, identity: [байты], signature_key: [байты]}], а старый
//  `members()` читал его как `[String]` и молча возвращал []. Настоящий ростер
//  выглядел пустым: подтверждённая MLS-группа не проходила проверки, а ошибка
//  показывала «участники: ». Здесь проверяется:
//    * разбор обоих JSON-видов (байтовые identity и строковый legacy-вид);
//    * strict UTF-8: битые идентификаторы не «починяются» и не теряются;
//    * malformed/truncated JSON и отсутствующие поля дают типизированную
//      MLSRosterError, а не частичный/пустой ростер;
//    * сквозной путь через реальный C ABI на in-memory ядре: группа из одного
//      создателя и группа из двух устройств, паритет members()/memberLeaves()
//      и realные device id на обоих устройствах;
//    * unknown group бросает MLSRosterError, а не возвращает [] как успех;
//    * исправленный разбор `nexus_add_member` (сырые байты commit/welcome,
//      а не base64-строки, которые Swift раньше не находил).
//
//  Ключевого материала в логах нет: используются синтетические байты и
//  публичные идентификаторы устройств.
//

import Foundation
import XCTest
@testable import Nexus

final class MLSRosterBridgeTests: XCTestCase {

    private let groupId = "roster-test-chat"

    // MARK: - Helpers

    /// JSON как его отдаёт `nexus_members_json`: identity/signature_key —
    /// массивы чисел (сырые байты), а не строки и не base64.
    private func membersJSON(_ entries: [(leaf: Int, identity: String)],
                             signatureKey: [Int] = Array(repeating: 7, count: 32)) -> Data {
        let rows: [[String: Any]] = entries.map { entry in
            [
                "leaf_index": entry.leaf,
                "identity": Array(entry.identity.utf8).map { Int($0) },
                "signature_key": signatureKey,
            ]
        }
        return try! JSONSerialization.data(withJSONObject: rows)
    }

    /// JSON как его отдаёт legacy `nexus_member_leaves_json`: identity — строка.
    private func leavesJSON(_ entries: [(leaf: Int, identity: String)]) -> Data {
        let rows: [[String: Any]] = entries.map { entry in
            ["leaf_index": entry.leaf, "identity": entry.identity]
        }
        return try! JSONSerialization.data(withJSONObject: rows)
    }

    private func rosterError<T>(_ expression: @autoclosure () throws -> T,
                                file: StaticString = #filePath,
                                line: UInt = #line) -> MLSRosterError? {
        do {
            _ = try expression()
            XCTFail("ожидалась MLSRosterError, вызов прошёл", file: file, line: line)
            return nil
        } catch let error as MLSRosterError {
            return error
        } catch {
            XCTFail("неожиданная ошибка: \(error)", file: file, line: line)
            return nil
        }
    }

    private func inMemoryBridge(_ deviceId: String,
                                file: StaticString = #filePath,
                                line: UInt = #line) throws -> CryptoBridge {
        try XCTUnwrap(CryptoBridge.inMemoryForTests(deviceId: deviceId),
                       "in-memory MLS core must open", file: file, line: line)
    }

    // MARK: - Strict JSON parsing (no live MLS needed)

    func testParsesMembersJSONObjectsWithRawByteIdentities() throws {
        let data = membersJSON([(leaf: 0, identity: "device-a1"),
                                (leaf: 1, identity: "device-b1")])
        let entries = try CryptoBridge.parseRosterJSON(data)
        XCTAssertEqual(entries, [
            MLSRosterEntry(leafIndex: 0, identity: "device-a1",
                           signatureKey: Data(repeating: 7, count: 32)),
            MLSRosterEntry(leafIndex: 1, identity: "device-b1",
                           signatureKey: Data(repeating: 7, count: 32)),
        ])
    }

    func testEmptyRosterJSONIsAnEmptyArrayNotAnError() throws {
        // Честно пустой ростер — это [] и для strict-парсера; ошибкой он не
        // считается. (Живая MLS-группа всегда содержит хотя бы создателя.)
        XCTAssertEqual(try CryptoBridge.parseRosterJSON(Data("[]".utf8)), [])
    }

    func testLegacyLeavesShapeHasIdentityParityWithMembersShape() throws {
        let members = try CryptoBridge.parseRosterJSON(
            membersJSON([(leaf: 0, identity: "device-a1"),
                         (leaf: 1, identity: "device-b1")]))
        let leaves = try CryptoBridge.parseRosterJSON(
            leavesJSON([(leaf: 0, identity: "device-a1"),
                        (leaf: 1, identity: "device-b1")]))

        XCTAssertEqual(members.map(\.leafIndex), leaves.map(\.leafIndex))
        XCTAssertEqual(members.map(\.identity), leaves.map(\.identity))
        // Строковый legacy-вид не несёт ключ подписи — это не ошибка.
        XCTAssertTrue(leaves.allSatisfy { $0.signatureKey == nil })
        XCTAssertTrue(members.allSatisfy { $0.signatureKey?.count == 32 })
    }

    func testMalformedOrTruncatedJSONThrowsMalformedJSON() {
        for raw in ["", "{", "[{\"leaf_index\":0,\"identity\":[1,2,3]", "null"] {
            guard let error = rosterError(try CryptoBridge.parseRosterJSON(Data(raw.utf8)))
            else { continue }
            guard case .malformedJSON = error else {
                XCTFail("для \(raw.debugDescription) ожидалась malformedJSON, получено \(error)")
                continue
            }
        }
    }

    func testInvalidUTF8IdentityBytesAreRejectedNotRepaired() {
        // 0xC3 0x28 — недопустимая UTF-8-последовательность для identity.
        let data = Data(#"[{"leaf_index":4,"identity":[100,195,40],"signature_key":[1]}]"#.utf8)
        guard let error = rosterError(try CryptoBridge.parseRosterJSON(data)) else { return }
        XCTAssertEqual(error, .invalidUTF8(leafIndex: 4))
    }

    func testReplacementCharacterInLegacyIdentityIsRejected() {
        // Rust legacy-эндпоинт уже заменил битые байты на U+FFFD; принять такой
        // «идентификатор» нельзя — это не device id.
        let data = Data(#"[{"leaf_index":2,"identity":"device-\ufffd","signature_key":[1]}]"#.utf8)
        guard let error = rosterError(try CryptoBridge.parseRosterJSON(data)) else { return }
        XCTAssertEqual(error, .invalidUTF8(leafIndex: 2))
    }

    func testMissingOrWrongTypedKeysThrowInvalidEntry() {
        let payloads = [
            #"[{"identity":[100]}]"#,                                  // нет leaf_index
            #"[{"leaf_index":0}]"#,                                    // нет identity
            #"[{"leaf_index":"0","identity":[65]}]"#,                  // leaf_index не число
            #"[{"leaf_index":0,"identity":5}]"#,                       // identity не массив/строка
            #"[{"leaf_index":0,"identity":[65],"signature_key":"AA"}]"#, // signature_key не массив
            #"[42]"#,                                                  // лист не объект
        ]
        for raw in payloads {
            guard let error = rosterError(try CryptoBridge.parseRosterJSON(Data(raw.utf8)))
            else { continue }
            guard case .invalidEntry = error else {
                XCTFail("для \(raw) ожидалась invalidEntry, получено \(error)")
                continue
            }
        }
    }

    // MARK: - Live C ABI (in-memory core)

    func testSingleMemberGroupReportsItsRealCreatorIdentity() throws {
        let a = try inMemoryBridge("device-roster-a1")
        XCTAssertTrue(a.createGroup(groupId))

        // Раньше здесь был [] из-за каста в [String]; теперь — настоящий leaf.
        XCTAssertEqual(try a.memberIdentities(groupId: groupId), ["device-roster-a1"])
        XCTAssertEqual(a.members(groupId: groupId), ["device-roster-a1"])

        let strict = try a.rosterStrict(groupId: groupId)
        XCTAssertEqual(strict.map(\.identity), ["device-roster-a1"])
        XCTAssertEqual(strict.map(\.leafIndex), [0])
        XCTAssertEqual(strict.first?.signatureKey?.count, 32)

        // members()/memberLeaves() — одно и то же представление одного ростера.
        XCTAssertEqual(a.members(groupId: groupId),
                       a.memberLeaves(groupId: groupId).map(\.identity))
    }

    func testTwoMemberGroupHasParityOnBothDevicesAndRealAddMemberPayload() throws {
        let a = try inMemoryBridge("device-roster-a1")
        let b = try inMemoryBridge("device-roster-b1")
        XCTAssertTrue(a.createGroup(groupId))

        let keyPackage = try XCTUnwrap(b.keyPackage())
        // Регрессия разбора nexus_add_member: Rust отдаёт commit/welcome
        // массивами байт, старый Swift искал base64-строки и всегда получал nil.
        let addition = try XCTUnwrap(a.addMember(groupId: groupId, keyPackage: keyPackage))
        XCTAssertFalse(addition.commit.isEmpty, "commit must be raw bytes")
        XCTAssertFalse(addition.welcome.isEmpty, "welcome must be raw bytes")
        XCTAssertTrue(b.joinGroup(groupId: groupId, welcome: addition.welcome))

        let expected: Set<String> = ["device-roster-a1", "device-roster-b1"]
        for device in [a, b] {
            XCTAssertEqual(Set(try device.memberIdentities(groupId: groupId)), expected)
            // Паритет строгого API и legacy-обёрток: один парсер, один ростер.
            XCTAssertEqual(Set(device.members(groupId: groupId)), expected)
            let legacyLeaves = device.memberLeaves(groupId: groupId)
            XCTAssertEqual(Set(legacyLeaves.map(\.identity)), expected)
            XCTAssertEqual(legacyLeaves.count, 2)
            // Один и тот же strict-парсер: и порядок, и значения совпадают.
            XCTAssertEqual(try device.memberLeavesStrict(groupId: groupId), legacyLeaves)
            XCTAssertEqual(Set(try device.rosterStrict(groupId: groupId).map(\.identity)),
                           expected)
        }
    }

    func testUnknownGroupThrowsAndNeverLooksLikeAnEmptyRoster() throws {
        let a = try inMemoryBridge("device-roster-a1")

        guard let error = rosterError(try a.memberIdentities(groupId: "missing-chat"))
        else { return }
        guard case .core(let detail) = error else {
            XCTFail("ожидалась MLSRosterError.core, получено \(error)")
            return
        }
        XCTAssertTrue(detail.lowercased().contains("unknown group"),
                      "raw core error must reach the caller: \(detail)")

        // Non-throwing legacy-обёртки не бросают, но обязаны остаться
        // fail-closed: никогда не выдумывают участников.
        XCTAssertEqual(a.members(groupId: "missing-chat"), [])
        XCTAssertEqual(a.memberLeaves(groupId: "missing-chat"), [])
    }
}
