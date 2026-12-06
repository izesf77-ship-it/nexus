//
//  DerivedSecretStore.swift
//  NexusAndroid
//
//  Android-адаптер SecretStore для первой сборки. Ключ локального хранилища MLS
//  не лежит ни в SharedPreferences, ни в файле: он выводится из seed аккаунта,
//  который сам существует только в памяти после того, как человек ввёл ключ
//  восстановления. На диске остаётся единственное несекретное значение —
//  идентификатор устройства.
//
//  Почему так, а не Android Keystore прямо сейчас: Keystore защищает ключ,
//  который всё равно надо где-то хранить. Производный ключ хранить не нужно
//  вовсе, поэтому для первой сборки это строже, а не слабее. Переход на
//  Keystore понадобится, когда появится «остаться в системе» без ввода ключа:
//  тогда seed придётся держать между запусками, и вот его уже надо заворачивать
//  ключом Keystore. Это записано в docs/android/PORT_STATUS.md как открытый
//  пункт, а не выдано за сделанное.
//

import Foundation
import NexusCore

final class DerivedSecretStore: SecretStore {
    private static let storageKeyName = "mlsStorageKey"
    private static let saltPrefix = "nexus-local-store-v1|"

    private let derived: Data
    private let crypto: CryptoPrimitives

    init(seed: Data, deviceId: String, crypto: CryptoPrimitives = RustPrimitives()) {
        self.crypto = crypto
        let salt = Data((Self.saltPrefix + deviceId).utf8)
        let info = Data("nexus.store.v1".utf8)
        self.derived = crypto.hkdfSHA256(ikm: seed, salt: salt, info: info, count: 32) ?? Data()
    }

    var isUsable: Bool { derived.count == 32 }

    func load(_ name: String) -> Data? {
        guard name == Self.storageKeyName, derived.count == 32 else { return nil }
        return derived
    }

    /// Сохранять нечего: ключ производный. Но если кто-то попытается положить
    /// сюда другое значение, это ошибка вызывающего, и молчать о ней нельзя —
    /// иначе CryptoBridge решит, что запись прошла, и потеряет состояние.
    func saveVerified(_ data: Data, for name: String) throws {
        guard name == Self.storageKeyName else {
            throw SecretStoreRejection.unknownSecret(name)
        }
        guard data == derived else {
            throw SecretStoreRejection.notDerived
        }
    }

    func delete(_ name: String) {
        // Удалять нечего: после выхода из аккаунта seed исчезает из памяти,
        // и производный ключ вместе с ним.
    }

    func random(_ count: Int) throws -> Data {
        var generator = SystemRandomNumberGenerator()
        var bytes = Data(capacity: count)
        for _ in 0..<count {
            bytes.append(UInt8.random(in: 0...255, using: &generator))
        }
        return bytes
    }
}

enum SecretStoreRejection: LocalizedError {
    case unknownSecret(String)
    case notDerived

    var errorDescription: String? {
        switch self {
        case .unknownSecret(let name):
            return "Неизвестный секрет: \(name)"
        case .notDerived:
            return "Ключ хранилища выводится из аккаунта и не может быть перезаписан"
        }
    }
}
