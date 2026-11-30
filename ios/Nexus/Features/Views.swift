import SwiftUI

struct OnboardingView: View {
    @EnvironmentObject var session: AppSession
    @State private var username = ""
    @State private var recoveryKey = ""
    @State private var busy = false
    @State private var showRecovery = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 24) {
                Spacer()
                Text("NEXUS")
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .foregroundStyle(NexusTheme.accent)
                Text("Приватный мессенджер без рекламы и обязательных подписок.")
                    .font(.title3)
                Text("Переписка защищена сквозным шифрованием. Сервер не видит текст сообщений.")
                    .foregroundStyle(.secondary)

                TextField("username", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                SecureField("recovery key (для входа)", text: $recoveryKey)
                    .textFieldStyle(.roundedBorder)

                Button {
                    Task { await createAccount() }
                } label: {
                    Text("Создать аккаунт").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(username.count < 5 || busy)

                Button {
                    Task { await login() }
                } label: {
                    Text("Войти").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(username.count < 5 || recoveryKey.isEmpty || busy)

                if let error = session.error {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
                Spacer()
            }
            .padding(24)
            .background(NexusTheme.background.ignoresSafeArea())
            .sheet(isPresented: $showRecovery) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Сохраните recovery key").font(.title2.bold())
                    Text("Он показывается один раз. Без него и без устройства доступ к аккаунту будет потерян.")
                    Text(session.pendingRecovery ?? "")
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Я сохранил ключ") { showRecovery = false }
                        .buttonStyle(.borderedProminent)
                }
                .padding(24)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func createAccount() async {
        busy = true; defer { busy = false }
        await session.createAccount(username: username)
        if session.pendingRecovery != nil { showRecovery = true }
    }

    private func login() async {
        busy = true; defer { busy = false }
        await session.signIn(username: username, recoveryKey: recoveryKey)
    }
}

struct ChatsView: View {
    @EnvironmentObject var session: AppSession
    @State private var chats: [APIChat] = []
    @State private var newUsername = ""
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if chats.isEmpty && !loading {
                    ContentUnavailableView("Пока нет чатов", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Найдите пользователя по username, чтобы начать защищённый диалог."))
                } else {
                    List(chats) { chat in
                        NavigationLink {
                            ChatView(chat: chat)
                        } label: {
                            ChatRow(chat: chat)
                        }
                    }
                }
            }
            .navigationTitle("Чаты")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SettingsView()
                    } label: { Image(systemName: "gearshape") }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await session.signOut() } } label: { Image(systemName: "rectangle.portrait.and.arrow.right") }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    TextField("username", text: $newUsername)
                        .textInputAutocapitalization(.never)
                        .textFieldStyle(.roundedBorder)
                    Button("Начать") { Task { await startChat() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(newUsername.count < 3)
                }
                .padding()
                .background(.ultraThinMaterial)
            }
            .task { await load() }
            .refreshable { await load() }
            .alert("Ошибка", isPresented: .constant(error != nil)) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    private func load() async {
        loading = true; defer { loading = false }
        do { chats = try await session.api.chats() } catch { self.error = error.localizedDescription }
    }

    private func startChat() async {
        do {
            let user = try await session.api.lookup(username: newUsername)
            let chat = try await session.api.createDirectChat(peerId: user.id)
            newUsername = ""
            await load()
            _ = chat
        } catch { self.error = error.localizedDescription }
    }
}

struct ChatRow: View {
    let chat: APIChat
    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(NexusTheme.surface)
                .frame(width: 44, height: 44)
                .overlay(Text(String((chat.peer?.displayName ?? chat.title ?? "?").prefix(1))).font(.headline))
            VStack(alignment: .leading, spacing: 4) {
                Text(chat.peer?.displayName ?? chat.title ?? "Диалог").font(.headline)
                Text("Защищённый чат").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if chat.unreadCount > 0 {
                Text("\(chat.unreadCount)").font(.caption.bold())
                    .padding(6).background(NexusTheme.accent).clipShape(Capsule())
            }
        }
    }
}

struct ChatView: View {
    @EnvironmentObject var session: AppSession
    let chat: APIChat
    @State private var messages: [APIMessage] = []
    @State private var plaintexts: [String: String] = [:]
    @State private var draft = ""
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(messages) { message in
                        HStack {
                            if message.senderId == session.userId { Spacer() }
                            Text(plaintexts[message.id] ?? "…")
                                .padding(10)
                                .background(message.senderId == session.userId ? NexusTheme.accent : NexusTheme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            if message.senderId != session.userId { Spacer() }
                        }
                    }
                }
                .padding()
            }
            HStack {
                TextField("Сообщение", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                Button { Task { await send() } } label: { Image(systemName: "arrow.up.circle.fill") }
                    .font(.title2)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
        }
        .navigationTitle(chat.peer?.displayName ?? "Чат")
        .task { await refresh() }
        .alert("Ошибка", isPresented: .constant(error != nil)) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func refresh() async {
        do {
            messages = try await session.api.messages(chatId: chat.id)
            for message in messages where plaintexts[message.id] == nil {
                guard case .string(let hex)? = message.payload["ciphertext_hex"],
                      let data = Data(hexString: hex),
                      let (kind, plain) = session.crypto.process(groupId: chat.id, message: data),
                      kind == 0 else { continue }
                plaintexts[message.id] = String(data: plain, encoding: .utf8) ?? "‹вложение›"
            }
        } catch { self.error = error.localizedDescription }
    }

    private func send() async {
        let text = draft
        draft = ""
        guard session.crypto.createGroup(chat.id) || true else { return }
        guard let ciphertext = session.crypto.encrypt(groupId: chat.id, plaintext: Data(text.utf8)) else {
            error = "Не удалось зашифровать сообщение"
            return
        }
        do {
            try await session.api.send(chatId: chat.id, ciphertext: ciphertext)
            await refresh()
        } catch { self.error = error.localizedDescription }
    }
}

struct SettingsView: View {
    var body: some View {
        List {
            Section("Безопасность") {
                NavigationLink("Устройства") { DevicesView() }
                NavigationLink("Приватность") { Text("Экран приватности") }
            }
            Section("О приложении") {
                Text("NEXUS 0.1.0")
                Text("Шифрование: MLS (OpenMLS)").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Настройки")
    }
}

struct DevicesView: View {
    @EnvironmentObject var session: AppSession
    @State private var devices: [APIDevice] = []

    var body: some View {
        List(devices) { device in
            VStack(alignment: .leading) {
                Text(device.name).font(.headline)
                Text(device.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                Text(device.trusted == true ? "Доверенное устройство" : "Не подтверждено")
                    .font(.caption)
                    .foregroundStyle(device.trusted == true ? .green : .orange)
            }
        }
        .navigationTitle("Устройства")
        .task {
            devices = (try? await session.api.devices()) ?? []
        }
    }
}

extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var data = Data(capacity: hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
