//
//  Themes.swift
//  NEXUS
//
//  Каталог тем, редактор и обмен оформлением. Всё, что видит человек,
//  собрано из одного компонента предпросмотра: карточка в каталоге,
//  большой экран темы и живой редактор показывают одно и то же.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers
import CoreImage
import CoreImage.CIFilterBuiltins

// MARK: - Каталог

struct ThemesView: View {
    @ObservedObject private var store = NXThemeStore.shared

    @State private var query = ""
    @State private var category: NXThemeCategory?
    @State private var detail: NXTheme?
    @State private var editorSeed: NXThemeEditorSeed?
    @State private var importing = false
    @State private var exporting = false
    @State private var exportDoc: NXThemeDocument?
    @State private var exportName = "NEXUS"
    @State private var message: String?
    @State private var importFailure: String?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var filtered: [NXTheme] {
        store.all.filter { theme in
            (category == nil || theme.category == category) && theme.matches(query)
        }
    }

    private var customThemes: [NXTheme] {
        filtered.filter { !NXThemeCatalog.isBuiltIn($0.id) }
    }

    private var builtInThemes: [NXTheme] {
        filtered.filter { NXThemeCatalog.isBuiltIn($0.id) }
    }

    var body: some View {
        VStack(spacing: 12) {
            modePicker

            // Поле поиска живёт над прокруткой: оно не уезжает вместе с
            // результатами и не закрывается тапом по самому себе.
            NXSearchField(text: $query, placeholder: "Название, автор или стиль")

            categoryChips

            ScrollView {
                VStack(spacing: 16) {
                    if !customThemes.isEmpty {
                        gridSection("Мои темы", themes: customThemes)
                    }

                    if !builtInThemes.isEmpty {
                        gridSection("Каталог", themes: builtInThemes)
                    }

                    if filtered.isEmpty {
                        NXEmptyState(icon: "paintpalette",
                                     title: "Ничего не найдено",
                                     message: "Попробуйте другой запрос или снимите фильтр категории.")
                            .padding(.top, 24)
                    }

                    footer
                }
                .padding(.top, 4)
                .padding(.bottom, 44)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
        }
        .padding(.horizontal, NXMetric.screenPadding)
        .padding(.top, 10)
        .background(NXScreenBackground())
        .navigationTitle("Темы")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        var theme = store.draftCopy(of: store.active)
                        theme.name = "Моя тема"
                        theme.summary = ""
                        editorSeed = NXThemeEditorSeed(theme: theme, mode: .new)
                    } label: {
                        Label("Создать тему", systemImage: "plus")
                    }

                    Button {
                        importing = true
                    } label: {
                        Label("Импортировать файл", systemImage: "square.and.arrow.down")
                    }

                    Button {
                        prepareExport(store.active)
                    } label: {
                        Label("Экспортировать текущую", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Действия с темами")
            }
        }
        .sheet(item: $detail) { theme in
            NXThemeDetailView(theme: theme)
        }
        .sheet(item: $editorSeed) { seed in
            NXThemeEditorView(seed: seed)
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: NXThemeDocument.readableContentTypes,
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .fileExporter(isPresented: $exporting,
                      document: exportDoc,
                      contentType: .nexusTheme,
                      defaultFilename: exportName) { result in
            if case .failure(let error) = result {
                importFailure = error.localizedDescription
            }
        }
        .alert("NEXUS", isPresented: Binding(get: { message != nil },
                                             set: { if !$0 { message = nil } })) {
            Button("Хорошо", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
        .alert("Не удалось открыть тему", isPresented: Binding(get: { importFailure != nil },
                                                               set: { if !$0 { importFailure = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(importFailure ?? "")
        }
    }

    // MARK: Части экрана

    private var modePicker: some View {
        HStack(spacing: 6) {
            modeButton("Светлая", value: "light", icon: "sun.max")
            modeButton("Тёмная", value: "dark", icon: "moon")
            modeButton("Система", value: "system", icon: "circle.lefthalf.filled")
        }
    }

    private func modeButton(_ title: String, value: String, icon: String) -> some View {
        let selected = NXSettings.appearance == value
        return Button {
            NXSettings.appearance = value
            NXAppearance.shared.bump()
            Haptics.tap()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .foregroundStyle(selected ? NXColor.text : NXColor.textSecondary)
            .background(selected ? NXColor.bg : NXColor.field,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? NXColor.separator : .clear, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryChip(nil)
                ForEach(NXThemeCategory.allCases) { item in
                    categoryChip(item)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func categoryChip(_ item: NXThemeCategory?) -> some View {
        let selected = category == item
        return Button {
            withAnimation(NXMotion.enabled(NXMotion.quick)) {
                category = item
            }
            Haptics.tap()
        } label: {
            Text(item?.title ?? "Все")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(selected ? NXColor.accent : NXColor.textSecondary)
                .padding(.horizontal, 13)
                .frame(height: 32)
                .background(selected ? NXColor.accentSoft : NXColor.card,
                            in: Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(selected ? NXColor.accent.opacity(0.35) : NXColor.hairline,
                                lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private func gridSection(_ title: String, themes: [NXTheme]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            NXSectionHeader(title: title)

            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(themes) { theme in
                    Button {
                        detail = theme
                        Haptics.tap()
                    } label: {
                        NXThemeCard(theme: theme, active: store.active.id == theme.id)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Темы — это данные, а не код. Импортированная тема не может читать файлы, сеть или ключи.")
                .font(.system(size: 11.5))
                .foregroundStyle(NXColor.textTertiary)
                .lineSpacing(2)

            if store.active.id != NXTheme.nexus.id {
                Button {
                    store.reset()
                    Haptics.success()
                } label: {
                    Text("Вернуть оформление NEXUS")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(NXColor.accent)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
        .padding(.horizontal, 4)
    }

    // MARK: Действия

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }

    private func prepareExport(_ theme: NXTheme) {
        do {
            exportDoc = NXThemeDocument(data: try store.encodePackage(theme))
            exportName = theme.name
            exporting = true
        } catch {
            importFailure = error.localizedDescription
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            importFailure = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let theme = try store.decodePackage(data)
                let prepared = store.prepareImported(theme)
                store.saveCustom(prepared)
                message = "Тема «\(prepared.name)» добавлена в «Мои темы»."
                Haptics.success()
            } catch {
                importFailure = error.localizedDescription
            }
        }
    }
}

// MARK: - Предпросмотр

struct NXThemeMock: View {
    let theme: NXTheme
    var height: CGFloat = 150
    /// Редактор показывает тот вариант, который сейчас правится, а каталог —
    /// родной для темы.
    var forceDark: Bool? = nil

    private var dark: Bool { forceDark ?? theme.prefersDark }

    private var preset: NXChatBackgroundPreset {
        NXChatBackgroundPreset.preset(id: theme.wallpaper) ?? NXChatBackgroundPreset.all[0]
    }

    var body: some View {
        let palette = NXPalette.flat(theme, dark: dark)
        ZStack {
            LinearGradient(colors: (dark ? preset.dark : preset.light).map { Color(hex: $0) },
                           startPoint: .topLeading,
                           endPoint: .bottomTrailing)

            VStack(spacing: 5) {
                header(palette)
                Spacer(minLength: 0)
                HStack {
                    bubble(palette, "Привет", outgoing: false)
                    Spacer(minLength: 26)
                }
                HStack {
                    Spacer(minLength: 26)
                    bubble(palette, "Как ты?", outgoing: true)
                }
            }
            .padding(9)
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(dark ? 0.08 : 0.4), lineWidth: 1)
        }
    }

    private func header(_ palette: NXPalette) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(palette.accent.opacity(0.20))
                .frame(width: 22, height: 22)
                .overlay {
                    Text("N")
                        .font(.system(size: 9, weight: .bold, design: theme.typeface.design))
                        .foregroundStyle(palette.accent)
                }

            VStack(alignment: .leading, spacing: 2) {
                Capsule()
                    .fill(palette.text.opacity(0.72))
                    .frame(width: 44, height: 4)
                Capsule()
                    .fill(palette.text.opacity(0.24))
                    .frame(width: 28, height: 3)
            }

            Spacer(minLength: 0)
        }
        .padding(6)
        .background(palette.card.opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func bubble(_ palette: NXPalette, _ text: String, outgoing: Bool) -> some View {
        let radius = max(5, palette.bubbleRadius * 0.55)
        return Text(text)
            .font(.system(size: 9.5, weight: .medium, design: theme.typeface.design))
            .foregroundStyle(outgoing ? palette.bubbleOutText : palette.text)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background {
                if outgoing {
                    if palette.bubbleGradient {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(LinearGradient(colors: [palette.bubbleOut, palette.bubbleOutEnd],
                                                 startPoint: .topLeading,
                                                 endPoint: .bottomTrailing))
                    } else {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(palette.bubbleOut)
                    }
                } else {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(palette.bubbleIn.opacity(palette.bubbleGlass ? 0.72 : palette.bubbleOpacity))
                }
            }
    }
}

struct NXThemeCard: View {
    let theme: NXTheme
    let active: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            NXThemeMock(theme: theme, height: 132)
                .overlay(alignment: .topTrailing) {
                    if active {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(NXColor.accentText, NXColor.accentSolid)
                            .padding(7)
                    }
                }

            VStack(alignment: .leading, spacing: 1) {
                Text(theme.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(NXColor.text)
                    .lineLimit(1)

                Text(theme.category.title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(NXColor.textTertiary)
            }
            .padding(.horizontal, 2)
        }
    }
}

// MARK: - Экран темы

struct NXThemeDetailView: View {
    let theme: NXTheme

    @ObservedObject private var store = NXThemeStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showEditor = false
    @State private var showShare = false
    @State private var confirmDelete = false

    private var isCustom: Bool { !NXThemeCatalog.isBuiltIn(theme.id) }

    /// Встроенную тему нельзя перезаписать: редактор открывает её копию
    /// с собственным именем, чтобы в «Моих темах» не появился второй «Закат».
    private var editorTheme: NXTheme {
        var copy = store.draftCopy(of: theme)
        if NXThemeCatalog.isBuiltIn(theme.id) {
            copy.name = theme.name + " — моя"
        }
        return copy
    }
    private var isActive: Bool { store.active.id == theme.id }
    private var tone: NXThemeTone { theme.prefersDark ? theme.dark : theme.light }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    NXThemeMock(theme: theme, height: 300)

                    VStack(spacing: 6) {
                        Text(theme.name)
                            .font(NXFont.title)
                            .foregroundStyle(NXColor.text)

                        Text(theme.author)
                            .font(NXFont.caption)
                            .foregroundStyle(NXColor.textSecondary)

                        if !theme.summary.isEmpty {
                            Text(theme.summary)
                                .font(.system(size: 13))
                                .foregroundStyle(NXColor.textSecondary)
                                .multilineTextAlignment(.center)
                                .lineSpacing(2)
                                .padding(.top, 2)
                        }
                    }

                    swatches

                    VStack(spacing: 10) {
                        Button {
                            store.apply(theme)
                            Haptics.success()
                            dismiss()
                        } label: {
                            Text(isActive ? "Тема применена" : "Применить тему")
                        }
                        .buttonStyle(NXPrimaryButtonStyle(enabled: !isActive))
                        .disabled(isActive)

                        HStack(spacing: 10) {
                            secondaryButton("Редактировать", icon: "slider.horizontal.3") {
                                showEditor = true
                            }
                            secondaryButton("Поделиться", icon: "square.and.arrow.up") {
                                showShare = true
                            }
                        }

                        if isCustom {
                            Button {
                                confirmDelete = true
                            } label: {
                                Text("Удалить тему")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(NXColor.danger)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 42)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(NXScreenBackground())
            .navigationTitle(theme.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Закрыть") { dismiss() }
                }
            }
            .sheet(isPresented: $showEditor) {
                NXThemeEditorView(seed: NXThemeEditorSeed(theme: editorTheme, mode: .edit))
            }
            .sheet(isPresented: $showShare) {
                NXThemeShareView(theme: theme)
                    .presentationDetents([.large])
            }
            .confirmationDialog("Удалить тему?",
                                isPresented: $confirmDelete,
                                titleVisibility: .visible) {
                Button("Удалить", role: .destructive) {
                    store.deleteCustom(id: theme.id)
                    dismiss()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Тема исчезнет с этого устройства. Если она была активной, NEXUS вернётся к оформлению по умолчанию.")
            }
        }
    }

    private var swatches: some View {
        HStack(spacing: 10) {
            swatch(tone.background)
            swatch(tone.surface)
            swatch(tone.accent)
            swatch(tone.bubbleIn)
            swatch(tone.bubbleOut)
            swatch(tone.text)
        }
        .padding(.vertical, 4)
    }

    private func swatch(_ hex: UInt32) -> some View {
        Circle()
            .fill(Color(hex: hex))
            .frame(width: 30, height: 30)
            .overlay {
                Circle().stroke(NXColor.hairline, lineWidth: 1)
            }
    }

    private func secondaryButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
            }
            .foregroundStyle(NXColor.text)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(NXColor.hairline, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Редактор

struct NXThemeEditorSeed: Identifiable {
    enum Mode {
        case new
        case edit
    }

    let id = UUID()
    let theme: NXTheme
    let mode: Mode
}

struct NXThemeEditorView: View {
    let seed: NXThemeEditorSeed

    @ObservedObject private var store = NXThemeStore.shared
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    @State private var draft: NXTheme
    @State private var name: String
    @State private var editingDark: Bool
    @State private var notice: String?

    init(seed: NXThemeEditorSeed) {
        self.seed = seed
        _draft = State(initialValue: seed.theme)
        _name = State(initialValue: seed.theme.name)
        _editingDark = State(initialValue: seed.theme.prefersDark)
    }

    private var currentTone: NXThemeTone {
        editingDark ? draft.dark : draft.light
    }

    private var canSave: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 40
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    NXThemeMock(theme: draft, height: 250, forceDark: editingDark)
                        .padding(.horizontal, 2)

                    Picker("Вариант", selection: $editingDark) {
                        Text("Светлая").tag(false)
                        Text("Тёмная").tag(true)
                    }
                    .pickerStyle(.segmented)

                    colorsSection
                    shapeSection
                    typeSection
                    wallpaperSection
                    nameSection

                    Button {
                        save()
                    } label: {
                        Text("Сохранить и применить")
                    }
                    .buttonStyle(NXPrimaryButtonStyle(enabled: canSave))
                    .disabled(!canSave)

                    Button {
                        draft = .nexus
                        name = "Моя тема"
                        editingDark = NXTheme.nexus.prefersDark
                        Haptics.tap()
                    } label: {
                        Text("Сбросить к NEXUS")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 12)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(NXScreenBackground())
            .navigationTitle(seed.mode == .new ? "Новая тема" : "Редактор темы")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Отмена") { dismiss() }
                }
            }
            .alert("NEXUS", isPresented: Binding(get: { notice != nil },
                                                 set: { if !$0 { notice = nil } })) {
                Button("Хорошо", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }
        }
    }

    // MARK: Секции

    private var colorsSection: some View {
        NXSection("Цвета", subtitle: "Меняется только выбранный вариант — светлый или тёмный") {
            NXGroup {
                colorRow("Акцент", keyPath: \.accent)
                NXDivider(leading: 16)
                colorRow("Фон приложения", keyPath: \.background)
                NXDivider(leading: 16)
                colorRow("Карточки", keyPath: \.surface)
                NXDivider(leading: 16)
                colorRow("Входящие сообщения", keyPath: \.bubbleIn)
                NXDivider(leading: 16)
                colorRow("Исходящие сообщения", keyPath: \.bubbleOut)
                NXDivider(leading: 16)
                colorRow("Конец градиента", keyPath: \.bubbleOutEnd)
                NXDivider(leading: 16)
                colorRow("Текст", keyPath: \.text)
                NXDivider(leading: 16)
                outgoingContrastRow
            }
        }
    }

    /// Контраст текста в исходящем пузыре при текущих цветах. Цвет текста
    /// выбирается автоматически по яркости заливки; эта строка показывает,
    /// что именно получится, — «красиво» не значит «читаемо».
    private var outgoingContrastRow: some View {
        let start = currentTone.bubbleOut
        let end = currentTone.bubbleOutEnd
        // Палитра считает цвет текста по середине перехода — проверяем именно
        // его, чтобы показать реальный контраст, а не гипотетический.
        let mid = NXColorMath.mix(start, end, 0.5)
        let text = NXColorMath.readableText(on: mid)
        // Для градиента проверяем оба конца и середину: текст один на весь
        // пузырь и должен читаться в худшей его точке.
        let samples = draft.bubble.gradient
            ? (0...4).map { NXColorMath.mix(start, end, Double($0) / 4) }
            : [start]
        let ratio = samples.map { NXColorMath.contrastRatio($0, text) }.min() ?? 1
        let enough = ratio >= 4.5

        return HStack(alignment: .top, spacing: 7) {
            Image(systemName: enough ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.system(size: 12, weight: .semibold))
            Text(enough
                 ? String(format: "Контраст текста в исходящих: %.1f:1", ratio)
                 : String(format: "Контраст текста в исходящих %.1f:1 — ниже 4.5:1", ratio))
                .font(.system(size: 12))
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
        }
        .foregroundStyle(enough ? NXColor.textSecondary : NXColor.warning)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var shapeSection: some View {
        NXSection("Форма") {
            NXGroup {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Радиус пузырей")
                            .font(NXFont.body)
                            .foregroundStyle(NXColor.text)
                        Spacer()
                        Text("\(Int(draft.bubble.radius))")
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    Slider(value: $draft.bubble.radius, in: 8...28, step: 1)
                        .tint(NXColor.accent)
                }
                .padding(16)

                NXDivider(leading: 16)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Прозрачность входящих")
                            .font(NXFont.body)
                            .foregroundStyle(NXColor.text)
                        Spacer()
                        Text("\(Int(draft.bubble.opacity * 100))%")
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    Slider(value: $draft.bubble.opacity, in: 0.5...1, step: 0.05)
                        .tint(NXColor.accent)
                }
                .padding(16)

                NXDivider(leading: 16)

                Toggle(isOn: $draft.bubble.gradient) {
                    Text("Градиент исходящих")
                        .font(NXFont.body)
                        .foregroundStyle(NXColor.text)
                }
                .tint(NXColor.accent)
                .padding(.horizontal, 16)
                .frame(height: 52)

                NXDivider(leading: 16)

                Toggle(isOn: $draft.bubble.glass) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Стеклянные входящие")
                            .font(NXFont.body)
                            .foregroundStyle(NXColor.text)
                        Text("Материал вместо плотной заливки")
                            .font(.system(size: 11.5))
                            .foregroundStyle(NXColor.textTertiary)
                    }
                }
                .tint(NXColor.accent)
                .padding(.horizontal, 16)
                .frame(height: 58)
            }
        }
    }

    private var typeSection: some View {
        NXSection("Типографика") {
            NXGroup {
                Picker("Шрифт", selection: $draft.typeface) {
                    ForEach(NXThemeTypeface.allCases) { face in
                        Text(face.title).tag(face)
                    }
                }
                .pickerStyle(.segmented)
                .padding(14)
            }
        }
    }

    private var wallpaperSection: some View {
        NXSection("Обои чатов") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(NXChatBackgroundPreset.all) { preset in
                        wallpaperTile(preset)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func wallpaperTile(_ preset: NXChatBackgroundPreset) -> some View {
        let selected = draft.wallpaper == preset.id
        let colors = (editingDark ? preset.dark : preset.light).map { Color(hex: $0) }
        return Button {
            draft.wallpaper = preset.id
            Haptics.tap()
        } label: {
            VStack(spacing: 5) {
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                    .frame(width: 76, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(selected ? NXColor.accent : NXColor.hairline,
                                    lineWidth: selected ? 2 : 1)
                    }

                Text(preset.title)
                    .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? NXColor.accent : NXColor.textTertiary)
            }
        }
        .buttonStyle(.plain)
    }

    private var nameSection: some View {
        NXSection("Название") {
            NXGroup {
                HStack {
                    TextField("Например, «Тихий вечер»", text: $name)
                        .font(NXFont.body)
                        .foregroundStyle(NXColor.text)
                        .onChange(of: name) { _, value in
                            if value.count > 40 {
                                name = String(value.prefix(40))
                            }
                        }

                    Text("\(name.count)/40")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(NXColor.textTertiary)
                }
                .padding(16)
            }
        }
    }

    private func colorRow(_ title: String,
                          keyPath: WritableKeyPath<NXThemeTone, UInt32>) -> some View {
        HStack {
            Text(title)
                .font(NXFont.body)
                .foregroundStyle(NXColor.text)
            Spacer()
            ColorPicker("", selection: colorBinding(keyPath), supportsOpacity: false)
                .labelsHidden()
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private func colorBinding(_ keyPath: WritableKeyPath<NXThemeTone, UInt32>) -> Binding<Color> {
        Binding(
            get: { Color(hex: currentTone[keyPath: keyPath]) },
            set: { newValue in
                guard let hex = newValue.nxHex else { return }
                if editingDark {
                    draft.dark[keyPath: keyPath] = hex
                } else {
                    draft.light[keyPath: keyPath] = hex
                }
            }
        )
    }

    // MARK: Сохранение

    private func save() {
        var theme = draft
        theme.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // display_name может быть длиннее 40 символов, а поле автора в пакете
        // ограничено: обрезаем, иначе сохранение упадёт на ровном месте.
        theme.author = String(session.myName.prefix(40))
        if theme.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            theme.summary = "Своя тема NEXUS."
        }
        if seed.mode == .new || NXThemeCatalog.isBuiltIn(theme.id) {
            theme.id = "custom-" + UUID().uuidString.lowercased()
        }
        do {
            try theme.validate()
            store.saveCustom(theme)
            Haptics.success()
            dismiss()
        } catch {
            notice = error.localizedDescription
            Haptics.error()
        }
    }
}

// MARK: - Обмен темой

struct NXThemeShareView: View {
    let theme: NXTheme

    @Environment(\.dismiss) private var dismiss

    @State private var qr: UIImage?
    @State private var copied = false
    @State private var exporting = false
    @State private var exportDoc: NXThemeDocument?
    @State private var failure: String?

    private var link: URL? {
        NXThemeStore.shared.shareLink(for: theme)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let qr {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 220, height: 220)
                            .padding(12)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    } else {
                        NXIconTile(systemName: "qrcode", tint: NXColor.textSecondary, size: 64)
                            .padding(.top, 12)
                        Text("QR не поместился: тема слишком большая. Отправьте файл.")
                            .font(NXFont.caption)
                            .foregroundStyle(NXColor.textSecondary)
                            .multilineTextAlignment(.center)
                    }

                    Text("Наведите камеру на код или откройте ссылку на другом iPhone — NEXUS покажет предпросмотр и предложит установить тему.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(NXColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)

                    if let link {
                        Text(link.absoluteString)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(NXColor.textTertiary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .padding(.horizontal, 10)

                        Button {
                            UIPasteboard.general.string = link.absoluteString
                            copied = true
                            Haptics.tap()
                        } label: {
                            Label(copied ? "Ссылка скопирована" : "Скопировать ссылку",
                                  systemImage: copied ? "checkmark" : "link")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(NXColor.accent)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(NXColor.accentSoft,
                                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        ShareLink(item: link) {
                            Label("Поделиться ссылкой", systemImage: "square.and.arrow.up")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(NXColor.text)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(NXColor.card,
                                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(NXColor.hairline, lineWidth: 1)
                                }
                        }
                    }

                    Button {
                        exportTheme()
                    } label: {
                        Label("Экспортировать файл", systemImage: "doc.badge.arrow.up")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 16)
                .padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
            .background(NXScreenBackground())
            .navigationTitle("Поделиться темой")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { dismiss() }
                }
            }
            .task {
                qr = makeQR()
            }
            .fileExporter(isPresented: $exporting,
                          document: exportDoc,
                          contentType: .nexusTheme,
                          defaultFilename: theme.name) { result in
                if case .failure(let error) = result {
                    failure = error.localizedDescription
                }
            }
            .alert("Не удалось экспортировать", isPresented: Binding(get: { failure != nil },
                                                                   set: { if !$0 { failure = nil } })) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
        }
    }

    private func exportTheme() {
        do {
            exportDoc = NXThemeDocument(data: try NXThemeStore.shared.encodePackage(theme))
            exporting = true
        } catch {
            failure = error.localizedDescription
        }
    }

    private func makeQR() -> UIImage? {
        guard let link else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        filter.correctionLevel = "L"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Цвет в hex

extension Color {
    /// Цвет пикера → число для пакета темы. Динамические цвета разрешаются
    /// в текущей схеме: редактор всегда показывает тот вариант, который правит.
    var nxHex: UInt32? {
        let ui = UIColor(self)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard ui.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        return NXColorMath.hex(Double(red), Double(green), Double(blue))
    }
}

// MARK: - Тема из ссылки

struct NXThemeImportView: View {
    let theme: NXTheme

    @ObservedObject private var store = NXThemeStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    NXThemeMock(theme: theme, height: 280)

                    VStack(spacing: 5) {
                        Text(theme.name)
                            .font(NXFont.title)
                            .foregroundStyle(NXColor.text)
                        Text("\(theme.author) · \(theme.category.title)")
                            .font(NXFont.caption)
                            .foregroundStyle(NXColor.textSecondary)
                        if !theme.summary.isEmpty {
                            Text(theme.summary)
                                .font(.system(size: 13))
                                .foregroundStyle(NXColor.textSecondary)
                                .multilineTextAlignment(.center)
                                .lineSpacing(2)
                        }
                    }

                    Text("Тема пришла по ссылке. Она не содержит кода и не получает доступ к переписке, ключам или сети.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(NXColor.textTertiary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)

                    Button {
                        let prepared = store.prepareImported(theme)
                        store.saveCustom(prepared)
                        store.pendingImport = nil
                        Haptics.success()
                        dismiss()
                    } label: {
                        Text("Установить тему")
                    }
                    .buttonStyle(NXPrimaryButtonStyle())

                    Button {
                        store.pendingImport = nil
                        dismiss()
                    } label: {
                        Text("Не сейчас")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(NXColor.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, NXMetric.screenPadding)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(NXScreenBackground())
            .navigationTitle("Новая тема")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Закрыть") {
                        store.pendingImport = nil
                        dismiss()
                    }
                }
            }
        }
    }
}
