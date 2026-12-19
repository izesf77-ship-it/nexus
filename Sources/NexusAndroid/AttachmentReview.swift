import Foundation
import SwiftUI
#if canImport(NexusCore)
import NexusCore
#else
import UIKit
import ImageIO
#endif

/// Only private copies made by the picker belong here. Once claimed, an item
/// belongs to the outbox (including while the user is retrying a failed send).
final class NXAttachmentBatch {
    let drafts: [NXMediaDraft]
    private var transferred = Set<Int>()
    init(_ drafts: [NXMediaDraft]) { self.drafts = drafts }

    func take(_ indices: [Int]) -> [NXMediaDraft] {
        guard transferred.isEmpty else { return [] }
        return indices.compactMap { i in
            guard drafts.indices.contains(i), transferred.insert(i).inserted else { return nil }
            return drafts[i]
        }
    }

    deinit {
        for (i, item) in drafts.enumerated() where !transferred.contains(i) {
            try? FileManager.default.removeItem(at: item.localURL)
        }
    }
}

struct NXReviewPage: View {
    let item: NXMediaDraft
    @State private var preview: Image?

    var body: some View {
        ZStack {
            if let preview {
                preview.resizable().scaledToFit()
            } else if let bytes = item.thumbnail, let image = UIImage(data: bytes) {
                Image(uiImage: image).resizable().scaledToFit()
            } else if item.kind == .photo {
                ProgressView().tint(Color.white)
            }
            if item.kind != .photo {
                VStack(spacing: 10) {
                    Image(systemName: item.kind == .video ? "video" : "doc")
                        .font(.system(size: 32))
                    Text(item.name).font(.headline).multilineTextAlignment(.center).lineLimit(3)
                    Text(String(max(1, (item.size + 1023) / 1024)) + " КБ").font(.caption)
                }.padding(18).background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: item.localURL.path) {
            guard item.kind == .photo else { return }
            let url = item.localURL
            #if canImport(NexusCore)
            let data = await Task.detached(priority: .userInitiated) {
                guard let original = try? Data(contentsOf: url) else { return Data() }
                return NXImageTools.fullJPEG(from: original, maxDimension: 1600) ?? original
            }.value
            if !Task.isCancelled { preview = NXImageTools.image(from: data) }
            #else
            let picture = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1800
                ]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else { return nil }
                return UIImage(cgImage: cg)
            }.value
            if !Task.isCancelled, let picture { preview = Image(uiImage: picture) }
            #endif
        }
        .onDisappear { preview = nil }
    }
}

/// Shared full-screen confirmation. Keep the chat's text draft untouched until send.
struct NXAttachmentReview: View {
    let batch: NXAttachmentBatch
    let recipient: String
    let initialCaption: String
    let accent: Color
    let cancel: () -> Void
    let send: ([Int], String) -> Void
    @State private var page = 0
    @State private var order: [Int] = []
    @State private var caption = ""
    @State private var ready = false
    @State private var submitted = false
    @FocusState private var focused: Bool
    private var items: [NXMediaDraft] { batch.drafts }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 8) {
                header
                TabView(selection: $page) {
                    ForEach(0..<items.count, id: \.self) { i in
                        NXReviewPage(item: items[i]).tag(i)
                            .onTapGesture { focused = false }
                    }
                }.tabViewStyle(.page(indexDisplayMode: .never))
                if items.count > 1 {
                    thumbnails
                    Text(order.count > 1 ? "Подпись будет у первого вложения" : "Выбрано: " + String(order.count))
                        .font(.caption).foregroundStyle(Color.white.opacity(0.8))
                }
                HStack(alignment: .bottom, spacing: 10) {
                    TextField("Добавить подпись…", text: $caption, axis: .vertical)
                        .textFieldStyle(.plain).focused($focused)
                        .lineLimit(4)
                        .padding(.horizontal, 14)
                        #if !canImport(NexusCore)
                        .padding(.vertical, 11)
                        #endif
                        .frame(minHeight: 48)
                        .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 24))
                    Button {
                        guard !order.isEmpty, !submitted else { return }
                        submitted = true
                        focused = false
                        send(order, caption.trimmingCharacters(in: .whitespacesAndNewlines))
                    } label: {
                        Image(systemName: "arrow.up").font(.system(size: 22, weight: .semibold))
                            .frame(width: 50, height: 50)
                            .background(order.isEmpty ? Color.gray : accent, in: Circle())
                    }.disabled(order.isEmpty || submitted).accessibilityLabel("Отправить")
                }.padding(.horizontal, 14).padding(.bottom, 10)
            }
        }.foregroundStyle(Color.white).buttonStyle(.plain)
        .preferredColorScheme(.dark)
        .onAppear {
            guard !ready else { return }
            order = Array(items.indices)
            caption = initialCaption
            ready = true
        }
    }

    private var header: some View {
        HStack {
            Button(action: cancel) {
                Image(systemName: "xmark").frame(width: 44, height: 44)
                    .background(Color.white.opacity(0.14), in: Circle())
            }.accessibilityLabel("Отменить")
            Text(recipient).font(.headline).lineLimit(1)
            Spacer()
            if items.count > 1 {
                Text(String(page + 1) + " / " + String(items.count)).font(.caption)
                Button {
                    if let position = order.firstIndex(of: page) {
                        order.remove(at: position)
                    } else { order.append(page) }
                } label: {
                    badge(page).frame(width: 44, height: 44)
                }.accessibilityLabel(order.contains(page) ? "Снять выбор" : "Выбрать")
            }
        }.padding(.horizontal, 14).padding(.top, 6)
    }

    private func badge(_ index: Int) -> some View {
        let rank = order.firstIndex(of: index)
        return Text(rank.map { String($0 + 1) } ?? "").font(.caption)
            .frame(width: 25, height: 25)
            .background(rank == nil ? Color.black.opacity(0.5) : accent, in: Circle())
            .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
    }

    private var thumbnails: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(0..<items.count, id: \.self) { i in
                    Button { page = i } label: {
                        ZStack(alignment: .topTrailing) {
                            if let thumb = items[i].thumbnail, let image = UIImage(data: thumb) {
                                Image(uiImage: image).resizable().scaledToFill()
                                    .frame(width: 62, height: 62).clipped()
                            } else {
                                Image(systemName: "doc").frame(width: 62, height: 62)
                            }
                            badge(i).padding(3)
                        }.clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(i == page ? accent : Color.clear, lineWidth: 2))
                    }.accessibilityLabel(items[i].name)
                }
            }.padding(.horizontal, 14)
        }.frame(height: 66)
    }
}
