//
//  RootView.swift
//  NexusAndroid
//
//  Состояния приложения: заставка, вход, список чатов, переписка. Никаких
//  заглушек между ними — переход в чаты возможен только после того, как сервер
//  выдал токен на подписанный этим устройством сертификат.
//

import SwiftUI

struct RootView: View {
    @State var session = Session(baseURL: NexusConfig.apiURL)

    var body: some View {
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
                    ChatsView(session: session)
                }
            }
        }
        .nxThemed()
        .task {
            await session.start()
        }
    }
}

enum NexusConfig {
    /// Тот же стенд, что у iOS-сборки. Адрес зашит в код, а не читается из
    /// окружения: подмена сервера на лету — это ровно то, чего не должно быть
    /// в сборке, которую человек ставит себе на телефон.
    static let apiURL = URL(string: "https://nexus.valhalla.zoomix-one.ru")!
}
