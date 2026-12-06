//
//  RootView.swift
//  NexusAndroid
//
//  Три состояния приложения: заставка, вход, чаты. Никаких заглушек между
//  ними — переход в чаты возможен только после того, как сервер выдал токен
//  на подписанный этим устройством сертификат.
//

import SwiftUI

struct RootView: View {
    @State private var session = Session(baseURL: NexusConfig.apiURL)

    var body: some View {
        Group {
            switch session.phase {
            case .launching:
                SplashView()
            case .signedOut:
                LoginView(session: session)
            case .signedIn:
                ChatsView(session: session)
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
