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

    private var tint: Color {
        dark ? Color.white.opacity(0.16) : Color(hex: 0x4F46E5).opacity(0.10)
    }

    var body: some View {
        LinearGradient(colors: colors.map { Color(hex: $0) },
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                GeometryReader { geo in
                    pattern(size: geo.size)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .opacity(preset.isDark ? 0.5 : 0.65)
                }.clipped().allowsHitTesting(false)
            }
            .ignoresSafeArea()
    }

    @ViewBuilder private func pattern(size: CGSize) -> some View {
        switch preset.pattern {
        case .none:
            EmptyView()
        case .dots:
            patternPath(size).fill(tint)
        case .waves:
            patternPath(size).stroke(tint, lineWidth: 1.2)
        case .lines:
            patternPath(size).stroke(tint, lineWidth: 0.9)
        case .grid:
            patternPath(size).stroke(tint, lineWidth: 0.8)
        case .contours:
            patternPath(size).stroke(tint.opacity(0.7), lineWidth: 1)
        }
    }

    // The paths follow iOS NXPatternView. Use a single path per wallpaper
    // so the pattern contributes no extra rows to the scrolling message list.
    private func patternPath(_ size: CGSize) -> Path {
        var path = Path()
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return path }
        switch preset.pattern {
        case .none: break
        case .dots:
            for row in 0..<14 {
                for col in 0..<9 {
                    let x = CGFloat(col) * size.width / 8 + (row % 2 == 0 ? 0 : 12)
                    let y = CGFloat(row) * size.height / 13
                    path.addEllipse(in: CGRect(x: x, y: y, width: 2.6, height: 2.6))
                }
            }
        case .grid:
            var x: CGFloat = 0
            while x < size.width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                x += 34
            }
            var y: CGFloat = 0
            while y < size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += 34
            }
        case .lines:
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 26
            }
        case .waves:
            for row in 0..<5 {
                let y = size.height * (0.18 + CGFloat(row) * 0.17)
                var x: CGFloat = -20
                path.move(to: CGPoint(x: x, y: y))
                while x < size.width + 20 {
                    path.addQuadCurve(to: CGPoint(x: x + 80, y: y),
                                      control: CGPoint(x: x + 40, y: y + (row % 2 == 0 ? 26 : -26)))
                    x += 80
                }
            }
        case .contours:
            for index in 0..<7 {
                let inset = CGFloat(index) * 26
                let rect = CGRect(x: -size.width * 0.15 + inset,
                                  y: -size.height * 0.1 + inset,
                                  width: size.width * 1.3 - inset * 2,
                                  height: size.height * 1.2 - inset * 2)
                if rect.size.width > 0 && rect.size.height > 0 { path.addEllipse(in: rect) }
            }
        }
        return path
    }
}

/// Выбор фона: сетка пресетов с миниатюрой и галочкой на выбранном.
struct NXBackgroundPicker: View {
    let session: Session
    let chatID: String
    var onClose: (AndroidChatStyle) -> Void
    @State private var draft: AndroidChatStyle
    @State private var loading = false
    @State private var problem: String?
    @State private var reset = false

    @Environment(\.nx) var p
    @Environment(\.dismiss) private var dismiss
    @State var selected: String

    let fallback: String

    init(session: Session, chatID: String, fallback: String, style: AndroidChatStyle,
         onClose: @escaping (AndroidChatStyle) -> Void) {
        self.session = session
        _draft = State(initialValue: style)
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
                    Button("Отмена") { dismiss() }.foregroundStyle(p.accent)
                    Spacer()
                    Text("Фон чата")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(p.text)
                    Spacer()
                    Button("Применить") { save() }.disabled(loading)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(p.accent)
                }

