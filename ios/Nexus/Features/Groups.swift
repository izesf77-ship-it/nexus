//
//  Groups.swift
//  NEXUS
//
//  Создание группы и экран её участников. Ростер живёт на сервере, ключи — на
//  устройствах: экран только показывает состав и просит AppSession добавить
//  или убрать человека, а тот уже собирает MLS-коммиты.
//

import SwiftUI

/// Один человек в списке выбора. Контакты и результаты поиска приходят из
/// разных моделей, а выбрать нужно ровно id и подпись.
struct GroupCandidate: Identifiable, Hashable {
    let id: String
    let name: String
    let username: String
    let avatar: String?
    var verified: Bool = false

    var subtitle: String { username.isEmpty ? "" : "@" + username }
}

struct NewGroupView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    let onCreated: (APIChat) -> Void

    @State private var title = ""
    @State private var query = ""
    @State private var picked: Set<String> = []
    @State private var results: [GroupCandidate] = []
    @State private var creating = false
    @State private var error: String?
    @State private var searchTask: Task<Void, Never>?

    /// Контакты строятся из списка чатов: отдельной адресной книги в модели
    /// нет, а человек, с которым уже есть переписка, и есть контакт.
    private var contacts: [GroupCandidate] {
        var seen = Set<String>()
        var list: [GroupCandidate] = []
        for chat in session.chats {
            guard !chat.official, let id = chat.peerId, !seen.contains(id),
                  let model = session.chatModels[chat.id] else { continue }
            seen.insert(id)
            list.append(GroupCandidate(id: id, name: chat.title,
                                       username: chat.peerUsername ?? "",
                                       avatar: model.peer?.avatarURL,
                                       verified: model.peer?.verified ?? false))
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var visible: [GroupCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        var list = contacts
        for result in results where !list.contains(where: { $0.id == result.id }) {
            list.append(result)
        }
        guard !trimmed.isEmpty else { return list }
        return list.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed)
                || $0.username.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private var canCreate: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !creating
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                titleField
                selectionStrip
                list
            }
            .background(NXColor.bg)
            .navigationTitle("Новая группа")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        create()
                    } label: {
                        if creating {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Создать").fontWeight(.semibold)
                        }
                    }
                    .disabled(!canCreate)
                    .foregroundStyle(canCreate ? NXColor.accent : NXColor.textTertiary)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Кого добавить")
            .onChange(of: query) { _, value in
                search(value)
            }
            .alert("NEXUS", isPresented: Binding(get: { error != nil },
                                                 set: { if !$0 { error = nil } })) {
                Button("Хорошо", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
    }

    private var titleField: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.3.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(NXColor.accent)
                .frame(width: 34, height: 34)
                .background(NXColor.accentSoft, in: Circle())

            TextField("Название группы", text: $title)
                .font(NXFont.body)
                .textInputAutocapitalization(.sentences)
        }
        .padding(.horizontal, 14)
        .frame(height: 52)
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.top, 10)
    }

    @ViewBuilder
    private var selectionStrip: some View {
        if !picked.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(visible.filter { picked.contains($0.id) }) { person in
                        HStack(spacing: 6) {
                            AvatarView(name: person.name, size: 22, url: person.avatar)
                            HStack(spacing: 3) {
                                Text(person.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                if person.verified {
                                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 12.5))
                                }
                            }
                            Button {
                                picked.remove(person.id)
                                Haptics.tap()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(NXColor.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.leading, 4)
                        .padding(.trailing, 8)
                        .padding(.vertical, 4)
                        .background(NXColor.card, in: Capsule())
                    }
                }
                .padding(.horizontal, NXMetric.screenPadding)
            }
            .padding(.top, 10)
        }
    }

    private var list: some View {
        List {
            if visible.isEmpty {
                Text("Никого не нашли. Группу можно создать и одному — участников добавите позже.")
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                    .listRowBackground(Color.clear)
            }
            ForEach(visible) { person in
                Button {
                    toggle(person.id)
                } label: {
                    HStack(spacing: 12) {
                        AvatarView(name: person.name, size: 44, url: person.avatar)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(person.name)
                                    .font(NXFont.chatName)
                                    .foregroundStyle(NXColor.text)
                                    .lineLimit(1)
                                if person.verified {
                                    NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                                }
                            }
                            if !person.subtitle.isEmpty {
                                Text(person.subtitle)
                                    .font(NXFont.caption)
                                    .foregroundStyle(NXColor.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Image(systemName: picked.contains(person.id) ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(picked.contains(person.id) ? NXColor.accent : NXColor.textTertiary)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(NXColor.bg)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .padding(.top, 4)
    }

    private func toggle(_ id: String) {
        if picked.contains(id) { picked.remove(id) } else { picked.insert(id) }
        Haptics.tap()
    }

    private func search(_ value: String) {
        searchTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else {
            results = []
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            let users = await session.searchUsers(trimmed)
            if Task.isCancelled { return }
            results = users.map {
                GroupCandidate(id: $0.id,
                               name: $0.displayName.isEmpty ? $0.username : $0.displayName,
                               username: $0.username,
                               avatar: $0.avatarURL,
                               verified: $0.verified == true)
            }
        }
    }

    private func create() {
        guard canCreate else { return }
        creating = true
        Task {
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if let chat = await session.createGroup(title: name, memberIds: Array(picked)) {
                creating = false
                onCreated(chat)
                dismiss()
            } else {
                creating = false
                error = session.error ?? "Не удалось создать группу"
            }
        }
    }
}

// MARK: - Участники

struct GroupInfoView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    let chat: APIChat
    @Binding var members: [String: APIChatMember]

    @State private var roster: [APIChatMember] = []
    @State private var loading = true
    @State private var showAdd = false
    @State private var showMedia = false
    @State private var renaming = false
    @State private var draftTitle = ""
    @State private var confirmLeave = false
    @State private var removeTarget: APIChatMember?
    @State private var working = false
    @State private var error: String?

    private var me: APIChatMember? {
        roster.first { $0.userId == session.userId }
    }

    private var canManage: Bool { me?.canManage ?? false }
    private var liveChat: APIChat { session.chatModels[chat.id] ?? chat }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    header
                    actions
                    rosterList
                    dangerZone
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(NXColor.bg)
            .navigationTitle("Участники")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Готово") { dismiss() }
                        .foregroundStyle(NXColor.accent)
                }
            }
            .task { await reload() }
            .sheet(isPresented: $showAdd) {
                AddMemberView(chat: chat, existing: Set(roster.map(\.userId))) { userId in
                    await add(userId)
                }
            }
            .sheet(isPresented: $showMedia) {
                MediaGalleryView(chat: liveChat)
            }
            .alert("Название группы", isPresented: $renaming) {
                TextField("Название", text: $draftTitle)
                Button("Отмена", role: .cancel) {}
                Button("Сохранить") { rename() }
            } message: {
                Text("До 64 символов. Видно всем участникам.")
            }
            .confirmationDialog("Выйти из группы?",
                                isPresented: $confirmLeave,
                                titleVisibility: .visible) {
                Button("Выйти", role: .destructive) {
                    Task {
                        if await session.leave(liveChat) { dismiss() }
                    }
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Группа исчезнет из списка, история на этом устройстве удалится.")
            }
            .confirmationDialog("Удалить участника?",
                                isPresented: Binding(get: { removeTarget != nil },
                                                     set: { if !$0 { removeTarget = nil } }),
                                titleVisibility: .visible) {
                Button("Удалить", role: .destructive) {
                    if let target = removeTarget {
                        Task { await remove(target) }
                    }
                    removeTarget = nil
                }
                Button("Отмена", role: .cancel) { removeTarget = nil }
            } message: {
                Text("Человек потеряет доступ к переписке. Ключи на его устройстве будут отозваны.")
            }
            .alert("NEXUS", isPresented: Binding(get: { error != nil },
                                                 set: { if !$0 { error = nil } })) {
                Button("Хорошо", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            AvatarView(name: liveChat.displayTitle, size: 88)
                .padding(.top, 6)

            Button {
                guard canManage else { return }
                draftTitle = liveChat.displayTitle
                renaming = true
            } label: {
                HStack(spacing: 6) {
                    Text(liveChat.displayTitle)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(NXColor.text)
                    if canManage {
                        Image(systemName: "pencil")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(NXColor.textTertiary)
                    }
                }
            }
            .buttonStyle(.plain)

            Text("\(roster.count) участников · сквозное шифрование")
                .font(NXFont.caption)
                .foregroundStyle(NXColor.textSecondary)
        }
    }

    private var actions: some View {
        VStack(spacing: 0) {
            if canManage {
                Button {
                    showAdd = true
                } label: {
                    actionRow(icon: "person.badge.plus", title: "Добавить участника",
                              tint: NXColor.accent)
                }
                .buttonStyle(.plain)
                Divider().overlay(NXColor.hairline).padding(.leading, 52)
            }
            Button {
                showAdd = false
                Task { await reload() }
            } label: {
                actionRow(icon: "arrow.clockwise", title: "Обновить список",
                          tint: NXColor.textSecondary)
            }
            .buttonStyle(.plain)
            Divider().overlay(NXColor.hairline).padding(.leading, 52)
            Button {
                showMedia = true
            } label: {
                actionRow(icon: "photo.on.rectangle.angled", title: "Медиа и файлы",
                          tint: NXColor.accent)
            }
            .buttonStyle(.plain)
        }
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func actionRow(icon: String, title: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28)
            Text(title)
                .font(NXFont.body)
                .foregroundStyle(NXColor.text)
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .contentShape(Rectangle())
    }

    private var rosterList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Участники")
                .font(NXFont.captionMedium)
                .foregroundStyle(NXColor.textSecondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                ForEach(Array(roster.enumerated()), id: \.element.id) { pair in
                    memberRow(pair.element)
                    if pair.offset < roster.count - 1 {
                        Divider().overlay(NXColor.hairline).padding(.leading, 58)
                    }
                }
            }
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func memberRow(_ member: APIChatMember) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: member.title, size: 42, url: member.avatarURL)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(member.userId == session.userId ? "Вы" : member.title)
                        .font(NXFont.chatName)
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    if member.userId != session.userId, member.isVerified {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                    }
                    if member.isOwner {
                        Text("владелец")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(NXColor.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(NXColor.accentSoft, in: Capsule())
                    }
                }
                if !member.username.isEmpty {
                    Text("@" + member.username)
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if canManage, member.userId != session.userId, !member.isOwner {
                Button {
                    removeTarget = member
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.system(size: 18))
                        .foregroundStyle(NXColor.danger.opacity(0.85))
                }
                .buttonStyle(.plain)
                .disabled(working)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 60)
        .contentShape(Rectangle())
    }

    private var dangerZone: some View {
        VStack(spacing: 0) {
            Button {
                confirmLeave = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 28)
                    Text("Выйти из группы")
                        .font(NXFont.body)
                    Spacer()
                }
                .foregroundStyle(NXColor.danger)
                .padding(.horizontal, 14)
                .frame(height: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: действия

    private func reload() async {
        roster = await session.chatMembers(liveChat)
        var map: [String: APIChatMember] = [:]
        for member in roster { map[member.userId] = member }
        members = map
        loading = false
    }

    private func add(_ userId: String) async {
        working = true
        let ok = await session.addMember(userId: userId, to: liveChat)
        working = false
        if ok {
            await reload()
        } else {
            error = session.error ?? "Не удалось добавить участника"
        }
    }

    private func remove(_ member: APIChatMember) async {
        working = true
        let ok = await session.removeMember(member, from: liveChat)
        working = false
        if ok {
            await reload()
        } else {
            error = session.error ?? "Не удалось удалить участника"
        }
    }

    private func rename() {
        let title = draftTitle
        Task {
            if !(await session.rename(liveChat, to: title)) {
                error = session.error ?? "Не удалось переименовать группу"
            }
        }
    }
}

// MARK: - Добавление участника

struct AddMemberView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    let chat: APIChat
    let existing: Set<String>
    let onAdd: (String) async -> Void

    @State private var query = ""
    @State private var results: [APIUser] = []
    @State private var working: String?
    @State private var searchTask: Task<Void, Never>?

    private var candidates: [APIUser] {
        results.filter { !existing.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                if candidates.isEmpty {
                    Text(query.count < 2
                         ? "Введите имя или @username, чтобы найти человека."
                         : "Никого не нашли.")
                        .font(NXFont.caption)
                        .foregroundStyle(NXColor.textSecondary)
                        .listRowBackground(Color.clear)
                }
                ForEach(candidates) { user in
                    Button {
                        add(user)
                    } label: {
                        HStack(spacing: 12) {
                            AvatarView(name: user.displayName.isEmpty ? user.username : user.displayName,
                                       size: 42, url: user.avatarURL)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(user.displayName.isEmpty ? user.username : user.displayName)
                                        .font(NXFont.chatName)
                                        .foregroundStyle(NXColor.text)
                                    if user.verified == true {
                                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16))
                                    }
                                }
                                Text("@" + user.username)
                                    .font(NXFont.caption)
                                    .foregroundStyle(NXColor.textSecondary)
                            }
                            Spacer()
                            if working == user.id {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(NXColor.accent)
                            }
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(working != nil)
                    .listRowBackground(NXColor.bg)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(NXColor.bg)
            .navigationTitle("Добавить")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Имя или @username")
            .onChange(of: query) { _, value in
                search(value)
            }
        }
    }

    private func search(_ value: String) {
        searchTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else {
            results = []
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            let users = await session.searchUsers(trimmed)
            if Task.isCancelled { return }
            results = users
        }
    }

    private func add(_ user: APIUser) {
        working = user.id
        Task {
            await onAdd(user.id)
            working = nil
            Haptics.success()
        }
    }
}
