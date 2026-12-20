import Foundation
import SwiftUI
import NexusCore

struct NXPresenceEditor: View {
    let session: Session
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var draft = APIPresencePrivacy()
    @State private var original: APIPresencePrivacy?
    @State private var busy = false
    @State private var problem: String?
    @State private var query = ""
    @State private var results: [APIUser] = []
    @State private var people: [String: String] = [:]
    @State private var searching = false
    @State private var searchProblem = false
    @State private var saved = false

    var body: some View {
        NXPanel("Приватность", close: onClose) {
            if let problem { Text(problem).foregroundStyle(p.danger) }
            if original != nil {
                Text("Кто видит точное время визита").font(.system(size: 17, weight: .semibold))
                VStack(spacing: 8) {
                    mode("all", "Все")
                    mode("contacts", "Контакты")
                    mode("nobody", "Никто")
                }
                Text(explanation).font(.system(size: 14)).foregroundStyle(p.textSecondary)
                exceptions(draft.allow, title: "Всегда разрешать")
                exceptions(draft.never, title: "Всегда скрывать")
                Text("Добавить исключение").font(.system(size: 17, weight: .semibold))
                TextField("@username", text: $query)
                    .autocorrectionDisabled(true).textInputAutocapitalization(.never).accountCard(p)
                if searching { ProgressView() }
                if searchProblem { Text("Не удалось выполнить поиск").foregroundStyle(p.danger) }
                if !searching && !searchProblem && term.count >= 3 && results.isEmpty {
                    Text("Совпадений нет").foregroundStyle(p.textSecondary)
                }
                ForEach(results) { user in
                    VStack(alignment: .leading, spacing: 10) {
                        Text("@\(user.username)")
                        HStack {
                            Button("Разрешить") { add(user, allow: true) }.foregroundStyle(p.accent)
                            Spacer()
                            Button("Скрыть") { add(user, allow: false) }.foregroundStyle(p.danger)
                        }
                    }.accountCard(p)
                }
                if saved && original == draft { Text("Настройки сохранены").foregroundStyle(p.accent) }
                Button("Сохранить") { Task { await sync(save: true) } }
                    .foregroundStyle(p.accent).frame(minHeight: 46).disabled(busy || draft == original)
            } else if !busy {
                Button("Повторить") { Task { await sync(save: false) } }
            }
            if busy { ProgressView() }
        }
        .task { await sync(save: false) }
        .task(id: term) { await search() }
    }

    private var term: String { NXChatFilter(query, unreadOnly: false).query }

    private var explanation: String {
        switch draft.privacy {
        case "all": return "Статус и точное время видят все, кроме людей в списке скрытия."
        case "contacts": return "Остальные видят примерное время визита без статуса."
        default: return "Время визита показывается приблизительно. Статус «в сети» может оставаться видимым."
        }
    }

    private func mode(_ key: String, _ title: String) -> some View {
        NXChoice(title: title, selected: draft.privacy == key) { draft.privacy = key }
            .disabled(busy)
    }

    @ViewBuilder private func exceptions(_ ids: [String], title: String) -> some View {
        if !ids.isEmpty {
            Text(title).font(.system(size: 16, weight: .semibold))
            ForEach(ids, id: \.self) { id in
                HStack {
                    Text(people[id] ?? id).lineLimit(1)
                    Spacer()
                    Button("Убрать") { draft.setException(id, allowed: nil) }
                        .foregroundStyle(p.accent).disabled(busy)
                }.accountCard(p)
            }
        }
    }

    private func add(_ user: APIUser, allow: Bool) {
        guard !busy else { return }
        people[user.id] = "@" + user.username
        draft.setException(user.id, allowed: allow)
        query = ""
        results = []
    }

    @MainActor private func search() async {
        let value = term
        results = []
        searchProblem = false
        searching = value.count >= 3
        guard searching else { return }
        do {
            try await Task.sleep(nanoseconds: 300_000_000)
            let found = try await session.api.searchUsers(value)
            guard !Task.isCancelled, term == value else { return }
            results = found.filter { $0.id != session.me?.id && $0.official != true }
        } catch {
            guard !Task.isCancelled, term == value else { return }
            searchProblem = true
        }
        searching = false
    }

