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

    @State private var showingTheme = false

    @State private var shareLink: String?
    @State private var linkInput = ""

    @State private var offeredTheme: NXTheme?

    @State private var showActions = false

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Text("Темы").font(p.font(17, weight: .semibold)).foregroundStyle(p.text)
                HStack {
                    NXCircleAction(symbol: "chevron.left", label: "Назад", action: onClose)
                    Spacer()
                    NXCircleAction(symbol: "ellipsis", label: "Действия с темами") { showActions = true }
                }
            }
            HStack(spacing: 6) {
                modeButton("Светлая", "light", "nx.sun")
                modeButton("Тёмная", "dark", "nx.moon")
                modeButton("Система", "system", "nx.system")
            }
            NXSheetSearch(query: $query, placeholder: "Название, автор или стиль")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    option("Все", category == nil) { category = nil }
                    ForEach(NXThemeCategory.allCases) { item in
                        option(item.title, category == item) { category = item }
                    }
                }
            }
            ScrollView {
                catalog.padding(.top, 4).padding(.bottom, 44)
            }.scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, 18).padding(.top, 10)
        .background(NXScreenBackground())
        .confirmationDialog("Действия с темами", isPresented: $showActions, titleVisibility: .visible) {
            Button("Создать тему") { createTheme() }
            Button("Импортировать файл") { importTheme() }
            Button("Экспортировать текущую") { share(session.appearance.active) }
            Button("Отмена", role: .cancel) {}
        }
        .sheet(isPresented: $showingTheme) { themeDetail }
        .sheet(item: $offeredTheme) { theme in
            NXThemeImportView(session: session, theme: theme) { offeredTheme = nil }
        }
        .onAppear {
            if !initialized {
                select(session.appearance.active)
                dark = p.isDark
                initialized = true
            }
        }
    }

    private var catalog: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let notice { Text(notice).font(.footnote) }
            if let problem = session.appearance.problem {
                Text(problem).font(.footnote)
                Button("Синхронизировать") { Task { await session.appearance.synchronize(session.api) } }
            }
            if choices.isEmpty {
                Text("Ничего не найдено").foregroundStyle(p.textSecondary)
                Button("Сбросить фильтры") { query = ""; category = nil }
            }
            gallery("Мои темы", choices.filter { !NXThemeCatalog.isBuiltIn($0.id) })
            gallery("Каталог", choices.filter { NXThemeCatalog.isBuiltIn($0.id) })
            Text("Темы — это данные, а не код. Импортированная тема не может читать файлы, сеть или ключи.")
                .font(.system(size: 11.5)).foregroundStyle(p.textSecondary)
            if session.appearance.active.id != NXTheme.nexus.id {
                Button("Вернуть оформление NEXUS") {
                    Task { await restoreDefault() }
                }.foregroundStyle(p.accent).frame(minHeight: 44)
            }
            VStack(spacing: 8) {
                TextField("nexus://theme/…", text: $linkInput)
                    .autocorrectionDisabled().textInputAutocapitalization(.never).lineLimit(1)
                Button("Открыть ссылку") {
                    let raw = linkInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let url = URL(string: raw), let theme = NXAndroidThemeLink.decode(url) {
                        offeredTheme = theme
                        linkInput = ""
                    } else { notice = "Проверьте ссылку на тему NEXUS" }
                }.disabled(linkInput.isEmpty).frame(minHeight: 44)
            }.accountCard(p)
        }
    }

    private func createTheme() {
        let copy = session.appearance.newDraft()
        select(copy)
        dark = copy.prefersDark
        showingTheme = true
    }

    @MainActor private func restoreDefault() async {
        do {
            try await session.appearance.apply(.nexus, api: session.api)
            if !showingTheme && session.appearance.active.id == NXTheme.nexus.id {
                select(.nexus)
                AndroidBridge.tapFeedback()
            }
        } catch { notice = error.localizedDescription }
    }

    private func modeButton(_ title: String, _ value: String, _ icon: String) -> some View {
        let selected = mode == value
        return Button {
            mode = value
            AndroidBridge.tapFeedback()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 14, weight: .medium))
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(selected ? p.text : p.textSecondary)
            .frame(maxWidth: .infinity).frame(height: 50)
            .background(selected ? p.bg : p.field, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).stroke(selected ? p.hairline : Color.clear, lineWidth: 1)
            }
        }.buttonStyle(.plain)
    }

    private var themeDetail: some View {
        NXPanel("Оформление", close: { showingTheme = false }) {
            HStack {
                Text(draft.name).font(.headline)
                Spacer()
                Button(dark ? "Дневной вид" : "Ночной вид") { dark.toggle() }
            }
            NXThemeSample(draft: draft, dark: dark, height: 154)
            HStack {
                Button("Применить") { Task { await apply() } }
                    .foregroundStyle(p.accentText).padding(.horizontal, 22).frame(height: 46)
                    .background(p.accentSolid, in: Capsule())
                Spacer()
                Button("Сбросить") { select(session.appearance.active) }
            }
            if let notice { Text(notice).font(.footnote) }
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
            VStack(spacing: 0) {
                Button("Поделиться ссылкой") {
                    do { shareLink = try NXAndroidThemeLink.encode(result) }
                    catch { notice = error.localizedDescription }
                }.frame(minHeight: 44)
                Divider()
                Button("Поделиться файлом") { share(result) }.frame(minHeight: 44)
            }.accountCard(p)
        }
        .sheet(isPresented: Binding(get: { shareLink != nil }, set: { if !$0 { shareLink = nil } })) {
            if let shareLink {
                NXShareThemeLink(link: shareLink, title: draft.name) { self.shareLink = nil }
            }
        }
    }

    @ViewBuilder private func gallery(_ title: String, _ themes: [NXTheme]) -> some View {
        if !themes.isEmpty {
            Text(title.uppercased()).font(.caption).foregroundStyle(p.textSecondary)
            ForEach(0..<((themes.count + 1) / 2), id: \.self) { row in
                HStack(alignment: .top, spacing: 12) {
                    themeTile(themes[row * 2])
                    if row * 2 + 1 < themes.count {
                        themeTile(themes[row * 2 + 1])
                    } else {
                        Color.clear.frame(maxWidth: .infinity).frame(height: 1)
                    }
                }
            }
        }
    }

    private func themeTile(_ theme: NXTheme) -> some View {
        let palette = NXPalette(dark: theme.prefersDark, theme: theme)
        let preset = NXChatBackgroundPreset.preset(id: theme.wallpaper) ?? NXChatBackgroundPreset.all[0]
        let colors = (theme.prefersDark ? preset.dark : preset.light).map { Color(hex: $0) }
        return Button {
            select(theme)
            dark = theme.prefersDark
            showingTheme = true
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Text(String(theme.name.prefix(1))).font(.caption)
                            .foregroundStyle(palette.accentText).frame(width: 21, height: 21)
                            .background(palette.accentSolid, in: Circle())
                        Capsule().fill(palette.text.opacity(0.55)).frame(width: 36, height: 4)
                        Spacer(minLength: 0)
                        if session.appearance.active.id == theme.id {
                            Image(systemName: "checkmark").font(.caption).foregroundStyle(p.accentText)
                                .frame(width: 21, height: 21).background(p.accentSolid, in: Circle())
                        }
                    }
                    Spacer(minLength: 0)
                    HStack {
                        Text("Привет").font(.caption).foregroundStyle(palette.bubbleInText)
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(palette.bubbleIn, in: RoundedRectangle(cornerRadius: 11))
                        Spacer(minLength: 0)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        Text("Как ты?").font(.caption).foregroundStyle(palette.bubbleOutText)
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(palette.bubbleOut, in: RoundedRectangle(cornerRadius: 11))
                    }
                }.padding(10).frame(maxWidth: .infinity).frame(height: 132)
                    .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                Text(theme.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(p.text).lineLimit(1)
                Text(theme.category.title).font(.caption).foregroundStyle(p.textSecondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(.plain)
    }

    private func option(_ title: String, _ selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 12).frame(height: 32)
                .foregroundStyle(selected ? p.accent : p.text)
                .background(selected ? p.accentSoft : p.card, in: Capsule())
                .overlay { Capsule().stroke(selected ? p.accent.opacity(0.35) : p.hairline, lineWidth: 1) }
                .frame(minHeight: 40)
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

    private func previewImport(_ theme: NXTheme) {
        select(theme)
        dark = theme.prefersDark
        showingTheme = true
        notice = "Проверьте тему и нажмите «Применить»"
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
                previewImport(theme)
            } catch { notice = "Не удалось открыть тему. Проверьте формат и размер файла." }
        }, onError: { notice = $0 })
    }

    private func share(_ theme: NXTheme) {
        do {
            let bytes = try NXThemePackage.encodePackage(theme)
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


struct NXShareThemeLink: View {
    let link: String
    let title: String
    let close: () -> Void
    @Environment(\.nx) private var p
    @State private var qr: Data?
    @State private var ready = false
    @State private var copied = false

    var body: some View {
        NXPanel("Поделиться темой", close: close) {
            Text(title).font(.headline)
            if let qr, let image = NXImageTools.image(from: qr) {
                image.resizable().scaledToFit().frame(maxWidth: 310)
                    .accessibilityLabel("QR-код темы")
            } else if ready {
                Text("QR-код недоступен. Отправьте ссылку или файл темы.")
                    .foregroundStyle(p.textSecondary)
            } else { ProgressView() }
            Text(link).lineLimit(2).font(.caption).foregroundStyle(p.textSecondary)
            Button(copied ? "Скопировано" : "Скопировать ссылку") {
                UIPasteboard.general.string = link
                copied = true
            }.frame(minHeight: 44)
            Button("Поделиться ссылкой") { AndroidBridge.shareFeedText(link) }
                .frame(maxWidth: .infinity).frame(minHeight: 48)
                .foregroundStyle(p.accentText).background(p.accentSolid, in: Capsule())
        }
        .task(id: link) {
            let value = link
            let data = await Task.detached(priority: .userInitiated) { AndroidBridge.themeQR(value) }.value
            guard !Task.isCancelled else { return }
            qr = data
            ready = true
        }
    }
}

struct NXThemeSample: View {
    let draft: NXTheme
    let dark: Bool
    let height: CGFloat
    private var preview: NXPalette { NXPalette(dark: dark, theme: draft) }

    var body: some View {
        ZStack {
            if let preset = NXChatBackgroundPreset.preset(id: draft.wallpaper) {
                NXChatBackgroundView(preset: preset, dark: dark)
            }
            VStack(spacing: 10) {
                HStack { bubble("Пойдём гулять?", false); Spacer() }
                HStack { Spacer(); bubble("Встречаемся у реки ☀️", true) }
            }.padding(14)
        }.frame(height: height).clipShape(RoundedRectangle(cornerRadius: 22))
    }

    private func bubble(_ title: String, _ mine: Bool) -> some View {
        Text(title).font(preview.messageFont)
            .foregroundStyle(mine ? preview.bubbleOutText : preview.bubbleInText)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: preview.bubbleRadius)
                .fill(preview.bubbleFill(mine: mine)).opacity(preview.bubbleOpacity))
    }
}