                Button("Использовать фон темы") {
                    draft.photo = nil
                    reset = true
                    selected = fallback
                }.foregroundStyle(p.accent)
                ScrollView {
                    VStack(spacing: 12) {
                        photoControls
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 12) {
                                ForEach(row) { preset in
                                    Button {
                                        selected = preset.id
                                        reset = false
                                        draft.photo = nil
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

    private func save() {
        do {
            try session.saveStyle(draft, for: chatID)
            NXBackgroundStore.shared.set(reset ? nil : selected, for: chatID)
            onClose(draft)
        } catch { problem = "Не удалось сохранить оформление на устройстве." }
    }

    private func pick() {
        problem = nil
        AndroidPhotoPicker.pickImage(onError: { problem = $0 }) { data in
            loading = true
            Task { @MainActor in
                let jpeg = await Task.detached(priority: .userInitiated) {
                    NXImageTools.fullJPEG(from: data, maxDimension: 1600)
                }.value
                loading = false
                guard let jpeg else { problem = "Не удалось подготовить фотографию."; return }
                draft.photo = jpeg
                draft.zoom = 1
                draft.dim = 0.25
            }
        }
    }

    private var photoControls: some View {
        let palette = p.chatColors(draft)
        return VStack(alignment: .leading, spacing: 10) {
            ZStack {
                NXChatWallpaper(style: draft, preset: NXChatBackgroundPreset.preset(id: selected) ?? NXChatBackgroundPreset.all[0])
                VStack(spacing: 12) {
                    HStack {
                        Text("Как тебе новый фон?").foregroundStyle(palette.bubbleInText).padding(10)
                            .background(palette.bubbleIn, in: RoundedRectangle(cornerRadius: 16))
                        Spacer()
                    }
                    HStack {
                        Spacer()
                        Text("Оставляем!").foregroundStyle(palette.bubbleOutText).padding(10)
                            .background(palette.bubbleFill(mine: true), in: RoundedRectangle(cornerRadius: 16))
                    }
                }.padding(16)
            }.frame(height: 170).clipShape(RoundedRectangle(cornerRadius: 18))
            if let problem { Text(problem).font(.footnote).foregroundStyle(p.danger) }
            HStack {
                Button("Своя фотография") { pick() }.disabled(loading)
                Spacer()
                if loading { ProgressView() }
                if draft.photo != nil { Button("Убрать фото") { draft.photo = nil } }
            }.foregroundStyle(p.accent).frame(minHeight: 44)
            if draft.photo != nil {
                Text("Масштаб").font(.caption)
                Slider(value: $draft.zoom, in: 1...2.5)
                Text("Затемнение").font(.caption)
                Slider(value: $draft.dim, in: 0...0.85)
            }
            NXChatColorsEditor(draft: $draft)
            Text("Фоны").font(.headline).padding(.top, 8)
        }
    }

    private func tile(_ preset: NXChatBackgroundPreset) -> some View {
        VStack(spacing: 6) {
            ZStack {
                LinearGradient(colors: (p.isDark ? preset.dark : preset.light).map { Color(hex: $0) },
                               startPoint: .top, endPoint: .bottom)
                if selected == preset.id && draft.photo == nil {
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

struct NXChatWallpaper: View {
    let style: AndroidChatStyle
    let preset: NXChatBackgroundPreset
    @Environment(\.nx) private var p
    @State private var image: Image?

    var body: some View {
        ZStack {
            NXChatBackgroundView(preset: preset, dark: p.isDark)
            if let image, style.photo != nil {
                GeometryReader { geo in
                    image.resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(CGFloat(style.zoom))
                        .overlay { Color.black.opacity(style.dim) }
                        .clipped()
                }
            }
        }
        .task(id: style.photo) {
            image = style.photo.flatMap(NXImageTools.image)
        }.allowsHitTesting(false)
    }
}

/// Only the parent sheet's Apply action persists edits. A legacy palette
/// remains the fallback for untouched colors until the user resets it.
struct NXChatColorsEditor: View {
    @Binding var draft: AndroidChatStyle
    @Environment(\.nx) private var p
    @State private var editing = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Цвета сообщений").font(.headline)
            Text("Только для этого чата. Предпросмотр обновляется сразу. Чтобы сохранить изменения, нажмите «Применить».")
                .font(.caption).foregroundStyle(p.textSecondary)
            colorRow("Исходящие", selection: $draft.outgoingHex, presets: NXBubbleColors.outgoing, incoming: false)
            if let start = draft.outgoingHex {
                Toggle("Градиент исходящих", isOn: Binding(get: { draft.outgoingHexEnd != nil }, set: { enabled in
                    let other: UInt32 = start == 0xFFFFFF ? 0x4F46E5 : 0xFFFFFF
                    draft.outgoingHexEnd = enabled ? NXColorMath.mix(start, other, 0.4) : nil
                    editing = ""
                }))
                if draft.outgoingHexEnd != nil {
                    custom("Второй цвет", key: "end", selection: $draft.outgoingHexEnd, fallback: start)
                }
                contrast(NXBubbleContrast.outgoing(start, end: draft.outgoingHexEnd).ratio)
            }
            colorRow("Входящие", selection: $draft.incomingHex, presets: NXBubbleColors.incoming, incoming: true)
            if let color = draft.incomingHex {
                contrast(NXColorMath.contrastRatio(color, NXColorMath.readableTextStrict(on: color)))
            }
            if draft.colors != nil || draft.outgoingHex != nil || draft.incomingHex != nil {
                Button("Вернуть цвета темы") {
                    draft.colors = nil
                    draft.incomingHex = nil
                    draft.outgoingHex = nil
                    draft.outgoingHexEnd = nil
                    editing = ""
                }.foregroundStyle(p.accent).frame(minHeight: 44)
            }
        }.foregroundStyle(p.text)
    }

    private func colorRow(_ title: String, selection: Binding<UInt32?>,
                          presets: [NXBubbleColorPreset], incoming: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(selection.wrappedValue == nil ? "Тема" : (!incoming && draft.outgoingHexEnd != nil ? "Свой градиент" : "Свой цвет"))
                    .font(.caption).foregroundStyle(p.textSecondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    swatch("Тема", color: incoming ? p.bubbleIn : p.bubbleOut, active: selection.wrappedValue == nil) {
                        selection.wrappedValue = nil
                        if !incoming { draft.outgoingHexEnd = nil }
                        editing = ""
                    }
                    ForEach(presets) { preset in
                        swatch(preset.title, color: Color(hex: preset.hex), active: selection.wrappedValue == preset.hex) {
                            selection.wrappedValue = preset.hex
                            editing = ""
                        }
                    }
                }
            }
            custom("Свой цвет", key: title, selection: selection, fallback: presets[0].hex)
        }
    }

    private func swatch(_ title: String, color: Color, active: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Circle().fill(color).frame(width: 34, height: 34)
                    .overlay(Circle().stroke(p.hairline, lineWidth: 1)).padding(4)
                    .overlay(Circle().stroke(active ? p.accent : Color.clear, lineWidth: 2))
                Text(title).font(.system(size: 11)).foregroundStyle(active ? p.accent : p.textSecondary)
            }.frame(minWidth: 44)
        }.buttonStyle(.plain)
    }

    private func custom(_ title: String, key: String, selection: Binding<UInt32?>,
                        fallback: UInt32) -> some View {
        let hex = selection.wrappedValue ?? fallback
        return VStack(spacing: 6) {
            Button {
                editing = editing == key ? "" : key
            } label: {
                HStack {
                    Text(title).font(.subheadline)
                    Spacer()
                    Text(String(format: "#%06X", hex)).font(.caption).foregroundStyle(p.textSecondary)
                    Circle().fill(Color(hex: hex)).frame(width: 28, height: 28)
                        .overlay(Circle().stroke(p.hairline, lineWidth: 1))
                }.padding(.horizontal, 12).frame(height: 48)
                    .background(p.card, in: RoundedRectangle(cornerRadius: 13))
            }.buttonStyle(.plain).accessibilityLabel(Text(key == "end" ? title : key + ", свой цвет"))
            if editing == key {
                rgb("Красный", channel: 16, selection: selection, fallback: fallback)
                rgb("Зелёный", channel: 8, selection: selection, fallback: fallback)
                rgb("Синий", channel: 0, selection: selection, fallback: fallback)
            }
        }
    }

    private func rgb(_ name: String, channel: Int, selection: Binding<UInt32?>,
                     fallback: UInt32) -> some View {
        let component = Binding<Double>(get: {
            Double(((selection.wrappedValue ?? fallback) >> channel) & 255)
        }, set: { value in
            let current = selection.wrappedValue ?? fallback
            let mask = UInt32(255) << channel
            selection.wrappedValue = (current & ~mask) | (UInt32(value.rounded()) << channel)
        })
        return HStack {
            Text(name).font(.caption).frame(width: 62, alignment: .leading)
            Slider(value: component, in: 0...255).accessibilityLabel(Text(name))
            Text(String(Int(component.wrappedValue))).font(.caption).frame(width: 30)
        }
    }

    private func contrast(_ ratio: Double) -> some View {
        let value = String(format: "%.1f", ratio)
        let note = ratio >= 4.5 ? " — читается на выбранном цвете" : " ниже нормы 4.5:1 — выберите цвет светлее или темнее"
        return Text("Контраст текста " + value + ":1" + note)
            .font(.caption).foregroundStyle(ratio >= 4.5 ? p.textSecondary : p.danger)
    }
}
