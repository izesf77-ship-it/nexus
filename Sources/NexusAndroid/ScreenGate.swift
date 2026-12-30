import Foundation
import SwiftUI
import Observation
#if os(iOS)
import LocalAuthentication
#endif

/// Device-local screen protection, independent of account recovery and MLS.
@MainActor @Observable final class NXScreenLock {
    static let shared = NXScreenLock()
    private static let key = "nexus.screen-lock.v1"
    private(set) var enabled: Bool
    private(set) var locked: Bool
    private(set) var pending = false
    private(set) var failure = false

    private init() {
        let value = UserDefaults.standard.bool(forKey: Self.key)
        enabled = value
        locked = value
    }

    func background() {
        if enabled { locked = true }
    }

    func verify(setting: Bool? = nil) {
        guard !pending else { return }
        pending = true
        failure = false
        #if os(iOS)
        Task { @MainActor in
            let context = LAContext()
            let reason = setting == nil ? "Открыть Nexus" : "Изменить блокировку Nexus"
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error:nil) else {
                finish(false, setting)
                return
            }
            let success = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason:reason)) == true
            finish(success, setting)
        }
        #else
        AndroidBridge.confirmScreenLock { status in
            Task { @MainActor in self.finish(status == "verified", setting) }
        }
        #endif
    }

    private func finish(_ success:Bool,_ setting:Bool?) {
        pending = false
        failure = !success
        guard success else { return }
        if let setting {
            UserDefaults.standard.set(setting, forKey:Self.key)
            enabled = setting
            #if os(Android)
            AndroidBridge.secureScreen(setting)
            #endif
        }
        locked = false
    }
}

struct NXScreenGate: View {
    private let lock = NXScreenLock.shared
    var body: some View {
        Group {
            if lock.locked {
                VStack(spacing:18) {
                    Image(systemName: "lock.fill").font(.system(size: 30, weight: .medium))
                        .frame(width: 76, height: 76).background(Color.accentColor.opacity(0.12), in: Circle())
                    Text("Nexus заблокирован").font(.title2.bold()).multilineTextAlignment(.center)
                    if lock.pending { ProgressView() }
                    Button { lock.verify() } label: {
                        Text(lock.pending ? "Подтверждение…" : "Разблокировать").font(.headline)
                            .frame(maxWidth: 280, minHeight: 44)
                    }.buttonStyle(.borderedProminent).disabled(lock.pending)
                    if lock.failure {
                        Text("Подтвердите вход с помощью блокировки экрана устройства.")
                            .font(.footnote).multilineTextAlignment(.center)
                    }
                }.padding(28).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                RootView()
            }
        }
        .onAppear {
            #if os(Android)
            AndroidBridge.secureScreen(lock.enabled)
            #endif
        }
    }
}

struct NXScreenSetting: View {
    private let lock = NXScreenLock.shared
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Toggle("Блокировка Nexus",isOn:Binding(get:{ lock.enabled },set:{ lock.verify(setting:$0) }))
                .disabled(lock.pending)
            Text(lock.failure ? "Не удалось подтвердить личность. Проверьте блокировку устройства." :
                "После сворачивания для входа потребуется биометрия или код устройства.")
                .font(.footnote).foregroundStyle(.secondary)
        }.padding(16)
    }
}
