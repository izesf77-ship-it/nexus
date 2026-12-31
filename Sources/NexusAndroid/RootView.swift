//
//  RootView.swift
//  NexusAndroid
//
//  Состояния приложения: заставка, вход, четыре вкладки и переписка. Никаких
//  заглушек между ними — переход в чаты возможен только после того, как сервер
//  выдал токен на подписанный этим устройством сертификат.
//
//  Ссылки nexus://u/<username> и https://…/u/<username> приходят сюда через
//  onOpenURL: Android отдаёт их активности, SkipUI — в SwiftUI.
//

import Foundation
import SwiftUI
import NexusCore
import NexusCallCore

@MainActor enum NXPushTap {
    static var pending: String?
    static var deliver: ((String) -> Void)?
    static func receive(_ route: String) {
        if let deliver { deliver(route) } else { pending = route }
    }
}

struct RootView: View {
    @State private var pushRoute: String?
    @State private var pushMessage: String?
    // The Activity can be recreated while the keystore is being read.
    // Share one restore operation and one connection across root views.
    private static let appSession = Session(baseURL: URL(string: "http://127.0.0.1:1")!)
    @State var session = RootView.appSession
    @Environment(\.scenePhase) private var scenePhase
    @State private var displayedChat: APIChat?
    @State var tab = 1
    @State private var localQuery = ""
    @State private var chatQuery = ""
    @State private var unreadOnly = false
    @State private var offeredTheme: NXTheme?
    @State private var invalidThemeLink = false
    @State private var displayedPhase: Session.Phase = .launching
    /// Скрытый экран «Диагностика»: только тройной тап по вкладке «Чаты».
    @State var showDiagnostics = false

    /// Лента живёт в оболочке, а не в самой вкладке: переключение на чаты и
    /// обратно не должно стирать загруженные страницы и позицию в списке.
    @State var feed = FeedStore()

    var body: some View {
        ZStack {
            Group {
                switch displayedPhase {
                case .launching:
                    SplashView()
                case .signedOut:
                    LoginView(session: session)
                case .signedIn:
                    if let chat = displayedChat {
                        ChatView(pushMessage: $pushMessage, session: session, chat: chat).id(chat.id)
                    } else if let route = pushRoute,
                              let target = route.split(separator: "\n").first,
                              session.inbox.contains(where: { $0.id == String(target) }) {
                        // Cold notification launch. Avoid mounting the feed and
                        // its network requests for a single frame before chat.
                        ProgressView()
                    } else {
                        tabs
                    }
                }
            }
            // Звонок живёт поверх любого экрана: входящий виден и в чате, и в
            // ленте, и в списке чатов. Состояние — из общего NXCallService
            // через AndroidCallCenter, второго call flow в оболочке нет.
            if displayedPhase == .signedIn { NXCallScreen() }
        }
        .nxThemed(theme: session.appearance.active)
        .overlay {
            if displayedPhase == .signedIn && scenePhase == .active { NXDailyNotice(store:session.daily) }
        }
        .task(id: scenePhase == .active && session.phase == .signedIn ? session.me?.id : nil) {
            if scenePhase == .active, session.phase == .signedIn, let owner = session.me?.id {
                await session.runDaily(owner)
            }
        }
        .task(id: displayedPhase == .signedIn ? pushRoute : nil) {
            guard displayedPhase == .signedIn, let route = pushRoute else { return }
            await openNotification(route)
        }
        .task(id: scenePhase == .active && session.phase == .signedIn ? session.me?.id : nil) {
            if scenePhase == .active && session.phase == .signedIn { await session.maintainPush() }
        }
        .task(id: scenePhase == .active && session.phase == .signedIn ? session.me?.id : nil) {
            guard scenePhase == .active, session.phase == .signedIn, let owner = session.me?.id else { return }
            await session.presenceEvents.run(api: session.api, owner: owner)
        }
        .task(id: scenePhase == .active && session.phase == .signedIn ? session.me?.id : nil) {
            guard scenePhase == .active, !Task.isCancelled else { return }
            await session.replenishKeyPackages()
        }
        .onChange(of: displayedPhase) { (previous: Session.Phase, phase: Session.Phase) in
            if previous == .signedIn && phase != .signedIn { offeredTheme = nil }
            if phase == .signedIn {
                let preferences = session.appearance
                Task { await preferences.synchronize(session.api) }
            }
            if phase == .signedOut {
                pushRoute = nil
                pushMessage = nil
                feed = FeedStore()
                localQuery = ""
                chatQuery = ""
                unreadOnly = false
                tab = 0
                showDiagnostics = false
            }
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsScreen(onClose: { showDiagnostics = false })
        }
        .sheet(item: Binding(get: { displayedPhase == .signedIn ? offeredTheme : nil },
                             set: { offeredTheme = $0 })) { theme in
            NXThemeImportView(session: session, theme: theme) { if offeredTheme?.id == theme.id { offeredTheme = nil } }
                .id(theme.id)
        }
        .alert("Не удалось открыть тему", isPresented: $invalidThemeLink) {
            Button("Закрыть", role: .cancel) {}
        } message: { Text("Проверьте ссылку или попросите отправить тему файлом.") }
        .onOpenURL(perform: { url in
            if url.scheme?.lowercased() == "nexus", url.host?.lowercased() == "theme" {
                offeredTheme = NXAndroidThemeLink.decode(url)
                invalidThemeLink = offeredTheme == nil
            } else {
                Task { await session.handleInvite(url) }
            }
        })
        .task {
            // Bind the current Activity before starting asynchronous keystore work.
            // Root navigation needs an explicit state binding across the
            // native Swift / Compose bridge, just like authentication.
            bindChatRoute()
            let tap = $pushRoute
            NXPushTap.deliver = { tap.wrappedValue = $0 }
            if let route = NXPushTap.pending {
                NXPushTap.pending = nil
                pushRoute = route
            }
            let phaseBinding = $displayedPhase
            session.phaseChanged = { value in phaseBinding.wrappedValue = value }
            displayedPhase = session.phase
            // Restoration belongs to the process, not to this Activity's task.
            if session.phase == .launching {
                let current = session
                Task { @MainActor in current.seedNavigationFixture() }
            }
        }
    }

