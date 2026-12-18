//
//  NewChatView.swift
//  NexusAndroid
//
//  Новый чат и новая группа. Поиск идёт по @username через тот же
//  /v1/users/search, что и на iOS: сервер не отдаёт список всех подряд,
//  только совпадения от трёх символов.
//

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
    @State var showGroup = false
    @State var opened = false

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        searchField

                        Button {
                            showGroup = true
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle().fill(p.accentSoft)
                                    Image(systemName: "person.2.fill")
                                        .font(.system(size: 16))
                                        .foregroundStyle(p.accent)
                                }
                                .frame(width: 42, height: 42)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Новая группа")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(p.text)
                                    Text("Выберите участников и название")
                                        .font(.system(size: 12))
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
                        .buttonStyle(.plain)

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
            .sheet(isPresented: $showGroup) {
                NewGroupView(session: session)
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
        .frame(height: 46)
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

struct NewGroupView: View {
    let session: Session
    @Environment(\.nx) var p
    @Environment(\.dismiss) var dismiss

    @State var title = ""
    @State var query = ""
    @State var results: [APIUser] = []
    @State var selected: [APIUser] = []
    @State var isSearching = false
    @State var isCreating = false

    var body: some View {
        NavigationStack {
            ZStack {
                p.bg.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        TextField("Название группы", text: $title)
                            .textFieldStyle(.plain)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(p.text)
                            .padding(.horizontal, 14)
                            .frame(height: 50)
                            .background(p.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                        if !selected.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Участники: \(selected.count)")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(p.textSecondary)
                                ForEach(selected) { user in
                                    HStack(spacing: 10) {
                                        HStack(spacing: 3) {
                                            Text(user.displayName)
                                                .font(.system(size: 14))
                                                .foregroundStyle(p.text)
                                            if user.verified == true {
                                                NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 14))
                                            }
                                        }
                                        Text("@" + user.username)
                                            .font(.system(size: 12))
                                            .foregroundStyle(p.textSecondary)
                                        Spacer(minLength: 0)
                                        Button {
                                            selected.removeAll { $0.id == user.id }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(p.textTertiary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 12)
                                    .frame(height: 40)
                                    .background(p.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 14))
                                .foregroundStyle(p.textTertiary)
                            TextField("Добавить по @username", text: $query)
                                .textFieldStyle(.plain)
                                .font(.system(size: 15))
                                .foregroundStyle(p.text)
                                .autocorrectionDisabled(true)
                                .textInputAutocapitalization(.never)
                                .onSubmit { Task { await search() } }
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 46)
                        .background(p.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                        if isSearching {
                            ProgressView().tint(p.accent)
                        }

                        ForEach(results) { user in
                            Button {
                                if !selected.contains(where: { $0.id == user.id }) {
                                    selected.append(user)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    HStack(spacing: 3) {
                                        Text(user.displayName)
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(p.text)
                                        if user.verified == true {
                                            NXVerifiedBadge(size: NXVerifiedBadge.size(forText: 15))
                                        }
                                    }
                                    Text("@" + user.username)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(p.textSecondary)
                                    Spacer(minLength: 0)
                                    Image(systemName: selected.contains(where: { $0.id == user.id })
                                          ? "checkmark.circle.fill" : "plus.circle")
                                        .font(.system(size: 18))
                                        .foregroundStyle(p.accent)
                                }
                                .padding(12)
                                .background(p.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Новая группа")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Создать") { Task { await create() } }
                        .disabled(!canCreate)
                }
            }
        }
    }

    var canCreate: Bool {
        !isCreating
            && title.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
            && !selected.isEmpty
    }

    func search() async {
        isSearching = true
        results = await session.searchUsers(query)
        isSearching = false
    }

    func create() async {
        isCreating = true
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let chat = await session.createGroup(title: name, members: selected) {
            isCreating = false
            dismiss()
            await session.open(chat)
        } else {
            isCreating = false
        }
    }
}
