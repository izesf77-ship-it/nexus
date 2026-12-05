//
//  ChatBackdrop.swift
//  NEXUS
//
//  Оформление переписки: процедурные фоны, узоры и собственные фотографии.
//  Всё хранится на устройстве. Фотография фона никогда не отправляется
//  собеседнику — это личное оформление, а не вложение.
//

import SwiftUI
import UIKit

// MARK: - Пресеты

enum NXPattern: String, Codable {
    case none, waves, grid, dots, lines, contours
}

struct NXChatBackgroundPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let light: [UInt32]
    let dark: [UInt32]
    let pattern: NXPattern
    let isDark: Bool

    static let all: [NXChatBackgroundPreset] = [
        .init(id: "nexus", title: "NEXUS", light: [0xF3F4FB, 0xE8EBFA, 0xF7F1FB],
              dark: [0x0B0E14, 0x121724, 0x0D1018], pattern: .contours, isDark: false),
        .init(id: "rose", title: "Роза", light: [0xFDF1F4, 0xFBE4EC, 0xF7EDF7],
              dark: [0x170E12, 0x1F1119, 0x150D11], pattern: .none, isDark: false),
        .init(id: "sky", title: "Небо", light: [0xEEF6FF, 0xE3F0FF, 0xF0F8FF],
              dark: [0x0A1118, 0x0D1822, 0x0A1016], pattern: .none, isDark: false),
        .init(id: "lavender", title: "Лаванда", light: [0xF4F1FE, 0xEBE5FD, 0xF7F2FF],
              dark: [0x110E19, 0x171224, 0x0F0C16], pattern: .none, isDark: false),
        .init(id: "sunset", title: "Закат", light: [0xFFF3EC, 0xFDE8E0, 0xFBEFF3],
              dark: [0x180F0C, 0x22130F, 0x160D0B], pattern: .none, isDark: false),
        .init(id: "mint", title: "Мята", light: [0xEFFAF4, 0xE2F5EC, 0xF0FBF7],
              dark: [0x091310, 0x0C1A15, 0x08110E], pattern: .none, isDark: false),
        .init(id: "waves", title: "Волны", light: [0xEFF3FB, 0xE4EBF9, 0xF3F6FC],
              dark: [0x0A0E16, 0x0E1522, 0x090C13], pattern: .waves, isDark: false),
        .init(id: "grid", title: "Сетка", light: [0xF4F5F9, 0xEBEDF5, 0xF6F7FB],
              dark: [0x0B0D12, 0x10131B, 0x0A0C11], pattern: .grid, isDark: false),
        .init(id: "snow", title: "Снег", light: [0xF6F8FC, 0xEDF2FA, 0xF8FAFD],
              dark: [0x0B0F16, 0x101722, 0x090D13], pattern: .dots, isDark: false),
        .init(id: "lines", title: "Линии", light: [0xF2F4FA, 0xE9EDF7, 0xF5F7FC],
              dark: [0x0A0C12, 0x0F131C, 0x080A0F], pattern: .lines, isDark: false),
        .init(id: "granite", title: "Гранит", light: [0xE9EBF1, 0xDFE3EC, 0xEEF0F5],
              dark: [0x0C0E13, 0x14171F, 0x090B10], pattern: .contours, isDark: true),
        .init(id: "midnight", title: "Полночь", light: [0xE8ECF6, 0xDCE3F2, 0xEDF1F9],
              dark: [0x070A12, 0x0C1220, 0x060810], pattern: .waves, isDark: true)
    ]

    static func preset(id: String) -> NXChatBackgroundPreset? {
        all.first { $0.id == id }
    }
}

// MARK: - Конфигурация

struct NXChatBackgroundConfig: Codable, Equatable {
    var presetID: String
    /// Имя файла в Application Support/NexusBackgrounds. nil — без фото.
    var customFile: String?
    var scale: Double
    var offsetX: Double
    var offsetY: Double
    var dim: Double

    static let `default` = NXChatBackgroundConfig(presetID: "nexus",
                                                  customFile: nil,
                                                  scale: 1,
                                                  offsetX: 0,
                                                  offsetY: 0,
                                                  dim: 0)

    var usesPhoto: Bool { customFile != nil }

