import Foundation
import SwiftUI
import NexusCore

struct NXAppearance: View {
    let session: Session
    @Binding var mode: String
    let onClose: () -> Void
    @Environment(\.nx) private var p
    @State private var draft = NXTheme.nexus
    @State private var base = NXTheme.nexus
    @State private var dark = false
    @State private var query = ""
    @State private var category: NXThemeCategory?
    @State private var deleting = false
    @State private var notice: String?
    @State private var initialized = false
    @State private var customID = UUID().uuidString.lowercased()

    private var preview: NXPalette { NXPalette(dark: dark, theme: draft) }
    private var choices: [NXTheme] {
        (session.appearance.custom + NXThemeCatalog.builtIn).filter {
            (category == nil || $0.category == category) && $0.matches(query)
        }
    }
    private var result: NXTheme {
        var theme = draft
        if theme != base && NXThemeCatalog.isBuiltIn(theme.id) {
            theme.id = customID
            theme.author = ""
            if theme.name == base.name { theme.name = String((base.name + " · моя").prefix(40)) }
        }
        return theme
    }

    var body: some View {
        NXPanel("Оформление", close: onClose) {
            HStack {
                option("Авто", mode == "system") { mode = "system" }
                option("Светлая", mode == "light") { mode = "light"; dark = false }
                option("Тёмная", mode == "dark") { mode = "dark"; dark = true }
            }
            HStack {
                Text(draft.name).font(.headline)
                Spacer()
                Button(dark ? "Дневной вид" : "Ночной вид") { dark.toggle() }
            }
            sample
            HStack {
                Button("Применить") { Task { await apply() } }
                    .foregroundStyle(p.accentText).padding(.horizontal, 22).frame(height: 46)
                    .background(p.accentSolid, in: Capsule())
                Spacer()
                Button("Сбросить") { select(session.appearance.active) }
            }
            if let notice { Text(notice).font(.footnote) }
            if let problem = session.appearance.problem {
                Text(problem).font(.footnote)
                Button("Синхронизировать") { Task { await session.appearance.synchronize(session.api) } }
            }
            TextField("Название, автор или стиль", text: $query).accountCard(p)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    option("Все", category == nil) { category = nil }
                    ForEach(NXThemeCategory.allCases) { item in
                        option(item.title, category == item) { category = item }
                    }
                }
            }
            if choices.isEmpty {
                Text("Нет подходящих тем").foregroundStyle(p.textSecondary)
                Button("Сбросить фильтры") { query = ""; category = nil }
            }
            gallery("Мои темы", choices.filter { !NXThemeCatalog.isBuiltIn($0.id) })
            gallery("Каталог", choices.filter { NXThemeCatalog.isBuiltIn($0.id) })
            HStack {
                Text("Редактор темы").font(.headline)
                Spacer()
                Button("Создать копию") {
                    var copy = draft
                    copy.id = UUID().uuidString.lowercased()
                    copy.author = "Вы"
                    copy.name = String((String(draft.name.prefix(30)) + " · копия").prefix(40))
                    select(copy)
                    notice = "Измените копию и нажмите «Применить»"
                }.foregroundStyle(p.accent).frame(minHeight: 44)
            }
            controls
            if session.appearance.custom.contains(where: { $0.id == base.id }) {
                Button("Удалить тему") { deleting = true }
                    .foregroundStyle(p.danger).frame(minHeight: 44)
                    .alert("Удалить тему?", isPresented: $deleting) {
                        Button("Удалить", role: .destructive) {
                            let id = base.id
                            Task {
                                await session.appearance.deleteCustom(id: id, api: session.api)
                                if base.id == id { select(session.appearance.active) }
                            }
                        }
                        Button("Отмена", role: .cancel) {}
                    } message: {
                        Text("Тема исчезнет с этого устройства. Если она была активной, вернётся оформление NEXUS.")
                    }
            }
            HStack {
                Button("Импорт темы") { importTheme() }
                Spacer()
                Button("Поделиться") { share() }
            }.accountCard(p)
        }
        .onAppear {
            if !initialized {
                select(session.appearance.active)
                dark = p.isDark
                initialized = true
            }
        }
    }

    private var sample: some View {
        ZStack {
            if let preset = NXChatBackgroundPreset.preset(id: draft.wallpaper) {
                NXChatBackgroundView(preset: preset, dark: dark)
            }
            VStack(spacing: 10) {
                HStack { bubble("Пойдём гулять?", false); Spacer() }
                HStack { Spacer(); bubble("Встречаемся у реки ☀️", true) }
            }.padding(14)
        }.frame(height: 154).clipShape(RoundedRectangle(cornerRadius: 22))
    }

    private func bubble(_ title: String, _ mine: Bool) -> some View {
        Text(title).font(preview.messageFont)
            .foregroundStyle(mine ? preview.bubbleOutText : preview.bubbleInText)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: preview.bubbleRadius)
                .fill(preview.bubbleFill(mine: mine)).opacity(preview.bubbleOpacity))
    }

    @ViewBuilder private func gallery(_ title: String, _ themes: [NXTheme]) -> some View {
        if !themes.isEmpty {
            Text(title).font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(themes) { theme in
                        Button { select(theme) } label: { themeTile(theme) }.buttonStyle(.plain)
                    }
                }.padding(3)
            }
        }
    }

    private func themeTile(_ theme: NXTheme) -> some View {
        let tone = dark ? theme.dark : theme.light
        return VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 8) {
                HStack {
                    Capsule().fill(Color(hex: tone.bubbleIn)).frame(width: 56, height: 18)
                    Spacer()
                }
                HStack {
                    Spacer()
                    Capsule().fill(Color(hex: tone.bubbleOut)).frame(width: 72, height: 18)
                }
            }.padding(10).frame(width: 130)
                .background(Color(hex: tone.background), in: RoundedRectangle(cornerRadius: 12))
            HStack(spacing: 4) {
                Text(theme.name).font(.caption).lineLimit(1).foregroundStyle(p.text)
                Spacer(minLength: 0)
                if session.appearance.active.id == theme.id {
                    Image(systemName: "checkmark").font(.caption).foregroundStyle(p.accent)
                }
            }.frame(width: 130)
        }.padding(8)
            .background(p.card, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(base.id == theme.id ? p.accent : p.hairline, lineWidth: 2))
    }

    private func option(_ title: String, _ selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 10).frame(minHeight: 44)
                .foregroundStyle(selected ? p.accentText : p.text)
                .background(selected ? p.accentSolid : p.card, in: Capsule())
        }.buttonStyle(.plain)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Название темы", text: $draft.name).accountCard(p)
            Text("Шрифт").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(NXThemeTypeface.allCases) { face in
                        option(face.title, draft.typeface == face) { draft.typeface = face }
                    }
                }
            }
            VStack(spacing: 16) {
                Toggle("Градиент", isOn: $draft.bubble.gradient)
                Toggle("Стекло", isOn: $draft.bubble.glass)
                HStack {
                    Text("Скругление · " + String(Int(draft.bubble.radius)))
                    Spacer()
                    Button("−") { draft.bubble.radius = max(4, draft.bubble.radius - 2) }.frame(width: 44, height: 44)
                    Button("+") { draft.bubble.radius = min(30, draft.bubble.radius + 2) }.frame(width: 44, height: 44)
                }
                Text("Непрозрачность · " + String(Int(draft.bubble.opacity * 100)) + "%")
                    .font(.subheadline).foregroundStyle(p.textSecondary)
                Slider(value: $draft.bubble.opacity, in: 0.3...1).accessibilityLabel("Непрозрачность")
            }.accountCard(p)
            Text("Акцент и сообщения").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(NXThemeCatalog.builtIn) { theme in
                        Button {
                            draft.light.accent = theme.light.accent
                            draft.dark.accent = theme.dark.accent
                            draft.light.bubbleOut = theme.light.bubbleOut
                            draft.dark.bubbleOut = theme.dark.bubbleOut
                            draft.light.bubbleOutEnd = theme.light.bubbleOutEnd
                            draft.dark.bubbleOutEnd = theme.dark.bubbleOutEnd
                        } label: {
                            Circle().fill(Color(hex: dark ? theme.dark.accent : theme.light.accent))
                                .frame(width: 38, height: 38).padding(3)
                        }.accessibilityLabel(Text(theme.name))
                    }
                }
            }
            NXColorEditor(draft: $draft, dark: dark)
            Text("Фон чатов").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(NXChatBackgroundPreset.all) { item in
                        option(item.title, draft.wallpaper == item.id) { draft.wallpaper = item.id }
                    }
                }
            }
        }
    }

    private func select(_ theme: NXTheme) {
        draft = theme; base = theme; notice = nil
        customID = UUID().uuidString.lowercased()
    }

    @MainActor private func apply() async {
        let theme = result
        do {
            try await session.appearance.apply(theme, api: session.api)
            if result == theme { select(theme); notice = "Тема применена" }
        } catch { notice = error.localizedDescription }
    }

    private func importTheme() {
        AndroidFilePicker.pickDocument(onPicked: { picked in
            defer { try? FileManager.default.removeItem(at: picked.url) }
            do {
                let handle = try FileHandle(forReadingFrom: picked.url)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: NXThemePackage.maxPackageBytes + 1) ?? Data()
                var theme = try NXThemePackage.decodePackage(bytes)
                theme.id = UUID().uuidString.lowercased()
                select(theme)
                notice = "Проверьте тему и нажмите «Применить»"
            } catch { notice = "Не удалось открыть тему. Проверьте формат и размер файла." }
        }, onError: { notice = $0 })
    }

    private func share() {
        do {
            let bytes = try NXThemePackage.encodePackage(result)
            if !AndroidBridge.shareTheme(String(decoding: bytes, as: UTF8.self)) {
                notice = "Не удалось открыть меню отправки"
            }
        } catch { notice = error.localizedDescription }
    }
}