struct NXThemeImportView: View {
    let session: Session
    let theme: NXTheme
    let close: () -> Void
    @Environment(\.nx) private var p
    @State private var applying = false
    @State private var problem: String?

    var body: some View {
        NXPanel("Новая тема", close: close) {
            NXThemeSample(draft: theme, dark: theme.prefersDark, height: 280)
            VStack(spacing: 5) {
                Text(theme.name).font(.title2).bold()
                Text((theme.author.isEmpty ? "" : theme.author + " · ") + theme.category.title)
                    .font(.caption).foregroundStyle(p.textSecondary)
                if !theme.summary.isEmpty {
                    Text(theme.summary).font(.system(size: 13)).foregroundStyle(p.textSecondary)
                }
                Text("Тема пришла по ссылке. Она не содержит кода и не получает доступ к переписке, ключам или сети.")
                    .font(.system(size: 11.5)).foregroundStyle(p.textTertiary).padding(.top, 10)
            }.frame(maxWidth: .infinity).multilineTextAlignment(.center)
            if let problem { Text(problem).foregroundStyle(p.danger) }
            Button {
                Task { await install() }
            } label: {
                Text(applying ? "Установка…" : "Установить тему").font(.headline)
                    .frame(maxWidth: .infinity).frame(minHeight: 48)
                    .foregroundStyle(p.accentText).background(p.accentSolid, in: Capsule())
            }.buttonStyle(.plain).disabled(applying)
            Button("Не сейчас", action: close).foregroundStyle(p.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 44).disabled(applying)
        }
    }

    @MainActor private func install() async {
        guard !applying, session.phase == .signedIn else { return }
        applying = true
        defer { applying = false }
        do {
            try await session.appearance.apply(theme, api: session.api)
            AndroidBridge.feedback("success")
            close()
        } catch { problem = error.localizedDescription }
    }
}