    var preset: NXChatBackgroundPreset {
        NXChatBackgroundPreset.preset(id: presetID) ?? NXChatBackgroundPreset.all[0]
    }
}

// MARK: - Хранилище

@MainActor
final class ChatBackgroundStore: ObservableObject {
    static let shared = ChatBackgroundStore()

    @Published private(set) var revision = 0
    private let defaults = UserDefaults.standard
    private let directory: URL
    private var cache = NSCache<NSString, UIImage>()

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                              in: .userDomainMask)[0]
        directory = support.appendingPathComponent("NexusBackgrounds", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func config(for chatID: String) -> NXChatBackgroundConfig {
        guard let data = defaults.data(forKey: "chatbg." + chatID),
              let decoded = try? JSONDecoder().decode(NXChatBackgroundConfig.self, from: data)
        else {
            var base = NXChatBackgroundConfig.default
            base.presetID = NXSettings.defaultChatBackground
            return base
        }
        return decoded
    }

    func set(_ config: NXChatBackgroundConfig, for chatID: String) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        defaults.set(data, forKey: "chatbg." + chatID)
        revision += 1
    }

    func reset(for chatID: String) {
        let current = config(for: chatID)
        if let file = current.customFile {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
        defaults.removeObject(forKey: "chatbg." + chatID)
        revision += 1
    }

    func image(for config: NXChatBackgroundConfig) -> UIImage? {
        guard let file = config.customFile else { return nil }
        if let cached = cache.object(forKey: file as NSString) { return cached }
        guard let image = UIImage(contentsOfFile: directory.appendingPathComponent(file).path) else {
            return nil
        }
        cache.setObject(image, forKey: file as NSString)
        return image
    }

    /// Сохраняет выбранное фото в библиотеку, уменьшая его до разумного
    /// размера: фон не должен занимать десятки мегабайт в Application
    /// Support. Имя уникально, поэтому одно фото может использоваться
    /// несколькими чатами и не перезаписывается при замене.
    @discardableResult
    func savePhoto(_ data: Data) -> String? {
        guard let image = UIImage(data: data) else { return nil }
        let maxSide: CGFloat = 1800
        let ratio = min(1, maxSide / max(image.size.width, image.size.height))
        let target = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let renderer = UIGraphicsImageRenderer(size: target)
        let scaled = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        guard let jpeg = scaled.jpegData(compressionQuality: 0.86) else { return nil }

        let name = "bg-\(UUID().uuidString).jpg"
        let url = directory.appendingPathComponent(name)
        do {
            try jpeg.write(to: url, options: .atomic)
        } catch {
            NexusLog.error("background write: \(error.localizedDescription)")
            return nil
        }
        cache.setObject(scaled, forKey: name as NSString)
        revision += 1
        return name
    }

    /// Имена всех сохранённых пользовательских фонов, новые сверху.
    func listPhotos() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "jpg" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            .map(\.lastPathComponent)
    }

    func image(named name: String) -> UIImage? {
        if let cached = cache.object(forKey: name as NSString) { return cached }
        guard let image = UIImage(contentsOfFile: directory.appendingPathComponent(name).path) else {
            return nil
        }
        cache.setObject(image, forKey: name as NSString)
        return image
    }

    /// Удаляет файл и снимает его со всех чатов, где он был выбран: иначе
    /// после удаления из библиотеки чат остался бы с пустым фоном.
    func deletePhoto(named name: String) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        cache.removeObject(forKey: name as NSString)

        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("chatbg.") {
            guard let data = defaults.data(forKey: key),
                  var config = try? JSONDecoder().decode(NXChatBackgroundConfig.self, from: data),
                  config.customFile == name else { continue }
            config.customFile = nil
            if let encoded = try? JSONEncoder().encode(config) {
                defaults.set(encoded, forKey: key)
            }
        }
        revision += 1
    }

    func storageBytes() -> Int {
        (try? FileManager.default.contentsOfDirectory(at: directory,
                                                      includingPropertiesForKeys: [.fileSizeKey]))?
            .compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
            .reduce(0, +) ?? 0
    }

    func clearAllPhotos() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cache.removeAllObjects()
        revision += 1
    }
}

// MARK: - Отрисовка

