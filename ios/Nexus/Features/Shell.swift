//
//  Shell.swift
//  NEXUS
//
//  Нижняя навигация: четыре вкладки в стеклянной панели. Новости стоят
//  первой — публичная лента это вход в приложение, а не приложение внутри
//  приложения. Контакты больше не отдельная вкладка: они открываются из
//  списка чатов, где им и место (там же поиск по username).
//  Панель исчезает, когда открыт диалог — в переписке она только мешает.
//

import SwiftUI
import UIKit

enum NXTab: String, CaseIterable, Identifiable {
    case news, chats, settings, profile

    var id: String { rawValue }

    var title: String {
        switch self {
        case .news: return "Новости"
        case .chats: return "Чаты"
        case .settings: return "Настройки"
        case .profile: return "Профиль"
        }
    }

    var icon: String {
        switch self {
        case .news: return "newspaper"
        case .chats: return "bubble.left.and.bubble.right"
        case .settings: return "gearshape"
        case .profile: return "person.crop.circle"
        }
    }

    var activeIcon: String {
        switch self {
        case .news: return "newspaper.fill"
        case .chats: return "bubble.left.and.bubble.right.fill"
        case .settings: return "gearshape.fill"
        case .profile: return "person.crop.circle.fill"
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

    @State private var tab: NXTab = .news
    @State private var chatOpen = false
    /// Скрытый экран «Диагностика»: открывается только тройным тапом по
    /// вкладке «Чаты» (см. NXTabBar), в обычной навигации его нет.
    @State private var showDiagnostics = false

    private var unread: Int {
        // The official channel is temporarily hidden from the UI; its unread
        // count must not leak into the chat tab badge.
        session.chats.filter { !$0.official }.reduce(0) { $0 + $1.unread }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            NXColor.bg.ignoresSafeArea()

            ZStack {
                FeedTab()
                    .opacity(tab == .news ? 1 : 0)
                    .allowsHitTesting(tab == .news)

                ChatsTab()
                    .opacity(tab == .chats ? 1 : 0)
                    .allowsHitTesting(tab == .chats)

                SettingsTab()
                    .opacity(tab == .settings ? 1 : 0)
                    .allowsHitTesting(tab == .settings)

                ProfileTab()
                    .opacity(tab == .profile ? 1 : 0)
                    .allowsHitTesting(tab == .profile)
            }

            NXTabBar(selection: $tab, unread: unread,
                     onOpenDiagnostics: { showDiagnostics = true })
                .padding(.horizontal, 18)
                .padding(.bottom, 4)
                .opacity(chatOpen ? 0 : 1)
                .offset(y: chatOpen ? 90 : 0)
                .allowsHitTesting(!chatOpen)
                .animation(NXMotion.enabled(.spring(response: 0.35, dampingFraction: 0.9)), value: chatOpen)
        }
        .onPreferenceChange(NXChatOpenKey.self) { value in
            chatOpen = value
        }
        .fullScreenCover(isPresented: $showDiagnostics) {
            DiagnosticsScreen()
        }
        // Ссылка-приглашение всегда ведёт в чаты: человек ждёт диалог,
        // а не ленту новостей.
        .onChange(of: session.pendingChat?.id) { _, _ in
            if session.pendingChat != nil { tab = .chats }
        }
        .task {
            await session.consumePendingInvite()
        }
    }
}

/// Профиль как вкладка. ProfileView писался как экран внутри стека
/// настроек, поэтому здесь ему даётся собственный NavigationStack и
/// заголовок в стиле остальных вкладок.
struct ProfileTab: View {
    var body: some View {
        NavigationStack {
            ProfileView()
                .toolbar(.hidden, for: .navigationBar)
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        Spacer(minLength: 0)
                        Text("Профиль")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(NXColor.text)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, NXMetric.screenPadding)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                    .background(.ultraThinMaterial)
                }
        }
    }
}

struct NXTabBar: View {
    @Binding var selection: NXTab
    let unread: Int
    /// Тройной тап по «Чатам» открывает скрытую «Диагностику».
    var onOpenDiagnostics: () -> Void = {}

    @Namespace private var namespace
    @State private var diagnosticsTaps = NexusTripleTapDetector()

    var body: some View {
        HStack(spacing: 2) {
            ForEach(NXTab.allCases) { item in
                tabButton(item)
            }
        }
        .padding(5)
        .background {
            ZStack {
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                Capsule(style: .continuous)
                    .fill(NXColor.glassTint.opacity(0.3))
                Capsule(style: .continuous)
                    .stroke(
                        LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.06)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1
                    )
            }
        }
        .shadow(color: Color(hex: 0x0B1020).opacity(0.14), radius: 20, x: 0, y: 8)
    }

    private func tabButton(_ item: NXTab) -> some View {
        let selected = selection == item
        return Button {
            // Скрытый жест: три тапа по вкладке «Чаты» в коротком окне. Работает
            // и когда вкладка уже выбрана (обычный одиночный тап по выбранной
            // вкладке по-прежнему ничего не делает). Проверка стоит ДО guard,
            // иначе повторные тапы по активной вкладке не доходили бы сюда.
            if item == .chats, diagnosticsTaps.registerTap() {
                Haptics.tap()
                onOpenDiagnostics()
                return
            }
            guard selection != item else { return }
            Haptics.tap()
            withAnimation(NXMotion.enabled(.spring(response: 0.32, dampingFraction: 0.86))) {
                selection = item
            }
        } label: {
            VStack(spacing: 2) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: selected ? item.activeIcon : item.icon)
                        .font(.system(size: 17.5, weight: selected ? .semibold : .regular))
                        .frame(width: 26, height: 21)

                    if item == .chats && unread > 0 {
                        Text(unread > 99 ? "99+" : "\(unread)")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 14, minHeight: 14)
                            .background(NXColor.danger, in: Capsule())
                            .offset(x: 9, y: -5)
                    }
                }

                Text(item.title)
                    .font(.system(size: 9.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? NXColor.accent : NXColor.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background {
                if selected {
                    Capsule(style: .continuous)
                        .fill(NXColor.accentSoft)
                        .overlay {
                            Capsule(style: .continuous)
                                .stroke(NXColor.accent.opacity(0.12), lineWidth: 1)
                        }
                        .matchedGeometryEffect(id: "tab-selection", in: namespace)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
