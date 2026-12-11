import SwiftUI

/// Создание публичного или приватного канала NEXUS FEED.
struct FeedChannelCreateSheet: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    @State private var handle = ""
    @State private var title = ""
    @State private var about = ""
    @State private var isPrivate = false
    @State private var isWorking = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Канал") {
                    TextField("Название", text: $title)
                    TextField("username", text: $handle)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Описание", text: $about, axis: .vertical)
                        .lineLimit(2...5)
                }
                Section {
                    Toggle("Приватный канал", isOn: $isPrivate)
                    Text(isPrivate
                         ? "Публикации видят только подписчики; в поиске канал не показывается."
                         : "Канал виден в поиске и ленте, подписаться может любой.")
                        .font(.footnote)
                        .foregroundStyle(NXColor.textSecondary)
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section {
                    Button {
                        Task { await create() }
                    } label: {
                        HStack {
                            Spacer()
                            if isWorking { ProgressView() }
                            Text(isWorking ? "Создаём…" : "Создать канал")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(!canCreate || isWorking)
                }
            }
            .navigationTitle("Новый канал")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
            }
        }
    }

    private var canCreate: Bool {
        let h = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        return h.count >= 3 && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func create() async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            _ = try await session.api.feedCreateChannel(
                handle: handle.trimmingCharacters(in: .whitespacesAndNewlines),
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                description: about.trimmingCharacters(in: .whitespacesAndNewlines),
                isPrivate: isPrivate)
            Haptics.success()
            dismiss()
        } catch {
            self.error = error.localizedDescription
            Haptics.error()
        }
    }
}
