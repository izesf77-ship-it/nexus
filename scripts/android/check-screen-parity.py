"""Cross-check user-facing Swift strings. Layout and runtime bounds are tested separately."""
from pathlib import Path
import re

root = Path(__file__).resolve().parents[2]
ios = root / "ios/Nexus/Features"
android = root / "Sources/NexusAndroid"


def labels(base, files):
    return [label for file in files.split() for label in
            re.findall(r'"([^"\n]+)"', (base / (file + ".swift")).read_text())]


def shared(left, right, expected, ordered=False):
    for base, files in [(ios, left), (android, right)]:
        actual = labels(base, files)
        start = 0
        for label in expected:
            if label not in actual[start:]:
                raise SystemExit(f"{base.name}/{files}: missing or out of order: {label}")
            if ordered:
                start = actual.index(label, start) + 1
    return len(expected)


checks = [
    shared("Chat", "ChatView AndroidVoice",
           ["Прикрепить", "Стикеры", "Видеосообщение", "Клавиатура", "Эмодзи", "Голосовое сообщение"], True),
    shared("Themes", "ThemeEditor",
           ["Создать тему", "Импортировать файл", "Экспортировать текущую", "Вернуть оформление NEXUS"], True),
    shared("Themes", "ThemeEditor", ["Светлая", "Тёмная", "Система", "Название, автор или стиль"]),
    shared("Contacts", "SettingsView", ["Контакты", "Имя или @username", "Люди в диалогах",
                                        "Ищем в NEXUS…", "Найдено в NEXUS", "Пока никого"]),
    shared("Groups", "NewChatView", ["Отмена", "Создать", "Название группы", "Кого добавить"]),
    shared("EmailSettings", "AccountScreens", ["Email", "Новый адрес", "Отправить код", "Подтвердить"]),
    shared("Restrictions", "PrivacyScreens",
           ["Новый аккаунт", "Что это значит на практике", "Апелляция отправлена", "Отправить апелляцию"]),
    shared("Calls/CallScreens", "AndroidCallScreen",
           ["Отклонить", "Ответить", "Завершить", "Повернуть", "Длительность звонка", "Повторить"]),
]
print(f"PASS: {sum(checks)} iOS/Android labels, including composer and theme action order")

# Android builds have NexusCore. SkipFuseUI currently lacks View.contentShape(_:).
for path in android.glob("*.swift"):
    source = re.sub(r"#if !canImport\(NexusCore\).*?#endif", "", path.read_text(), flags=re.S)
    if ".contentShape(" in source:
        raise SystemExit(f"{path.name}: contentShape is unavailable in the Android build")
print("PASS: no unguarded iOS-only contentShape modifiers")
