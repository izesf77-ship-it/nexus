"""Check Android accessibility trees from the isolated codex/compare-screens workflow."""
import argparse
from pathlib import Path
import re
import xml.etree.ElementTree as ET


def check_page(directory, page, labels):
    path = directory / f"{page}.xml"
    nodes = list(ET.parse(path).iter("node"))
    previous = -1
    for label in labels:
        # Order matters even when more than one node has the same label.
        for index in range(previous + 1, len(nodes)):
            node = nodes[index]
            if label not in (node.get("text"), node.get("content-desc")):
                continue
            bounds = [int(x) for x in re.findall(r"-?\d+", node.get("bounds", ""))]
            if len(bounds) == 4 and bounds[2] > bounds[0] and bounds[3] > bounds[1]:
                previous = index
                break
        else:
            raise SystemExit(f"{path.name}: missing, collapsed or out of order: {label!r}")
    return len(labels)


def check_composer(directory):
    def labels(page):
        return {n.get("content-desc") or n.get("text") for n in
                ET.parse(directory / f"{page}.xml").iter("node")}

    if "Отправить" in labels(17):
        raise SystemExit("Empty composer exposes send")
    if {"Голосовое сообщение", "Видеосообщение"} & labels("panel"):
        raise SystemExit("Recording controls still visible beside a text draft")
    print("PASS: empty composer and draft expose distinct controls")


def check_chat_geometry(directory):
    def positions(page, pattern):
        result = []
        for node in ET.parse(directory / f"{page}.xml").iter("node"):
            if re.fullmatch(pattern, node.get("text", "")):
                result.append(tuple(map(int, re.findall(r"-?\d+", node.get("bounds", "")))))
        if not result or any(len(rect) != 4 for rect in result):
            raise SystemExit(f"{page}: no valid bounds for {pattern}")
        return result

    # Same font, same device and same hint. A fixed-height Material field used
    # to crop the bottom third of the chat search text but not contact search.
    hint = "Имя или @username"
    heights = []
    for page in [9, 18]:
        x, y, right, bottom = positions(page, hint)[0]
        heights.append(bottom - y)
    if min(heights) <= 0 or abs(heights[0] - heights[1]) > 2:
        raise SystemExit(f"Search hint clipping: chats/contacts {heights}")

    for page in ["panel", 17]:
        dates = positions(page, r"\d{1,2}:\d{2}")
        if len(dates) != 2:
            raise SystemExit(f"{page}: expected two timestamps")
        for text, stamp in zip(["Привет! Встретимся.*", "Давай у входа.*"], dates):
            left, top, right, bottom = positions(page, text)[0]
            x, y, end, lower = stamp
            if not (left < right <= x < end and top < lower and y < bottom):
                raise SystemExit(f"{page}: timestamp overlaps text or wraps below {text}")
    print(f"PASS: chat/contact search hint heights {heights} px, four inline timestamps")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="Extracted emulator-smoke artifact, build 33 or later")
    parser.add_argument("--build", type=int, default=36,
                        help="Expected build number (33 and 35 use earlier test scenes)")
    args = parser.parse_args()
    pages = {
        "panel": ["Назад", "Аудиозвонок", "Видеозвонок", "Действия с чатом",
                  "Фото", "Камера", "Файл", "Стикеры", "Прикрепить", "Отправить"],
        0: ["Закрыть", "Александра Крылова", "2 непрочитанных", "Открыть чат"],
        1: ["Отмена", "Публикация", "Опубликовать", "Новая публикация", "Фото", "Видео"],
        3: ["1 / 2", "Маршрут встречи.txt", "Карта.txt", "Встреча в субботу", "Отправить"],
        6: ["1 / 2", "Фото.jpg", "Встреча.mp4", "Встреча в субботу", "Отправить"],
        7: ["2 / 2", "Встреча.mp4", "Встреча в субботу", "Отправить"],
        9: ["Контакты", "Создать чат или группу", "Только непрочитанные",
            "Открыть Избранное", "Александра Крылова", "Команда разработки",
            "Новости", "Чаты", "Настройки", "Профиль"],
        10: ["АККАУНТ", "Профиль", "Email", "Ограничения", "ВНЕШНИЙ ВИД",
             "Темы и оформление", "Размер текста", "Меньше", "Стандарт", "Больше", "Фон чатов"],
        11: ["Показать QR-код профиля", "Изменить профиль", "Как вас видят другие",
             "Ключ восстановления", "Устройства", "Email", "О NEXUS"],
        12: ["Другая реакция", "Ответить", "Копировать", "Переслать", "Изменить", "Удалить", "Отмена"],
        13: ["Повторить", "Прикрепить", "Встреча в субботу", "Отправить"],
        14: ["Начните разговор", "Прикрепить", "Отправить"],
        15: ["Новая тема", "Установить тему", "Не сейчас"],
        16: ["Поделиться темой", "QR-код темы", "Скопировать ссылку", "Поделиться ссылкой"],
    }
    if args.build >= 35:
        pages.update({
            17: ["Прикрепить", "Стикеры", "Видеосообщение", "Сообщение", "Эмодзи", "Голосовое сообщение"],
            18: ["Контакты", "Закрыть", "Имя или @username", "Люди в диалогах",
                 "Александра Крылова", "@alexandra", "Роман Волков", "@roman"],
            19: ["Профиль", "Отмена", "Нажмите на фото, чтобы изменить", "Имя", "Username", "О себе", "Сохранить"],
            20: ["Отмена", "Новая группа", "Создать", "Кого добавить", "Название группы",
                 "Александра Крылова", "Роман Волков"],
            21: ["Темы", "Назад", "Действия с темами", "Светлая", "Тёмная", "Система",
                 "Название, автор или стиль", "Все", "КАТАЛОГ", "NEXUS"],
            "theme-menu": ["Создать тему", "Импортировать файл", "Экспортировать текущую", "Отмена"],
            "draft": ["Оформление", "Моя тема", "Применить", "Сбросить", "Редактор темы", "Создать копию", "Шрифт"],
            22: ["Назад", "Шаг 2 из 2", "Подтвердите почту", "Изменить адрес почты",
                 "Код отправлен на", "test@example.org", "Шестизначный код из письма", "Введите код из письма"],
            23: ["Входящий звонок", "Александра Крылова", "Отклонить", "Ответить"],
            24: ["Александра Крылова", "01:32", "Микрофон", "Телефон", "Завершить"],
            25: ["Email", "test@example.org", "Подтверждён", "Новый адрес", "you@example.com", "Отправить код"],
            26: ["Ограничения", "Новый аккаунт", "Что это значит на практике",
                 "Сообщений в минуту", "Новых диалогов в сутки", "Жалоб в сутки"],
        })
        pages["panel"].insert(-1, "Эмодзи")
        check_composer(args.directory)
    if args.build >= 36:
        check_chat_geometry(args.directory)
    count = sum(check_page(args.directory, page, labels) for page, labels in pages.items())
    print(f"PASS: {count} labels in order with non-empty bounds across {len(pages)} emulator screens")


if __name__ == "__main__":
    main()
