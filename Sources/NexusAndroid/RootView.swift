//
//  RootView.swift
//  NexusAndroid
//
//  Состояния приложения: заставка, вход, три вкладки и переписка. Никаких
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
    @State var tab = 0
    /// Скрытый экран «Диагностика»: только тройной тап по вкладке «Чаты».
    @State var showDiagnostics = false

    /// Лента живёт в оболочке, а не в самой вкладке: переключение на чаты и
    /// обратно не должно стирать загруженные страницы и позицию в списке.
    @State var feed = FeedStore()

    var body: some View {
        ZStack {
            Group {
                switch session.phase {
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
        .nxThemed()
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsScreen(onClose: { showDiagnostics = false })
        }
        .onOpenURL { url in
            Task { await session.handleInvite(url) }
        }
        .task {
            await session.start()
        }
    }

    var tabs: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case 0:
                    FeedView(session: session, store: feed)
                case 1:
                    ChatsView(session: session)
                case 2:
                    ChannelView(session: session)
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
        NXTabBar(selection: $tab, onOpenDiagnostics: { showDiagnostics = true })
            .nxThemed()
    }
}

struct NXTabBar: View {
    @Binding var selection: Int
    /// Тройной тап по «Чатам» (index 1) открывает скрытую «Диагностику».
    var onOpenDiagnostics: () -> Void = {}
    @Environment(\.nx) var p
    @State private var diagnosticsTaps = NexusTripleTapDetector()

    private let items: [(icon: String, title: String)] = [
        ("newspaper", "Лента"),
        ("bubble.left.and.bubble.right", "Чаты"),
        ("megaphone", "Канал"),
        ("person.crop.circle", "Профиль"),
    ]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<items.count, id: \.self) { index in
                item(index)
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(p.card)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(p.hairline)
                .frame(height: 1)
        }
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
            selection = index
        } label: {
            VStack(spacing: 3) {
                Image(systemName: items[index].icon)
                    .font(.system(size: 19, weight: active ? .semibold : .regular))
                Text(items[index].title)
                    .font(.system(size: 10.5, weight: active ? .semibold : .regular))
            }
            .foregroundStyle(active ? p.accent : p.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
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
