"""Inject a single fake registration into the disposable x86_64 simulator only."""
from pathlib import Path
src = Path('Sources/NexusAndroid')
p = src/'RootView.swift'
p.write_text(p.read_text().replace('https://nexus.valhalla.zoomix-one.ru','http://127.0.0.1:19852'))
p = src/'Session.swift'
s = p.read_text()
anchor = '        savedUsername = cached?.username'
assert anchor in s
p.write_text(s.replace(anchor, anchor+'''
        if cached == nil && baseURL.absoluteString == "http://127.0.0.1:19852" {
            do {
                let key = try RecoveryKey.generate(using: RegistrationSecretStore())
                let seed = RegistrationSecretStore.randomData(32)
                try await establish(seed: seed, username: "testuser", credential: .secret(Data(repeating: 1, count: 32)),
                                    key: key, attempt: authEpoch.begin())
                guard AndroidSecureStore.save(username: "testuser", recoveryKey: key.text, autoLogin: true)
                    else { fatalError("fixture keystore write failed") }
                logger.info("fixture.ready")
                return
            } catch { fatalError("initial fixture login failed") }
        }
'''))
