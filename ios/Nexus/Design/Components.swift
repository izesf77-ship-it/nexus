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

enum NXOTPTone {
    case normal, error, success, muted
}

/// Шесть ячеек поверх одного прозрачного поля.
///
/// Одно поле — не компромисс, а единственный способ сохранить системное
/// автозаполнение: iOS предлагает код из письма над клавиатурой только полю с
/// `textContentType = .oneTimeCode`, а вставка шести цифр и Backspace работают
/// в нём так же, как в обычном текстовом поле. Ячейки — только отрисовка.
struct NXOTPField: View {
    @Binding var code: String
    var length: Int = 6
    var tone: NXOTPTone = .normal
    var ghost: String = ""
    var isEnabled: Bool = true
    @FocusState.Binding var focused: Bool

    private var digits: [Character] { Array(code.isEmpty ? ghost : code) }
    private var isGhost: Bool { code.isEmpty && !ghost.isEmpty }

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                ForEach(0..<length, id: \.self) { index in
                    cell(at: index)
                }
            }
            .accessibilityHidden(true)

            // Поле растянуто на все ячейки: касание в любом месте попадает в
            // него, а не в декорацию. Текст и каретка прозрачны — рисуют ячейки.
            TextField("", text: normalized)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
                .foregroundStyle(.clear)
                .tint(.clear)
                .opacity(0.02)
                .disabled(!isEnabled)
                .accessibilityLabel("Код подтверждения")
                .accessibilityValue("\(code.count) из \(length) цифр")
                .accessibilityHint("Шесть цифр из письма")
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { if isEnabled { focused = true } }
        .animation(NXMotion.enabled(.spring(response: 0.3, dampingFraction: 0.82)), value: code)
        .animation(NXMotion.enabled(NXMotion.quick), value: tone)
    }

    private var normalized: Binding<String> {
        Binding(
            get: { code },
            set: { raw in
                var value = String(raw.filter { $0.isNumber })
                if value.count > length { value = String(value.prefix(length)) }
                if value != code { code = value }
            }
        )
    }

    private func cell(at index: Int) -> some View {
        let filled = index < digits.count
        let active = focused && isEnabled && index == min(code.count, length - 1) && code.count < length
        let border: Color = {
            switch tone {
            case .error: return NXColor.danger
            case .success: return NXColor.online
            case .muted: return NXColor.hairline
            case .normal: return active ? NXColor.accent : (filled ? NXColor.accent.opacity(0.34) : NXColor.hairline)
            }
        }()

        return ZStack {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(active ? NXColor.card : NXColor.card.opacity(filled ? 1 : 0.72))

            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(border, lineWidth: active || tone != .normal ? 1.8 : 1)

            if filled {
                Text(String(digits[index]))
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(digitColor)
                    .minimumScaleFactor(0.65)
                    .lineLimit(1)
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
            } else if active {
                // Тонкая каретка вместо пустоты: видно, где ждут ввод.
                RoundedRectangle(cornerRadius: 1)
                    .fill(NXColor.accent)
                    .frame(width: 2, height: 24)
                    .opacity(0.9)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 60)
        .shadow(color: active ? NXColor.accent.opacity(0.22) : .clear, radius: 12, y: 4)
        .scaleEffect(active ? 1.02 : 1)
        .animation(NXMotion.enabled(.spring(response: 0.28, dampingFraction: 0.8)), value: active)
    }

    private var digitColor: Color {
        if isGhost { return NXColor.danger.opacity(0.5) }
        switch tone {
        case .error: return NXColor.danger
        case .success: return NXColor.online
        case .muted: return NXColor.textTertiary
        case .normal: return NXColor.text
        }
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
