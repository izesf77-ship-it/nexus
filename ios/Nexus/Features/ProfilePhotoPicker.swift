import SwiftUI
import PhotosUI
import UIKit
import ImageIO

struct ProfilePhotoBatch {
    let items: [PhotosPickerItem]
    var count: Int { items.count }

    func photo(_ index: Int) async throws -> Data? {
        guard let raw = try await items[index].loadTransferable(type: Data.self) else { return nil }
        return await Task.detached { Self.jpeg(raw) }.value
    }

    nonisolated private static func jpeg(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1600]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.86)
    }
}

struct ProfilePhotoPicker: ViewModifier {
    @Binding var picking: Bool
    let limit: Int
    let onPick: (ProfilePhotoBatch) -> Void
    @State private var items: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $picking, selection: $items, maxSelectionCount: limit,
                          selectionBehavior: .ordered, matching: .images)
            .onChange(of: items) { _, batch in
                guard !batch.isEmpty else { return }
                items = []
                onPick(ProfilePhotoBatch(items: batch))
            }
    }
}
