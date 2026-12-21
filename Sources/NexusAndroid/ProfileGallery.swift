import Foundation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#else
import UIKit
#endif

/// Shared with the iOS app via XcodeGen. Index zero is always the account avatar.
struct ProfileGallery: View {
    let api: APIClient
    let user: APIUser
    let accent: Color
    var size: CGFloat = 92
    var update: ((APIUser) -> Void)? = nil

    // Skip inspects dynamic properties even inside inactive compilation branches.
    // Keep platform-specific environment wrappers out of this shared view.
    @AppStorage("nexus.animations") private var androidAnimations = true

    private var galleryAnimation: Animation? {
        #if canImport(NexusCore)
        return androidAnimations ? .easeInOut(duration: 0.24) : nil
        #else
        return UIAccessibility.isReduceMotionEnabled ? nil : NXMotion.enabled(.easeInOut(duration: 0.24))
        #endif
    }

    @State private var ids: [String] = []
    @State private var selected = 0
    @State private var expanded = false
    @State private var fullscreen = false
    @State private var loaded = false
    @State private var busy = false
    @State private var notice: String?
    @State private var removing: String?
    @State private var confirmRemoval = false
    @State private var progress = ""
    @State private var revision = UUID()
    #if !canImport(NexusCore)
    @State private var picking = false
    #endif

    private var name: String { user.displayName.isEmpty ? user.username : user.displayName }
    private var current: String? { ids.indices.contains(selected) ? ids[selected] : nil }
    private var remaining: Int { max(0, 20 - ids.count) }
    private var photoURL: String? { loaded ? ids.first.map { "/v1/feed/media/" + $0 } : user.avatarURL }