    @MainActor private func openNotification(_ route: String) async {
        let parts = route.components(separatedBy: "\n")
        guard parts.count == 2, !parts[0].isEmpty, let owner = session.me?.id else {
            if pushRoute == route { pushRoute = nil }
            return
        }
        let id = parts[0]
        tab = 1
        showDiagnostics = false
        offeredTheme = nil
        if !session.chats.contains(where: { $0.id == id }) { await session.reloadChats() }
        guard !Task.isCancelled, session.phase == .signedIn, owner == session.me?.id,
              pushRoute == route else { return }
        guard let target = session.chats.first(where: { $0.id == id && $0.isInboxChat }) else {
            pushRoute = nil
            session.error = "Не удалось открыть чат из уведомления"
            return
        }
        if session.openChat?.id != id {
            if session.openChat != nil { session.closeChat() }
            await session.open(target)
        } else if !parts[1].isEmpty && !session.messages.contains(where: { $0.id == parts[1] }) {
            await session.loadMessages(for: target)
        }
        guard !Task.isCancelled, session.openChat?.id == id, owner == session.me?.id else { return }
        if !parts[1].isEmpty && !session.messages.contains(where: { $0.id == parts[1] }) && session.earlierCursor != nil {
            for _ in 0..<8 {
                guard !Task.isCancelled, pushRoute == route, session.openChat?.id == id,
                      owner == session.me?.id, let cursor = session.earlierCursor else { break }
                await session.loadEarlier(target)
                if cursor == session.earlierCursor || session.messages.contains(where: { $0.id == parts[1] }) { break }
            }
        }
        guard !Task.isCancelled, pushRoute == route else { return }
        pushRoute = nil
        if session.openChat?.id == id && owner == session.me?.id && session.messages.contains(where: { $0.id == parts[1] }) {
            pushMessage = parts[1]
        }
    }

    private func bindChatRoute() {
        let route = $displayedChat
        session.chatChanged = { value in route.wrappedValue = value }
        displayedChat = session.openChat
    }

