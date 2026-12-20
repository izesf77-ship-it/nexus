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

import SwiftUI
import NexusCore
import NexusCallCore

struct RootView: View {
    @State var session = Session(baseURL: NexusConfig.apiURL)
    @Environment(\.scenePhase) private var scenePhase
    @State var tab = 0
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
                    if let chat = session.openChat {
                        ChatView(session: session, chat: chat)
                    } else {
                        tabs
                    }
                }
            }
            // Звонок живёт поверх любого экрана: входящий виден и в чате, и в
            // ленте, и в списке чатов. Состояние — из общего NXCallService
            // через AndroidCallCenter, второго call flow в оболочке нет.
            NXCallScreen()
        }
        .nxThemed(theme: session.appearance.active)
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
        .onChange(of: displayedPhase) { previous, phase in
            if previous == .signedIn && phase != .signedIn { offeredTheme = nil }
            if phase == .signedIn {
                let preferences = session.appearance
                Task { await preferences.synchronize(session.api) }
            }
            if phase == .signedOut {
                feed = FeedStore()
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
        .onOpenURL { url in
            if url.scheme?.lowercased() == "nexus", url.host?.lowercased() == "theme" {
                offeredTheme = NXAndroidThemeLink.decode(url)
                invalidThemeLink = offeredTheme == nil
            } else {
                Task { await session.handleInvite(url) }
            }
        }
        .task {
            // Bind the current Activity before starting asynchronous keystore work.
            let phaseBinding = $displayedPhase
            session.phaseChanged = { value in phaseBinding.wrappedValue = value }
            displayedPhase = session.phase
            await session.start()
            displayedPhase = session.phase
        }
    }

    var tabs: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case 0:
                    FeedView(session: session, store: feed)
                case 1:
                    ChatsView(session: session, query: $chatQuery, unreadOnly: $unreadOnly)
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
        NXTabBar(selection: $tab, unread: session.chats.filter { !$0.isOfficial && $0.type != "system" }.reduce(0) { $0 + $1.unreadCount },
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
        .background(p.card, in: Capsule())
        .overlay { Capsule().stroke(p.hairline, lineWidth: 1) }
        .shadow(color: Color(hex: 0x0B1020).opacity(0.14), radius: 20, x: 0, y: 8)
        .padding(.horizontal, 18)
        .padding(.bottom, 4)
        .background(p.bg)
    }

    func item(_ index: Int) -> some View {
        let active = selection == index
        return Button {
            // Скрытый жест: три тапа по «Чатам» в коротком окне. Проверка до
            // смены вкладки, поэтому работает и на уже выбранной вкладке;
            // обычный одиночный тап ведёт себя как раньше.
            if index == 1, diagnosticsTaps.registerTap() {
                onOpenDiagnostics()
                return
            }
            AndroidBridge.tapFeedback()
            withAnimation(animations ? .easeOut(duration: 0.18) : nil) { selection = index }
        } label: {
            VStack(spacing: 2) {
                NXTabSymbol(index: index, selected: active)
                    .font(.system(size: 19, weight: active ? .semibold : .regular))
                    .overlay(alignment: .topTrailing) {
                        if index == 1 && unread > 0 {
                            Text(unread > 99 ? "99+" : String(unread))
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(p.danger, in: Capsule())
                                .offset(x: 13, y: -5)
                        }
                    }
                Text(items[index])
                    .font(.system(size: 11, weight: active ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.76)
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

/// Draw the two SF Symbols missing in SkipUI from basic shapes.
struct NXTabSymbol: View {
    let index: Int
    let selected: Bool
    @Environment(\.nx) private var p
    private var ink: Color { selected ? p.accent : p.textSecondary }

    var body: some View {
        ZStack {
            switch index {
            case 0:
                RoundedRectangle(cornerRadius: 3).stroke(ink, lineWidth: 1.7)
                    .frame(width: 19, height: 16)
                VStack(spacing: 2) {
                    HStack(spacing: 2) {
                        RoundedRectangle(cornerRadius: 1).fill(ink).frame(width: 6, height: 6)
                        VStack(spacing: 2) {
                            Capsule().fill(ink).frame(width: 5, height: 1.5)
                            Capsule().fill(ink).frame(width: 5, height: 1.5)
                        }
                    }
                    Capsule().fill(ink).frame(width: 13, height: 1.5)
                }
            case 1:
                RoundedRectangle(cornerRadius: 5).stroke(ink, lineWidth: 1.6)
                    .frame(width: 15, height: 12).offset(x: 3, y: 2)
                Capsule().fill(ink).frame(width: 2, height: 5).rotationEffect(.degrees(-32)).offset(x: 8, y: 8)
                RoundedRectangle(cornerRadius: 6).fill(selected ? ink : p.card)
                    .frame(width: 16, height: 13)
                    .overlay { RoundedRectangle(cornerRadius: 6).stroke(ink, lineWidth: 1.6) }
                    .offset(x: -3, y: -2)
                Capsule().fill(ink).frame(width: 2, height: 5).rotationEffect(.degrees(32)).offset(x: -8, y: 5)
            case 2:
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1).fill(ink).frame(width: 4, height: 20)
                        .rotationEffect(.degrees(Double(i) * 45))
                }
                Circle().fill(ink).frame(width: 16, height: 16)
                Circle().fill(p.card).frame(width: 7, height: 7)
            default:
                Circle().stroke(ink, lineWidth: 1.7).frame(width: 19, height: 19)
                Circle().fill(ink).frame(width: 6, height: 6).offset(y: -3)
                Capsule().fill(ink).frame(width: 12, height: 5).offset(y: 4)
            }
        }.frame(width: 24, height: 22)
    }
}
