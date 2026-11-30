import SwiftUI

@main
struct NexusApp: App {
    @StateObject private var session = AppSession()

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(session).tint(NexusTheme.accent)
        }
    }
}

@MainActor
final class AppSession: ObservableObject {
    @Published var tokens: TokenPair?
    @Published var userId: String?
    @Published var deviceId: String?
    @Published var error: String?
    @Published var pendingRecovery: String?

    let api: APIClient
    let crypto: CryptoBridge
    let identity: DeviceIdentity

    init() {
        let config = AppConfig.current
        self.api = APIClient(baseURL: config.baseURL)
        self.identity = DeviceIdentity.loadOrCreate()
        self.crypto = CryptoBridge(deviceId: identity.deviceId)
        self.deviceId = identity.deviceId
    }

    func createAccount(username: String) async {
        error = nil
        do {
            let result = try await api.register(username: username,
                                                displayName: username,
                                                accountKey: identity.publicKeyBase64)
            userId = result.user.id
            pendingRecovery = result.recoveryKey
            try await loginWith(username: username, recoveryKey: result.recoveryKey, userId: result.user.id)
        } catch { self.error = error.localizedDescription }
    }

    func signIn(username: String, recoveryKey: String) async {
        error = nil
        do {
            let user = try await api.lookup(username: username)
            try await loginWith(username: username, recoveryKey: recoveryKey, userId: user.id)
        } catch { self.error = error.localizedDescription }
    }

    private func loginWith(username: String, recoveryKey: String, userId: String) async throws {
        let issued = ISO8601DateFormatter().string(from: Date())
        let message = "nexus-device-v1|\(userId)|\(identity.deviceId)|\(identity.publicKeyBase64)|\(issued)"
        let payload = DevicePayload(deviceId: identity.deviceId,
                                    publicKey: identity.publicKeyBase64,
                                    certificate: identity.sign(message),
                                    issuedAt: issued,
                                    platform: "ios",
                                    name: UIDevice.current.name)
        let result = try await api.login(username: username, recoveryKey: recoveryKey, device: payload)
        tokens = result.tokens
        self.userId = result.user.id
        deviceId = result.device.id
        await api.setCredentials(accessToken: result.tokens.accessToken, deviceId: result.device.id)
        try KeychainStore.save(Data(result.tokens.refreshToken.utf8), for: "refresh")
    }

    func signOut() async {
        tokens = nil
        userId = nil
        deviceId = nil
        await api.clearCredentials()
        try? KeychainStore.delete("refresh")
    }
}

struct RootView: View {
    @EnvironmentObject var session: AppSession
    var body: some View {
        if session.tokens == nil { OnboardingView() } else { ChatsView() }
    }
}
