//
//  DeviceAttestation.swift
//  NEXUS
//
//  Apple App Attest: доказательство, что запрос пришёл от настоящего
//  приложения на настоящем устройстве. Это сигнал, а не пропуск: в
//  симуляторе, на старом железе и в некоторых регионах сервис недоступен,
//  и отказывать таким людям было бы хуже, чем риск, который он закрывает.
//  Поэтому при недоступности возвращается nil, а сервер применяет обычные
//  лимиты.
//

import Foundation
import CryptoKit

#if canImport(DeviceCheck)
import DeviceCheck
#endif

enum DeviceAttestation {
    private static let keyTag = "appAttestKeyId"

    /// Возвращает attestation для регистрации или nil, если платформа его не
    /// поддерживает либо сервер не просил. Ошибка не пробрасывается: человек
    /// не должен остаться без регистрации из-за необязательного сигнала.
    static func obtain(api: APIClient, enabled: Bool) async -> APIAttestation? {
        guard enabled else { return nil }
        #if canImport(DeviceCheck)
        guard DCAppAttestService.shared.isSupported else { return nil }
        do {
            let challenge = try await api.attestationChallenge(platform: "ios")
            guard let challengeData = Data(base64Encoded: challenge.challenge) else {
                return nil
            }
            let clientDataHash = Data(SHA256.hash(data: challengeData))
            let keyId = try await loadOrCreateKey()
            do {
                let token = try await attest(keyId: keyId, clientDataHash: clientDataHash)
                return APIAttestation(platform: "ios",
                                      token: token.base64EncodedString(),
                                      keyId: keyId,
                                      challenge: challenge.challenge)
            } catch {
                // A key can be invalidated by a restore or an OS update. One
                // fresh key is worth trying; more than one is a loop.
                KeychainStore.delete(keyTag)
                let fresh = try await loadOrCreateKey()
                let token = try await attest(keyId: fresh, clientDataHash: clientDataHash)
                return APIAttestation(platform: "ios",
                                      token: token.base64EncodedString(),
                                      keyId: fresh,
                                      challenge: challenge.challenge)
            }
        } catch {
            NexusLog.error("app attest: \(error.localizedDescription)")
            return nil
        }
        #else
        return nil
        #endif
    }

    #if canImport(DeviceCheck)
    private static func loadOrCreateKey() async throws -> String {
        if let data = KeychainStore.load(keyTag),
           let saved = String(data: data, encoding: .utf8), !saved.isEmpty {
            return saved
        }
        let keyId = try await generateKey()
        try KeychainStore.saveVerified(Data(keyId.utf8), for: keyTag)
        return keyId
    }

    private static func generateKey() async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            DCAppAttestService.shared.generateKey { keyId, error in
                if let keyId {
                    continuation.resume(returning: keyId)
                } else {
                    continuation.resume(throwing: error ?? NXError.crypto)
                }
            }
        }
    }

    private static func attest(keyId: String, clientDataHash: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            DCAppAttestService.shared.attestKey(keyId, clientDataHash: clientDataHash) { attestation, error in
                if let attestation {
                    continuation.resume(returning: attestation)
                } else {
                    continuation.resume(throwing: error ?? NXError.crypto)
                }
            }
        }
    }
    #endif
}
