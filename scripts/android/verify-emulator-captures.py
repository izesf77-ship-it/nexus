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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="Extracted emulator-smoke artifact, build 33 or later")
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
    count = sum(check_page(args.directory, page, labels) for page, labels in pages.items())
    print(f"PASS: {count} labels in order with non-empty bounds across {len(pages)} emulator screens")


if __name__ == "__main__":
    main()