struct NXChatBackdrop: View {
    let config: NXChatBackgroundConfig
    var photo: UIImage?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            ZStack {
                let preset = config.preset
                LinearGradient(
                    colors: colors(for: preset),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                NXPatternView(pattern: preset.pattern,
                              tint: patternTint(for: preset),
                              size: geo.size)
                    .opacity(preset.isDark ? 0.5 : 0.65)

                if let photo {
                    Image(uiImage: photo)
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(CGFloat(config.scale))
                        .offset(x: CGFloat(config.offsetX) * geo.size.width,
                                y: CGFloat(config.offsetY) * geo.size.height)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }

                if config.dim > 0.001 {
                    Color.black.opacity(config.dim)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }

    private func colors(for preset: NXChatBackgroundPreset) -> [Color] {
        // Цвета пресета заданы для светлой темы; в тёмной берём тёмный набор.
        (colorScheme == .dark ? preset.dark : preset.light).map { Color(hex: $0) }
    }

    private func patternTint(for preset: NXChatBackgroundPreset) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.16)
            : Color(hex: 0x4F46E5).opacity(0.10)
    }
}

struct NXPatternView: View {
    let pattern: NXPattern
    let tint: Color
    let size: CGSize

    var body: some View {
        Canvas { context, canvas in
            switch pattern {
            case .none:
                break

            case .waves:
                for i in 0..<5 {
                    var path = Path()
                    let y = canvas.height * (0.18 + Double(i) * 0.17)
                    path.move(to: CGPoint(x: -20, y: y))
                    var x: CGFloat = -20
                    while x < canvas.width + 20 {
                        let next = x + 80
                        path.addQuadCurve(to: CGPoint(x: next, y: y),
                                          control: CGPoint(x: x + 40, y: y + (i % 2 == 0 ? 26 : -26)))
                        x = next
                    }
                    context.stroke(path, with: .color(tint), lineWidth: 1.2)
                }

            case .grid:
                let step: CGFloat = 34
                var path = Path()
                var x: CGFloat = 0
                while x < canvas.width { path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: canvas.height)); x += step }
                var y: CGFloat = 0
                while y < canvas.height { path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: canvas.width, y: y)); y += step }
                context.stroke(path, with: .color(tint), lineWidth: 0.8)

            case .dots:
                for row in 0..<14 {
                    for col in 0..<9 {
                        let x = CGFloat(col) * canvas.width / 8 + (row % 2 == 0 ? 0 : 12)
                        let y = CGFloat(row) * canvas.height / 13
                        let rect = CGRect(x: x, y: y, width: 2.6, height: 2.6)
                        context.fill(Path(ellipseIn: rect), with: .color(tint))
                    }
                }

            case .lines:
                var path = Path()
                var x: CGFloat = -canvas.height
                while x < canvas.width {
                    path.move(to: CGPoint(x: x, y: canvas.height))
                    path.addLine(to: CGPoint(x: x + canvas.height, y: 0))
                    x += 26
                }
                context.stroke(path, with: .color(tint), lineWidth: 0.9)

            case .contours:
                for i in 0..<7 {
                    var path = Path()
                    let inset = CGFloat(i) * 26
                    let rect = CGRect(x: -canvas.width * 0.15 + inset,
                                      y: -canvas.height * 0.1 + inset,
                                      width: canvas.width * 1.3 - inset * 2,
                                      height: canvas.height * 1.2 - inset * 2)
                    path.addEllipse(in: rect)
                    context.stroke(path, with: .color(tint.opacity(0.7)), lineWidth: 1)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Превью

struct NXChatBackgroundPreview: View {
    let config: NXChatBackgroundConfig
    var photo: UIImage?
    var height: CGFloat = 190

    var body: some View {
        ZStack {
            NXChatBackdrop(config: config, photo: photo)
            VStack(spacing: 6) {
                HStack {
                    Text("Привет! Как дела?")
                        .font(.system(size: 13))
                        .foregroundStyle(NXColor.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(NXColor.bubbleIn, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Spacer(minLength: 40)
                }
                HStack {
                    Spacer(minLength: 40)
                    Text("Всё хорошо, шифруемся")
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(NXColor.accentGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(14)
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                .stroke(NXColor.separator, lineWidth: 1)
        }
    }
}