    var body: some View {
        VStack(spacing: 10) {
            if expanded && !ids.isEmpty {
                ZStack {
                    pages(full: false)
                    LinearGradient(colors: [.black.opacity(0.26), .clear, .clear, .black.opacity(0.75)],
                                   startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                    VStack(alignment: .leading, spacing: 10) {
                        segments
                        HStack {
                            capsule("Свернуть") { expanded = false }
                            Spacer()
                            if canAdd { cameraButton }
                            capsule("\(selected + 1) / \(ids.count)") { fullscreen = true }
                        }
                        Spacer()
                        identity
                    }.padding(14)
                }
                .aspectRatio(0.92, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .simultaneousGesture(verticalSwipe)
                .transition(.opacity)
            } else {
                VStack(spacing: 6) {
                    ZStack(alignment: .bottomTrailing) {
                        Group {
                            #if canImport(NexusCore)
                            NXAvatar(name: name, size: size, url: photoURL)
                            #else
                            AvatarView(name: name, size: size, url: photoURL)
                            #endif
                        }
                        .overlay { Circle().stroke(Color.white.opacity(0.86), lineWidth: 3) }
                        .shadow(color: accent.opacity(0.18), radius: 12, y: 5)
                        .onTapGesture {
                            if !ids.isEmpty { expanded = true }
                            else if canAdd { pick() }
                            else if !loaded { Task { await reload() } }
                        }
                        .accessibilityLabel("Фотографии профиля")
                        if canAdd { cameraButton.offset(x: 8, y: 8) }
                    }
                    .frame(width: size, height: size)
                    if ids.count > 1 {
                        Text("\(ids.count) фото  ⌄").font(.caption).foregroundStyle(accent)
                    }
                }
                .frame(maxWidth: .infinity)
                #if !canImport(NexusCore)
                .contentShape(Rectangle())
                #endif
                .simultaneousGesture(verticalSwipe)
            }
            if expanded && update != nil && loaded { controls }
            if busy {
                HStack { ProgressView(); Text(progress).font(.caption) }
            }
            if let notice {
                Text(notice).font(.caption).multilineTextAlignment(.center)
                if !busy { Button("Повторить загрузку списка") { Task { await reload() } }.foregroundStyle(accent) }
            }
        }
        .animation(galleryAnimation, value: expanded)
        .task(id: user.id) { await reload() }
        .onChange(of: user.avatarURL) { _, _ in
            if !busy { Task { await reload() } }
        }
        .fullScreenCover(isPresented: $fullscreen) { viewer }
        .alert("Удалить фотографию?", isPresented: $confirmRemoval) {
            Button("Удалить", role: .destructive) {
                if let removing { Task { await change(removing, delete: true) } }
            }
            Button("Отмена", role: .cancel) { removing = nil }
        } message: {
            Text("Фото исчезнет из профиля на всех устройствах.")
        }
        #if !canImport(NexusCore)
        .modifier(ProfilePhotoPicker(picking: $picking, limit: max(1, remaining)) { batch in
            Task { await upload(count: batch.count) { i in try await batch.photo(i) } }
        })
        #endif
    }

    private var verticalSwipe: some Gesture {
        DragGesture(minimumDistance: 18).onEnded { value in
            let dy = value.translation.height
            guard abs(dy) > abs(value.translation.width) * 1.4, abs(dy) > 42 else { return }
            if fullscreen {
                if dy > 0 { fullscreen = false }
            } else if !ids.isEmpty { expanded = dy > 0 }
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(name).font(.title2.bold()).lineLimit(1)
                if user.verified == true { NXVerifiedBadge(size: 18) }
            }
            Text("@" + user.username).font(.subheadline)
        }.foregroundStyle(.white).allowsHitTesting(false)
    }

    private var viewer: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            pages(full: true)
            VStack {
                HStack {
                    capsule("Закрыть") { fullscreen = false }
                    Spacer()
                    Text("\(selected + 1) из \(ids.count)").foregroundStyle(.white)
                }
                Spacer()
                segments
            }.padding(18)
        }.simultaneousGesture(verticalSwipe)
    }

    private var segments: some View {
        HStack(spacing: 3) {
            ForEach(Array(ids.indices), id: \.self) { i in
                Capsule().fill(Color.white.opacity(selected == i ? 1 : 0.36))
                    .frame(maxWidth: .infinity).frame(height: 3)
            }
        }.allowsHitTesting(false)
    }

    private func capsule(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline).foregroundStyle(.white)
                .padding(.horizontal, 13).padding(.vertical, 9)
                .background(Color.black.opacity(0.38), in: Capsule())
        }.buttonStyle(.plain)
    }

    private func pages(full: Bool) -> some View {
        TabView(selection: $selected) {
            ForEach(Array(ids.enumerated()), id: \.element) { pair in
                GeometryReader { geo in
                    ZStack {
                        Color.black
                        AsyncImage(url: FeedMediaURL.url("/v1/feed/media/" + pair.element)) { phase in
                            if let image = phase.image {
                                image.resizable().aspectRatio(contentMode: full ? .fit : .fill)
                                    .frame(width: geo.size.width, height: geo.size.height).clipped()
                            } else if phase.error != nil {
                                Text("Не удалось загрузить фото").foregroundStyle(.white)
                            } else { ProgressView().tint(.white) }
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    #if !canImport(NexusCore)
                    .contentShape(Rectangle())
                    #endif
                    .onTapGesture { if !full { fullscreen = true } }
                }.tag(pair.offset)
            }
        }.tabViewStyle(.page(indexDisplayMode: .never))
    }

    private var canAdd: Bool { update != nil && loaded && remaining > 0 }

    private var cameraButton: some View {
        Button(action: pick) {
            Image(systemName: "camera")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 29, height: 29)
                .background(accent, in: Circle())
                .padding(2)
                .background(Color.white, in: Circle())
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel("Добавить фото. Загружено \(ids.count) из 20")
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if expanded, let id = current {
                HStack {
                    if selected == 0 { Text("Главное фото").font(.subheadline) }
                    else {
                        Button("Сделать главным") { Task { await change(id, delete: false) } }
                            .foregroundStyle(accent)
                    }
                    Spacer()
                    Button("Удалить") { removing = id; confirmRemoval = true }.foregroundStyle(Color.red)
                }.font(.subheadline).padding(.horizontal, 6).frame(minHeight: 40)
            }
        }.disabled(busy)
    }

    private func pick() {
        guard !busy, remaining > 0, update != nil else { return }
        notice = nil
        #if canImport(NexusCore)
        AndroidPhotoPicker.pickFeedImages(maximum: remaining, profile: true) { data, failure in
            if let failure { notice = failure; return }
            guard !data.isEmpty else { return }
            Task { await upload(count: data.count) { data[$0] } }
        }
        #else
        picking = true
        #endif
    }



    @MainActor private func reload() async {
        let request = UUID()
        revision = request
        do {
            let photos = try await api.profilePhotos(userID: user.id)
            guard request == revision else { return }
            let previous = current
            ids = photos
            selected = previous.flatMap { photos.firstIndex(of: $0) } ?? 0
            loaded = true
            notice = nil
            if photos.isEmpty { expanded = false; fullscreen = false }
        } catch {
            guard request == revision, !Task.isCancelled else { return }
            if !loaded, let path = user.avatarURL, let id = path.split(separator: "/").last {
                ids = [String(id)]
            }
            if update != nil { notice = "Не удалось получить список фотографий." }
        }
    }

    @MainActor private func upload(count: Int, data: (Int) async throws -> Data?) async {
        guard let update, !busy, count > 0, count <= remaining else { return }
        busy = true
        defer { busy = false }
        var completed = 0
        do {
            for i in (0..<count).reversed() {
                progress = "Добавляем фото \(completed + 1) из \(count)"
                guard let jpeg = try await data(i) else { throw URLError(.cannotDecodeContentData) }
                try Task.checkCancellation()
                let result = try await api.uploadAvatar(data: jpeg, galleryOwner: user.id)
                guard result.id == user.id else { return }
                update(result)
                completed += 1
            }
            await reload()
            selected = 0
            expanded = !ids.isEmpty
        } catch {
            await reload()
            notice = "Добавлено \(completed) из \(count). " + error.localizedDescription
        }
    }

    @MainActor private func change(_ id: String, delete: Bool) async {
        guard let update, !busy, ids.contains(id) else { return }
        busy = true
        progress = delete ? "Удаляем фото…" : "Обновляем профиль…"
        defer { busy = false }
        do {
            let updated = try await api.changeProfilePhoto(id: id, delete: delete)
            guard updated.id == user.id else { return }
            update(updated)
            await reload()
            selected = 0
        } catch {
            await reload()
            notice = error.localizedDescription
        }
    }
}
