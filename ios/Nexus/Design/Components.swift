//
//  Components.swift
//  NEXUS
//
//  Составные элементы интерфейса, которые повторяются на нескольких экранах.
//  Базовые токены и одиночные контролы живут в NexusTheme.swift; здесь —
//  группы строк, статусы, заголовки листов и поле кода.
//

import SwiftUI
import UIKit

// MARK: - Группы

/// Карточка-контейнер для набора строк. Разделители добавляет вызывающий:
/// только он знает, где строка последняя.
struct NXGroup<Content: View>: View {
    @ViewBuilder var content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(NXColor.card, in: RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NXMetric.cardRadius, style: .continuous)
                .stroke(NXColor.hairline, lineWidth: 1)
        }
    }
}

/// Заголовок раздела плюс его содержимое с одинаковым вертикальным ритмом.
struct NXSection<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: Content

    init(_ title: String,
         subtitle: String? = nil,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NXSectionHeader(title: title)

            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(NXColor.textTertiary)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 2)
            }

            content
        }
    }
}

// MARK: - Фон экрана

/// Мягкий верхний градиент: фон перестаёт быть плоским, но не спорит
/// с содержимым и не выглядит декоративным пятном.
struct NXScreenBackground: View {
    var tint: Color = NXColor.accent

    var body: some View {
        ZStack {
            NXColor.bg
            LinearGradient(colors: [tint.opacity(0.055), .clear],
                           startPoint: .top,
                           endPoint: .center)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Статусы

struct NXStatusDot: View {
    let color: Color
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(NXColor.textSecondary)
        }
    }
}

struct NXTag: View {
    let text: String
    var color: Color = NXColor.accent

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.11), in: Capsule())
    }
}

struct NXStat: View {
    let value: String
    let title: String

    var body: some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(NXColor.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 13)
    }
}

// MARK: - Заголовок листа

struct NXSheetTitle: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(NXColor.text)
            if let subtitle {
                Text(subtitle)
                    .font(NXFont.caption)
                    .foregroundStyle(NXColor.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Код из письма

/// Шесть отдельных ячеек поверх одного скрытого поля. Так работает
/// автозаполнение кода из письма, но выглядит это как нормальный ввод,
/// а не как строка моноширинного текста.
struct NXCodeField: View {
    @Binding var code: String
    var length: Int = 6

    @FocusState private var focused: Bool

    private var digits: [Character] { Array(code) }

    var body: some View {
        ZStack {
            TextField("", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .focused($focused)
                .frame(width: 1, height: 1)
                .opacity(0.01)

            HStack(spacing: 8) {
                ForEach(0..<length, id: \.self) { index in
                    cell(at: index)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onChange(of: code) { _, value in
            let clean = value.filter { $0.isNumber }
            if clean != value || clean.count > length {
                code = String(clean.prefix(length))
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                focused = true
            }
        }
    }

    private func cell(at index: Int) -> some View {
        let filled = index < digits.count
        let active = focused && index == min(digits.count, length - 1)

        return Text(filled ? String(digits[index]) : "")
            .font(.system(size: 24, weight: .semibold, design: .rounded))
            .foregroundStyle(NXColor.text)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(NXColor.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(active ? NXColor.accent : (filled ? NXColor.accent.opacity(0.3) : NXColor.hairline),
                            lineWidth: active ? 1.8 : 1)
            }
            .animation(NXMotion.enabled(NXMotion.quick), value: filled)
            .animation(NXMotion.enabled(NXMotion.quick), value: active)
    }
}

// MARK: - Плавное появление

/// Появление содержимого с учётом Reduce Motion. Используется на экранах,
/// где важен первый кадр: список, шапка профиля, ключ.
struct NXAppear: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 8)
            .onAppear {
                guard !shown else { return }
                if reduceMotion || !NXSettings.animations {
                    shown = true
                } else {
                    withAnimation(.easeOut(duration: 0.35)) { shown = true }
                }
            }
    }
}

extension View {
    func nxAppear() -> some View {
        modifier(NXAppear())
    }
}
