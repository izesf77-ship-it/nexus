//
//  ChatBackground.swift
//  NexusAndroid
//
//  Фон переписки. Пресеты общие с iOS (`NXChatBackgroundPreset` в
//  NexusCore), поэтому «Мята» на iPhone и на Android — один и тот же
//  градиент, а не два похожих.
//
//  Выбор хранится в файле приложения: на Android у Swift Foundation нет
//  UserDefaults, а терять настройку при перезапуске нельзя.
//

import Foundation
import SwiftUI
import NexusCore

final class NXBackgroundStore {
    static let shared = NXBackgroundStore()

    private var ids: [String: String] = [:]
    private let fileURL: URL?

    private init() {
        let root = (try? NexusPaths.appDirectory())
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let url = root.appendingPathComponent("chat-backgrounds.json")
        fileURL = url
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            ids = decoded
        }
    }

    func presetID(for chatID: String, fallback: String) -> String {
        ids[chatID] ?? fallback
    }

    func preset(for chatID: String, fallback: String) -> NXChatBackgroundPreset {
        NXChatBackgroundPreset.preset(id: presetID(for: chatID, fallback: fallback)) ?? NXChatBackgroundPreset.all[0]
    }

    func set(_ presetID: String?, for chatID: String) {
        ids[chatID] = presetID
        guard let fileURL, let data = try? JSONEncoder().encode(ids) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// Слой под сообщениями: три цвета пресета сверху вниз и, если он задан,
/// узор. Узор рисуется фигурами, а не картинкой: так он не тянет ресурсы и
/// одинаково выглядит на любой плотности экрана.
struct NXChatBackgroundView: View {
    let preset: NXChatBackgroundPreset
    var dark: Bool

    private var colors: [UInt32] { dark ? preset.dark : preset.light }

    var body: some View {
        ZStack {
            LinearGradient(colors: colors.map { Color(hex: $0) },
                           startPoint: .top, endPoint: .bottom)
            pattern
                .opacity(dark ? 0.5 : 0.35)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var pattern: some View {
        switch preset.pattern {
        case .none:
            EmptyView()
        case .dots:
            VStack(spacing: 26) {
                ForEach(0..<16, id: \.self) { row in
                    HStack(spacing: 26) {
                        ForEach(0..<8, id: \.self) { column in
                            Circle()
                                .fill(Color(hex: colors[1]))
                                .frame(width: 3, height: 3)
                                .opacity((row + column) % 2 == 0 ? 0.9 : 0.4)
                        }
                    }
                }
            }
        case .grid, .lines:
            VStack(spacing: 24) {
                ForEach(0..<18, id: \.self) { _ in
                    Rectangle()
                        .fill(Color(hex: colors[2]))
                        .frame(height: 0.7)
                }
            }
        case .waves, .contours:
            VStack(spacing: 18) {
                ForEach(0..<12, id: \.self) { index in
                    Capsule()
                        .fill(Color(hex: colors[2]))
                        .frame(height: 1.2)
                        .padding(.horizontal, CGFloat(index % 3) * 14)
                        .opacity(0.7)
                }
            }
        }
    }
}

/// Выбор фона: сетка пресетов с миниатюрой и галочкой на выбранном.
struct NXBackgroundPicker: View {
    let chatID: String
    var onClose: () -> Void

    @Environment(\.nx) var p
    @State var selected: String

    let fallback: String

    init(chatID: String, fallback: String, onClose: @escaping () -> Void) {
        self.fallback = fallback
        self.chatID = chatID
        self.onClose = onClose
        _selected = State(initialValue: NXBackgroundStore.shared.presetID(for: chatID, fallback: fallback))
    }

    /// Ряды по три: LazyVGrid в SkipUI есть не везде, а сетка из HStack
    /// ведёт себя одинаково на любой версии.
    private var rows: [[NXChatBackgroundPreset]] {
        let all = NXChatBackgroundPreset.all
        return stride(from: 0, to: all.count, by: 3).map {
            Array(all[$0..<min($0 + 3, all.count)])
        }
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Фон чата")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(p.text)
                    Spacer()
                    Button("Готово") { onClose() }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.accent)
                }

                Button("Использовать фон темы") {
                    NXBackgroundStore.shared.set(nil, for: chatID)
                    selected = fallback
                    onClose()
                }.foregroundStyle(p.accent)
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 12) {
                                ForEach(row) { preset in
                                    Button {
                                        selected = preset.id
                                        NXBackgroundStore.shared.set(preset.id, for: chatID)
                                    } label: {
                                        tile(preset)
                                    }
                                    .buttonStyle(.plain)
                                }
                                if row.count < 3 {
                                    ForEach(0..<(3 - row.count), id: \.self) { _ in
                                        Color.clear.frame(maxWidth: .infinity)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(18)
        }
    }

    private func tile(_ preset: NXChatBackgroundPreset) -> some View {
        VStack(spacing: 6) {
            ZStack {
                LinearGradient(colors: preset.light.map { Color(hex: $0) },
                               startPoint: .top, endPoint: .bottom)
                if selected == preset.id {
                    Circle().fill(p.accentSolid)
                        .frame(width: 22, height: 22)
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .frame(height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(selected == preset.id ? p.accent : p.hairline,
                            lineWidth: selected == preset.id ? 2 : 1)
            }
            Text(preset.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(p.textSecondary)
                .lineLimit(1)
        }
    }
}
