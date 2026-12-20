//
//  NewChatView.swift
//  NexusAndroid
//
//  Новый чат и новая группа. Поиск идёт по @username через тот же
//  /v1/users/search, что и на iOS: сервер не отдаёт список всех подряд,
//  только совпадения от трёх символов.
//

import Foundation
import SwiftUI
import NexusCore

struct NewChatView: View {
    let session: Session
    @Environment(\.nx) var p
    @Environment(\.dismiss) var dismiss

    @State var query = ""
    @State var results: [APIUser] = []
    @State var isSearching = false
    @State private var failed = false
    @State private var retry = 0
    private var term: String { NXChatFilter(query, unreadOnly: false).query }
    @State var opened = false

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        searchField

                        if isSearching {
                            ProgressView().tint(p.accent).padding(.top, 12)
                        }

                        ForEach(results) { user in
                            Button {
                                Task {
                                    await session.startChat(with: user)
                                    opened = true
                                    dismiss()
                                }
                            } label: {
                                userRow(user)
                            }
                            .buttonStyle(.plain)
                        }

                        if !query.isEmpty && results.isEmpty && !isSearching {
                            if failed {
                                Button("Не удалось найти людей. Повторить") { retry += 1 }
                                    .foregroundStyle(p.accent)
                            } else {
                                Text(term.count < 3 ? "Введите хотя бы три символа" : "Никого не нашли. Проверьте начало @username.")
                                    .font(.system(size: 14))
                                    .foregroundStyle(p.textSecondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.top, 18)
                                    .padding(.horizontal, 20)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .task(id: "\(retry):\(term)") { await search() }
            .navigationTitle("Новый чат")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
    }

    var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(p.textTertiary)

            TextField("@username", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(p.text)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .onSubmit { retry += 1 }

            if !query.isEmpty {
                Button {
                    query = ""
                    results = []
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(p.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 56)
        .background(p.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    func userRow(_ user: APIUser) -> some View {
        HStack(spacing: 12) {
            NXAvatar(name: user.displayName, size: 44, url: user.avatarURL)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(user.displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                    if user.official == true || user.verified == true {
                        NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 15))
                    }
                }
                Text("@" + user.username)
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(p.textTertiary)
        }
        .padding(12)
        .background(p.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @MainActor
    func search() async {
        let value = term
        results = []
        failed = false
        isSearching = value.count >= 3
        guard isSearching else { return }
        do {
            try await Task.sleep(nanoseconds: 280_000_000)
            try Task.checkCancellation()
            let found = try await session.api.searchUsers(value)
            guard !Task.isCancelled, term == value else { return }
            results = found.filter { $0.official != true && $0.id != session.me?.id && $0.id != NXSystemIdentity.userID }
        } catch {
            guard !Task.isCancelled, term == value else { return }
            failed = true
        }
        isSearching = false
    }
}

enum NXGroupPicker {
    static let maxInvitees = 31 // The API limit of 32 includes the creator.

    static func canCreate(_ title: String, invitees: Int, busy: Bool) -> Bool {
        let n = title.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
        return !busy && (1...64).contains(n) && invitees <= maxInvitees
    }

    static func candidates(contacts: [APIUser], results: [APIUser], owner: String?, query: String) -> [APIUser] {
        var seen = Set<String>()
        let sorted = contacts.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        return (sorted + results).filter { user in
            guard user.id != owner, user.id != NXSystemIdentity.userID, user.official != true,
                  seen.insert(user.id).inserted else { return false }
            return query.isEmpty || user.displayName.localizedCaseInsensitiveContains(query)
                || user.username.localizedCaseInsensitiveContains(query)
        }
    }
}

struct NewGroupView: View {
    let session: Session
    @Environment(\.nx) private var p
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var query = ""
    @State private var results: [APIUser] = []
    @State private var selected: [APIUser] = []
    @State private var isSearching = false
    @State private var isCreating = false
    @State private var failed = false
    @State private var retry = 0
    @State private var warning: String?

    private var term: String { NXChatFilter(query, unreadOnly: false).query }
    private var visible: [APIUser] {
        let contacts = session.chats.filter { !$0.isOfficial && !$0.isSaved && $0.type == "direct" }.compactMap { $0.peer }
        return NXGroupPicker.candidates(contacts: contacts, results: results, owner: session.me?.id, query: term)
    }
    private var canCreate: Bool { NXGroupPicker.canCreate(title, invitees: selected.count, busy: isCreating) }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 4) {
                Button { dismiss() } label: { NXToolbarLabel(title: "Отмена") }
                    .buttonStyle(.plain).disabled(isCreating)
                Spacer(minLength: 0)
                Text("Новая группа").font(p.font(17, weight: .semibold))
                    .foregroundStyle(p.text).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                Button { create() } label: {
                    if isCreating { ProgressView().tint(p.accent).frame(width: 88, height: 40) }
                    else { NXToolbarLabel(title: "Создать").opacity(canCreate ? 1 : 0.52) }
                }.buttonStyle(.plain).disabled(!canCreate)
            }
            NXSheetSearch(query: $query, placeholder: "Кого добавить").disabled(isCreating)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "person.2.fill").foregroundStyle(p.accent)
                            .frame(width: 34, height: 34).background(p.accentSoft, in: Circle())
                        TextField("Название группы", text: $title).textFieldStyle(.plain)
                            .font(.system(size: 16)).foregroundStyle(p.text)
                    }.padding(.horizontal, 14).frame(minHeight: 56)
                        .background(p.card, in: RoundedRectangle(cornerRadius: 14))
                    if title.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count > 64 {
                        Text("Максимум 64 символа").font(.caption).foregroundStyle(p.danger)
                    }
                    if !selected.isEmpty { selection }
                    if let warning { Text(warning).font(.caption).foregroundStyle(p.danger) }
                    if isSearching { ProgressView().tint(p.accent) }
                    if failed {
                        Button("Не удалось найти людей. Повторить") { retry += 1 }.foregroundStyle(p.accent)
                    } else if visible.isEmpty && !isSearching {
                        Text("Никого не нашли. Группу можно создать и одному — участников добавите позже.")
                            .font(.subheadline).foregroundStyle(p.textSecondary)
                    }
                    ForEach(visible) { user in
                        participant(user)
                        Divider().padding(.leading, 56)
                    }
                }.padding(.top, 12).padding(.bottom, 32).disabled(isCreating)
            }
            .task(id: String(retry) + ":" + term) { await search() }
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, 18).padding(.top, 10)
        .background(NXScreenBackground())
        .interactiveDismissDisabled(isCreating)
    }

    private var selection: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(selected) { user in
                    Button { toggle(user) } label: {
                        HStack(spacing: 6) {
                            NXAvatar(name: user.displayName, size: 26, url: user.avatarURL)
                            Text(user.displayName).font(.system(size: 13, weight: .medium)).lineLimit(1)
                            Image(systemName: "xmark").font(.caption)
                        }.foregroundStyle(p.accent).padding(6).background(p.accentSoft, in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func participant(_ user: APIUser) -> some View {
        let picked = selected.contains { $0.id == user.id }
        return Button { toggle(user) } label: {
            HStack(spacing: 12) {
                NXAvatar(name: user.displayName, size: 44, url: user.avatarURL)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(user.displayName).font(p.font(16.5, weight: .semibold)).foregroundStyle(p.text).lineLimit(1)
                        if user.verified == true { NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 16.5)) }
                    }
                    Text("@" + user.username).font(p.font(13)).foregroundStyle(p.textSecondary)
                }
                Spacer(minLength: 0)
                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 21)).foregroundStyle(picked ? p.accent : p.textTertiary)
            }.frame(maxWidth: .infinity).background(Color.clear)
        }.buttonStyle(.plain)
    }

    private func toggle(_ user: APIUser) {
        warning = nil
        if let index = selected.firstIndex(where: { $0.id == user.id }) {
            selected.remove(at: index)
        } else if selected.count < NXGroupPicker.maxInvitees {
            selected.append(user)
        } else {
            warning = "В группе может быть до 32 человек вместе с вами."
        }
    }

    @MainActor private func search() async {
        let value = term
        results = []
        failed = false
        isSearching = value.count >= 3
        guard isSearching else { return }
        do {
            try await Task.sleep(nanoseconds: 280_000_000)
            try Task.checkCancellation()
            let found = try await session.api.searchUsers(value)
            guard !Task.isCancelled, term == value else { return }
            results = found
        } catch {
            guard !Task.isCancelled, term == value else { return }
            failed = true
        }
        isSearching = false
    }

    private func create() {
        guard canCreate else { return }
        isCreating = true
        warning = nil
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            guard let chat = await session.createGroup(title: name, members: selected) else {
                warning = session.error ?? "Не удалось создать группу"
                isCreating = false
                return
            }
            dismiss()
            await session.open(chat)
        }
    }
}
