# iOS Architecture

Структура: ios/Nexus/{App,Core,Crypto,Features,Resources}, ios/Tests.
SwiftUI + MVVM (AppSession/ViewModels), APIClient actor, CryptoBridge над C ABI.
XcodeGen project.yml, iOS 17, bundle chat.nexus.app, unsigned build settings.

Публичная лента: `Core/FeedAPI.swift` (wire-типы), `Core/FeedStore.swift`
(`@MainActor` состояние ленты), `Features/Feed.swift` и
`Features/FeedScreens.swift` (экраны). Оболочка — четыре вкладки: Новости,
Чаты, Настройки, Профиль; контакты открываются из шапки чатов.
Граница с E2EE — в [`FEED.md`](FEED.md).