/// The same seven tone fields as iOS, with a native RGB slider for each component.
struct NXColorEditor: View {
    @Binding var draft: NXTheme
    let dark: Bool
    @Environment(\.nx) private var p
    @State private var selected = 0
    private let names = ["Акцент", "Фон приложения", "Карточки", "Входящие сообщения",
                         "Исходящие сообщения", "Конец градиента", "Текст"]

    private var tone: NXThemeTone { dark ? draft.dark : draft.light }
    private var colors: [UInt32] {
        [tone.accent, tone.background, tone.surface, tone.bubbleIn, tone.bubbleOut, tone.bubbleOutEnd, tone.text]
    }

    private func channel(_ part: Int) -> Binding<Double> {
        Binding(get: {
            let rgb = NXColorMath.components(colors[selected])
            return part == 0 ? rgb.0 : (part == 1 ? rgb.1 : rgb.2)
        }, set: { value in
            let rgb = NXColorMath.components(colors[selected])
            let color = NXColorMath.hex(part == 0 ? value : rgb.0, part == 1 ? value : rgb.1, part == 2 ? value : rgb.2)
            var next = tone
            switch selected {
            case 0: next.accent = color
            case 1: next.background = color
            case 2: next.surface = color
            case 3: next.bubbleIn = color
            case 4: next.bubbleOut = color
            case 5: next.bubbleOutEnd = color
            default: next.text = color
            }
            if dark { draft.dark = next } else { draft.light = next }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(dark ? "Цвета · тёмная тема" : "Цвета · светлая тема").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(0..<names.count, id: \.self) { i in
                        Button { selected = i } label: {
                            Circle().fill(Color(hex: colors[i])).frame(width: 32, height: 32)
                                .padding(4).overlay { Circle().stroke(i == selected ? p.accent : p.hairline, lineWidth: 2) }
                                .padding(2)
                        }.accessibilityLabel(Text(names[i]))
                    }
                }
            }
            HStack {
                Text(names[selected]).font(.subheadline)
                Spacer()
                Text(String(format: "#%06X", colors[selected])).font(.caption).foregroundStyle(p.textSecondary)
            }
            component("R", 0, .red)
            component("G", 1, .green)
            component("B", 2, .blue)
            if NXColorMath.contrastRatio(tone.text, tone.background) < 4.5 ||
                NXColorMath.contrastRatio(tone.text, tone.surface) < 4.5 {
                Text("Текст сливается с фоном. Выберите более контрастные цвета.").font(.caption).foregroundStyle(p.danger)
            }
        }.accountCard(p)
    }

    private func component(_ name: String, _ part: Int, _ tint: Color) -> some View {
        HStack {
            Text(name).font(.caption)
            Slider(value: channel(part), in: 0...1).tint(tint).accessibilityLabel(Text(name))
            Text(String(Int((channel(part).wrappedValue * 255).rounded())))
                .font(.caption).frame(width: 28)
        }
    }
}
