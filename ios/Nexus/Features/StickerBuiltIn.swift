//
//  StickerBuiltIn.swift
//  NEXUS
//
//  Встроенный каталог стикеров. Тот же набор паков, названий и эмодзи
//  продублирован на Android (Sources/NexusAndroid/AndroidStickerStore.swift,
//  Android/app/src/main/kotlin/StickerBridge.kt): id, порядок паков и порядок
//  эмодзи обязаны совпадать. Меняя каталог, меняйте оба места.
//
//  Стикер — обычный PNG 512×512: эмодзи на цветной плитке. Прозрачности нет
//  намеренно. Существующий путь отправки (iOS: Session.sendSticker → URL →
//  MediaImport.sticker → MediaImport.square с opaque=true; Android:
//  Session.sendSticker(data:) → NXImageTools.squareJPEG → JPEG) всё равно
//  перекодирует картинку в непрозрачный квадратный JPEG и заливает альфу
//  чёрным. Непрозрачная плитка гарантирует, что превью в пикере и то, что
//  реально уходит собеседнику, выглядят одинаково.
//
//  Анимированных стикеров (Lottie/TGS/WebP-анимация) здесь нет и не
//  обещается: формат — статичный PNG/JPEG.
//

import Foundation
import UIKit

/// Рецепт встроенного стикера: эмодзи и цвет фона. По нему iOS и Android
/// независимо рисуют одинаковую плитку 512×512.
struct StickerRecipe: Equatable {
    let stickerID: String
    let emoji: String
    let backgroundHex: String
}

struct StickerBuiltInPack: Equatable {
    let id: String
    let title: String
    let backgroundHex: String
    let emojis: [String]

    var recipes: [StickerRecipe] {
        emojis.enumerated().map { index, emoji in
            StickerRecipe(stickerID: StickerCatalog.stickerID(packID: id, index: index),
                          emoji: emoji,
                          backgroundHex: backgroundHex)
        }
    }
}

enum StickerCatalog {
    /// Префикс всех встроенных стикеров. По нему StickerStore отличает
    /// встроенный PNG от пользовательского JPEG и не даёт удалить встроенное.
    static let builtInPrefix = "builtin-"
    static let stickerSide = 512
    static let emojiFontSize: CGFloat = 300
    /// Стабильная дата для встроенных стикеров: их id и порядок не меняются
    /// между запусками, значит и addedAt не должен «прыгать».
    static let builtInAddedAt = Date(timeIntervalSince1970: 0)

    /// Порядок паков и эмодзи совпадает с Android-каталогом. id стикера —
    /// "<packID>-NN" (например, builtin-emotions-01).
    static let builtInPacks: [StickerBuiltInPack] = [
        StickerBuiltInPack(id: "builtin-emotions", title: "Эмоции", backgroundHex: "FFE7A8",
                           emojis: ["😀", "😂", "😍", "😎", "🤔", "😴", "😭", "🤩"]),
        StickerBuiltInPack(id: "builtin-reactions", title: "Реакции", backgroundHex: "FFD7E2",
                           emojis: ["👍", "❤️", "🔥", "🎉", "👏", "💯", "🙏", "✨"]),
        StickerBuiltInPack(id: "builtin-animals", title: "Животные", backgroundHex: "CFEFDA",
                           emojis: ["🐱", "🐶", "🐼", "🦊", "🐸", "🐝", "🦄", "🐙"]),
        StickerBuiltInPack(id: "builtin-food", title: "Еда", backgroundHex: "FFDCC2",
                           emojis: ["🍕", "🍔", "🍟", "🍩", "☕️", "🍓", "🍿", "🥑"]),
    ]

    static func isBuiltIn(_ stickerID: String) -> Bool {
        stickerID.hasPrefix(builtInPrefix)
    }

    static func stickerID(packID: String, index: Int) -> String {
        "\(packID)-\(String(format: "%02d", index + 1))"
    }

    static func recipe(forStickerID id: String) -> StickerRecipe? {
        for pack in builtInPacks {
            if let recipe = pack.recipes.first(where: { $0.stickerID == id }) {
                return recipe
            }
        }
        return nil
    }

    static func builtInSticker(id: String) -> Sticker? {
        guard let recipe = recipe(forStickerID: id) else { return nil }
        return Sticker(id: recipe.stickerID, addedAt: builtInAddedAt)
    }
}

/// Рисует встроенный стикер: однотонный фон во весь квадрат и эмодзи по
/// центру. Формат непрозрачный (`format.opaque = true`), фон залит целиком,
/// поэтому даже если PNG хранит альфа-канал, он полностью непрозрачен и
/// перекодирование в JPEG ничего не заливает.
enum StickerBuiltInRenderer {
    static func pngData(for recipe: StickerRecipe, side: Int = StickerCatalog.stickerSide) -> Data? {
        guard side > 0 else { return nil }
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            let hex = UInt32(recipe.backgroundHex, radix: 16) ?? 0xF2F2F2
            UIColor(hex: hex).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            draw(emoji: recipe.emoji, in: size)
        }
        return image.pngData()
    }

    private static func draw(emoji: String, in size: CGSize) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: StickerCatalog.emojiFontSize),
            .paragraphStyle: paragraph,
        ]
        let string = emoji as NSString
        let textSize = string.size(withAttributes: attributes)
        // Центрируем прямоугольник строки, а не baseline: у эмодзи большие
        // вертикальные метрики шрифта, и центрирование по baseline уводит глиф.
        let rect = CGRect(x: 0,
                          y: (size.height - textSize.height) / 2,
                          width: size.width,
                          height: textSize.height)
        string.draw(in: rect, withAttributes: attributes)
    }
}