    @MainActor private func sync(save: Bool) async {
        guard !busy else { return }
        busy = true
        saved = false
        problem = nil
        do {
            let response: APIPresencePrivacy
            if save {
                response = try await session.api.putPresencePrivacy(draft)
            } else {
                response = try await session.api.presencePrivacy()
            }
            draft = response
            original = response
            saved = save
            busy = false
            for id in response.allow + response.never where people[id] == nil {
                guard !Task.isCancelled else { return }
                if let user = try? await session.api.user(id: id) { people[id] = "@" + user.username }
            }
        } catch {
            problem = save ? "Изменения не сохранены. Повторите попытку." : "Не удалось загрузить настройки."
            busy = false
        }
    }
}

struct NXLimitsScreen: View {
    let session: Session
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var info: APIRestrictions?
    @State private var busy = false
    @State private var sent = false
    @State private var text = ""
    @State private var problem: String?
    private var clean: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NXPanel("Ограничения", close: onClose) {
            if let problem {
                Text(problem).foregroundStyle(p.danger)
                Button("Обновить статус") { Task { await load() } }.disabled(busy)
            }
            if let info {
                Text(summary(info.level)).font(.system(size: 19, weight: .semibold))
                if let reason = info.reason, !reason.isEmpty { Text(reason) }
                if let date = DateParsing.date(from: info.restrictedUntil) {
                    Text("До " + DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short))
                }
                Text("Что это значит на практике").font(.caption).foregroundStyle(p.textSecondary)
                VStack(spacing: 14) {
                    row("Сообщений в минуту", info.limits.messagesPerMinute)
                    row("Новых диалогов в сутки", info.limits.newChatsPerDay)
                    row("Контактов в день", info.limits.contactsPerDay)
                    row("Жалоб в сутки", info.limits.reportsPerDay)
                }.accountCard(p)
                if let appeal = info.appeal {
                    Text("Апелляция отправлена").font(.headline)
                    if let date = DateParsing.date(from: appeal.createdAt) {
                        let status = appeal.status == "pending" ? "Рассматривается" : appeal.status
                        Text(status + " · " + DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short))
                            .font(.caption).foregroundStyle(p.textSecondary)
                    } else { Text(appeal.status) }
                } else if sent {
                    Text("Апелляция принята. Ответ придёт в этот аккаунт.").foregroundStyle(p.accent)
                } else if info.appealable {
                    Text("Апелляция").font(.headline)
                    Text("Объясните, почему ограничение стоит пересмотреть. Текст увидит только модератор.")
                    TextField("Что произошло", text: $text, axis: .vertical)
                        .lineLimit(8).accountCard(p).disabled(busy)
                    Text("\(text.count) / 2000").foregroundStyle(text.count > 2000 ? p.danger : p.textSecondary)
                    NXAuthButton(title: "Отправить апелляцию", enabled: !busy && !clean.isEmpty && text.count <= 2000) {
                        Task { await submit() }
                    }
                }
                Text("Уровень пересматривается автоматически: старые нарушения перестают учитываться, а новый аккаунт со временем становится обычным.")
                    .font(.caption).foregroundStyle(p.textSecondary)
            }
            if busy { ProgressView() }
        }.task { await load() }
    }

    private func summary(_ level: String) -> String {
        switch level {
        case "blocked": return "Аккаунт заблокирован"
        case "restricted": return "Действуют ограничения"
        case "new": return "Новый аккаунт"
        case "normal": return "Ограничений нет"
        default: return "Лимиты аккаунта"
        }
    }

    private func row(_ title: String, _ count: Int) -> some View {
        HStack { Text(title); Spacer(); Text(count > 0 ? String(count) : "нет").foregroundStyle(p.accent) }
    }

    @MainActor private func load() async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do { info = try await session.api.restrictions() }
        catch { problem = "Не удалось обновить ограничения." }
    }

    @MainActor private func submit() async {
        guard !busy, !sent, !clean.isEmpty, text.count <= 2000, info?.appealable == true else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do {
            _ = try await session.api.createAppeal(text: clean)
            sent = true
            text = ""
            if let fresh = try? await session.api.restrictions() { info = fresh }
        } catch { problem = "Отправку не удалось подтвердить. Проверьте статус." }
    }
}
