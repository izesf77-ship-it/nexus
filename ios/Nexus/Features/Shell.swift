//
//  Shell.swift
//  NEXUS
//
//  Нижняя навигация: три вкладки в стеклянной панели. Панель исчезает, когда
//  открыт диалог — в переписке она только мешает.
//

import SwiftUI
import UIKit

enum NXTab: String, CaseIterable, Identifiable {
    case chats, contacts, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chats: return "Чаты"
        case .contacts: return "Контакты"
        case .settings: return "Настройки"
        }
    }

    var icon: String {
        switch self {
        case .chats: return "bubble.left.and.bubble.right"
        case .contacts: return "person.2"
        case .settings: return "slider.horizontal.3"
        }
    }

    var activeIcon: String {
        switch self {
        case .chats: return "bubble.left.and.bubble.right.fill"
        case .contacts: return "person.2.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

/// Диалог сообщает оболочке, что нижнюю панель нужно убрать.
struct NXChatOpenKey: PreferenceKey {
    static var defaultValue: Bool = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct MainShell: View {
    @EnvironmentObject private var session: AppSession
    @ObservedObject private var appearance = NXAppearance.shared

    @State private var tab: NXTab = .chats
    @State private var chatOpen = false

    private var unread: Int {
        session.chats.reduce(0) { $0 + $1.unread }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            NXColor.bg.ignoresSafeArea()

            ZStack {
                ChatsTab()
                    .opacity(tab == .chats ? 1 : 0)
                    .allowsHitTesting(tab == .chats)

                ContactsTab()
                    .opacity(tab == .contacts ? 1 : 0)
                    .allowsHitTesting(tab == .contacts)

                SettingsTab()
                    .opacity(tab == .settings ? 1 : 0)
                    .allowsHitTesting(tab == .settings)
            }

            NXTabBar(selection: $tab, unread: unread)
                .padding(.horizontal, 26)
                .padding(.bottom, 6)
                .opacity(chatOpen ? 0 : 1)
                .offset(y: chatOpen ? 90 : 0)
                .allowsHitTesting(!chatOpen)
                .animation(.spring(response: 0.35, dampingFraction: 0.9), value: chatOpen)
        }
        .onPreferenceChange(NXChatOpenKey.self) { value in
            chatOpen = value
        }
    }
}

struct NXTabBar: View {
    @Binding var selection: NXTab
    let unread: Int

    var body: some View {
        HStack(spacing: 4) {
            ForEach(NXTab.allCases) { item in
                tabButton(item)
            }
        }
        .padding(6)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(NXColor.glassTint.opacity(0.35))
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(
                        LinearGradient(colors: [.white.opacity(0.5), .white.opacity(0.08)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1
                    )
            }
        }
        .shadow(color: Color(hex: 0x0B1020).opacity(0.16), radius: 22, x: 0, y: 10)
    }

    private func tabButton(_ item: NXTab) -> some View {
        let selected = selection == item
        return Button {
            guard selection != item else { return }
            Haptics.tap()
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                selection = item
            }
        } label: {
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: selected ? item.activeIcon : item.icon)
                        .font(.system(size: 18, weight: selected ? .semibold : .regular))
                        .frame(width: 26, height: 22)

                    if item == .chats && unread > 0 {
                        Text(unread > 99 ? "99+" : "\(unread)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 15, minHeight: 15)
                            .background(NXColor.danger, in: Capsule())
                            .offset(x: 9, y: -5)
                    }
                }

                Text(item.title)
                    .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? NXColor.accent : NXColor.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(NXColor.accent.opacity(0.12))
                        .overlay {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(NXColor.accent.opacity(0.16), lineWidth: 1)
                        }
                        .matchedGeometryEffect(id: "tab-selection", in: namespace)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @Namespace private var namespace
}