    var tabs: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch tab {
                case 0:
                    FeedView(session: session, store: feed)
                case 1:
                    ChatsView(session: session, query: $chatQuery, localQuery: $localQuery, unreadOnly: $unreadOnly) { id, message in
                        guard session.inbox.contains(where: { $0.id == id }) else { return }
                        pushRoute = id + "\n" + message
                    }
                case 2:
                    NXSettingsScreen(session: session, embedded: true) { tab = 3 }
                default:
                    ProfileView(session: session)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            tabBar
        }
        .task {
            await session.consumePendingInvite()
        }
    }

    var tabBar: some View {
        NXTabBar(selection: $tab, unread: session.unreadTotal,
                 onOpenDiagnostics: { showDiagnostics = true })
    }
}

struct NXTabBar: View {
    @AppStorage("nexus.animations") private var animations = true
    @Binding var selection: Int
    let unread: Int
    /// Тройной тап по «Чатам» (index 1) открывает скрытую «Диагностику».
    var onOpenDiagnostics: () -> Void = {}
    @Environment(\.nx) var p
    @State var diagnosticsTaps = NexusTripleTapDetector()

    private let items = ["Новости", "Чаты", "Настройки", "Профиль"]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<items.count, id: \.self) { index in
                item(index)
            }
        }
        .padding(5)
        .background(p.card.opacity(0.96), in: Capsule())
        .overlay {
            Capsule().stroke(LinearGradient(colors: [Color.white.opacity(0.45), Color.white.opacity(0.06)],
                                            startPoint: .top, endPoint: .bottom), lineWidth: 1)
        }
        .shadow(color: Color(hex: 0x0B1020).opacity(0.14), radius: 20, x: 0, y: 8)
        .padding(.horizontal, 18)
        .padding(.bottom, 4)

    }

    func item(_ index: Int) -> some View {
        let active = selection == index
        return Button {
            // Скрытый жест: три тапа по «Чатам» в коротком окне. Проверка до
            // смены вкладки, поэтому работает и на уже выбранной вкладке;
            // обычный одиночный тап ведёт себя как раньше.
            if index == 1, diagnosticsTaps.registerTap() {
                AndroidBridge.tapFeedback()
                onOpenDiagnostics()
                return
            }
            guard selection != index else { return }
            AndroidBridge.tapFeedback()
            withAnimation(animations ? .spring(response: 0.32, dampingFraction: 0.86) : nil) { selection = index }
        } label: {
            VStack(spacing: 2) {
                NXTabSymbol(index: index, selected: active)
                    .overlay(alignment: .topTrailing) {
                        if index == 1 && unread > 0 {
                            Text(unread > 99 ? "99+" : String(unread))
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 14, minHeight: 14)
                                .background(p.danger, in: Capsule())
                                .offset(x: 9, y: -5)
                        }
                    }
                Text(items[index])
                    .font(.system(size: 9.5, weight: active ? .semibold : .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(active ? p.accent : p.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(active ? p.accentSoft : Color.clear, in: Capsule())
            .overlay { Capsule().stroke(active ? p.accent.opacity(0.12) : Color.clear, lineWidth: 1) }
        }
        .buttonStyle(.plain)
    }
}

enum NexusConfig {
    /// Тот же стенд, что у iOS-сборки. Адрес зашит в код, а не читается из
    /// окружения: подмена сервера на лету — это ровно то, чего не должно быть
    /// в сборке, которую человек ставит себе на телефон.
    static let apiURL = URL(string: "https://nexus.valhalla.zoomix-one.ru")!
}

struct NXTabSymbol: View {
    let index: Int
    let selected: Bool

    private var symbol: String {
        switch index {
        case 0: return selected ? "nx.news.fill" : "nx.news"
        case 1: return selected ? "nx.chats.fill" : "nx.chats"
        case 2: return selected ? "nx.gear.fill" : "nx.gear"
        default: return selected ? "nx.profile.fill" : "nx.profile"
        }
    }

    var body: some View {
        Image(systemName: symbol).font(.system(size: 17.5, weight: selected ? .semibold : .regular))
            .frame(width: 26, height: 21)
    }
}
