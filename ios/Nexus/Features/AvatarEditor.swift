//
//  AvatarEditor.swift
//  NEXUS
//
//  Квадратный кроп для фото профиля. Круг — только маска предпросмотра:
//  сервер хранит квадрат, а круг рисует каждый экран. Так одно и то же фото
//  выглядит одинаково в списке чатов, в шапке и в ленте.
//

import SwiftUI
import UIKit

struct AvatarCropView: View {
    let image: UIImage
    let onDone: (Data) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var zoom: CGFloat = 1
    @State private var lastZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private var side: CGFloat { min(UIScreen.main.bounds.width - 48, 340) }

    /// Размер картинки после scaledToFill и текущего зума — по нему считается
    /// предел перетаскивания, чтобы под кругом не появлялось пустое место.
    private var drawnSize: CGSize {
        guard image.size.width > 0, image.size.height > 0 else { return .zero }
        let base = max(side / image.size.width, side / image.size.height)
        return CGSize(width: image.size.width * base * zoom,
                      height: image.size.height * base * zoom)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 20) {
                    ZStack {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: side, height: side)
                            .scaleEffect(zoom)
                            .offset(offset)
                    }
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                    .overlay { Circle().stroke(.white.opacity(0.35), lineWidth: 1) }
                    .contentShape(Circle())
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                zoom = min(4, max(1, lastZoom * value))
                            }
                            .onEnded { _ in
                                lastZoom = zoom
                                offset = clamped(offset)
                                lastOffset = offset
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { value in
                                offset = clamped(CGSize(width: lastOffset.width + value.translation.width,
                                                        height: lastOffset.height + value.translation.height))
                            }
                            .onEnded { _ in lastOffset = offset }
                    )

                    Text("Перетащите и увеличьте, чтобы выбрать кадр")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.55))

                    Button {
                        withAnimation(NXMotion.smooth) {
                            zoom = 1
                            lastZoom = 1
                            offset = .zero
                            lastOffset = .zero
                        }
                    } label: {
                        Label("Сбросить", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .opacity(zoom > 1 || offset != .zero ? 1 : 0)

                    Spacer(minLength: 10)
                }
                .padding(.top, 24)
            }
            .navigationTitle("Фото профиля")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(.white.opacity(0.75))
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        if let data = render() {
                            onDone(data)
                        }
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(NXColor.accent)
                }
            }
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }

    private func clamped(_ value: CGSize) -> CGSize {
        let size = drawnSize
        let maxX = max(0, (size.width - side) / 2)
        let maxY = max(0, (size.height - side) / 2)
        return CGSize(width: min(max(value.width, -maxX), maxX),
                      height: min(max(value.height, -maxY), maxY))
    }

    /// 512×512 достаточно для retina-аватара 96 pt и вчетверо меньше лимита
    /// сервера. JPEG, а не PNG: у фото нет прозрачности, а разница в размере
    /// на мобильной сети заметна.
    private func render() -> Data? {
        let target: CGFloat = 512
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let base = max(target / image.size.width, target / image.size.height)
        let scale = base * zoom
        let drawWidth = image.size.width * scale
        let drawHeight = image.size.height * scale
        let ratio = target / side
        let origin = CGPoint(x: (target - drawWidth) / 2 + offset.width * ratio,
                             y: (target - drawHeight) / 2 + offset.height * ratio)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: target, height: target), format: format)
        let output = renderer.image { context in
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.fill(CGRect(x: 0, y: 0, width: target, height: target))
            image.draw(in: CGRect(x: origin.x, y: origin.y, width: drawWidth, height: drawHeight))
        }
        return output.jpegData(compressionQuality: 0.86)
    }
}
