//
//  PhotoViewer.swift
//  NexusAndroid
//
//  Просмотр фото на весь экран. Миниатюра уже в памяти, поэтому полноэкранный
//  режим открывается сразу с неё, а оригинал подменяет картинку, когда
//  скачается: ожидание файла не должно выглядеть как пустой экран.
//

import Foundation
import SwiftUI
import NexusCore

struct NXPhotoViewer: View {
    let session: Session
    let media: NXMedia
    var onClose: () -> Void

    @State var data: Data?
    @State var full = false
    @State var failed = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let image = data.flatMap(NXImageTools.image) {
                image
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onTapGesture { onClose() }
            } else if failed {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 26))
                        .foregroundStyle(.white.opacity(0.8))
                    Text("Фото не загрузилось")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.8))
                }
            } else {
                ProgressView().tint(.white)
            }

            VStack {
                HStack {
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.white.opacity(0.16), in: Circle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    if full {
                        Button {
                            AndroidBridge.openFile(AndroidMediaStore.shared
                                                    .cachedFile(for: media)?.path ?? "", mime: media.mime)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Открыть в другом приложении")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                Spacer()
                if !media.name.isEmpty {
                    Text(media.name)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.bottom, 18)
                }
            }
        }
        .task(id: media.mediaId) { await load() }
    }

    private func load() async {
        if let thumb = media.thumbnail {
            data = thumb
        }
        if let cached = AndroidMediaStore.shared.cachedFile(for: media),
           let bytes = try? Data(contentsOf: cached) {
            data = bytes
            full = true
            return
        }
        guard let url = try? await session.mediaFile(for: media),
              let bytes = try? Data(contentsOf: url) else {
            if data == nil { failed = true }
            return
        }
        data = bytes
        full = true
    }
}
