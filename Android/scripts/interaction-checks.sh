# Extra, read-only navigation checks against the isolated offline fixture.
sleep 8
capture news 'Проверка видео со звуком'
if [[ "$ROUTE" == profile ]]; then
    navigate news Профиль account 'Изменить профиль'
else
if [[ "$ROUTE" == menu ]]; then
    navigate news Чаты inbox 'Только непрочитанные'
    navigate inbox 'Александра Крылова' direct 'Действия с чатом'
else
navigate news Поиск feedSearch 'Публикации, люди'
navigate feedSearch Закрыть news1 'Добавлены'
navigate news1 Закладки bookmarks 'Закрыть'
navigate bookmarks Закрыть news2 'Добавлены'
navigate news2 'Новая публикация' compose 'Опубликовать'
navigate compose Отмена news3 'Добавлены'
navigate news3 Чаты inbox 'Только непрочитанные'
navigate inbox 'Только непрочитанные' unread 'Показать все чаты'
if grep -Fq 'Роман Волков' "$OUT/unread.xml"; then fail 'Read conversation not filtered';fi
navigate unread 'Показать все чаты' all 'Роман Волков'
navigate all 'Создать чат или группу' create 'Новая группа'
navigate create 'Новый чат' newchat 'Закрыть'
navigate newchat Закрыть all2 'Только непрочитанные'
navigate all2 Контакты contacts 'Закрыть'
navigate contacts Закрыть all3 'Только непрочитанные'
navigate all3 'Профиль Александра Крылова' peer 'Написать сообщение'
navigate peer 'Написать сообщение' direct 'Действия с чатом'
fi
navigate direct 'Действия с чатом' menu 'Найти сообщение'
navigate menu 'Найти сообщение' search 'Закрыть поиск'
navigate search 'Закрыть поиск' direct2 'Действия с чатом'
navigate direct2 'Действия с чатом' menu2 'Найти сообщение'
navigate menu2 'Медиа и файлы' library 'Поиск по тексту'
navigate library Закрыть direct3 'Действия с чатом'
navigate direct3 'Действия с чатом' menu3 'Найти сообщение'
navigate menu3 'Фон чата' wallpaper 'Применить'
navigate wallpaper Отмена direct4 'Действия с чатом'
if [[ "$ROUTE" == chat ]]; then
    navigate direct4 Назад inbox2 'Только непрочитанные'
else
navigate direct4 'Действия с чатом' copyMenu 'Скопировать @alexandra'
navigate copyMenu 'Скопировать @alexandra' copied 'Действия с чатом'
navigate copied 'Действия с чатом' fastMenu 'Фон чата'
tap_text fastMenu 'Медиа и файлы'
adb shell input keyevent 4
sleep 1
capture fastBack 'Действия с чатом'
adb shell input keyevent 4
capture chatList 'Только непрочитанные'
navigate chatList 'Александра Крылова' returned 'Действия с чатом'
navigate returned Назад inbox2 'Только непрочитанные'
fi
navigate inbox2 Профиль account 'Изменить профиль'
fi
navigate account 'Показать QR-код профиля' qr 'Готово'
navigate qr Готово account2 'Изменить профиль'
navigate account2 'Как вас видят другие' preview 'Публичный профиль'
navigate preview Закрыть account3 'Изменить профиль'
navigate account3 'Изменить профиль' edit 'Сохранить'
adb shell input keyevent 4
capture account4 'Изменить профиль'
navigate account4 Настройки settings 'Размер текста'
navigate settings 'Темы и оформление' themes 'Действия с темами'
navigate themes NEXUS detail 'Оформление'
navigate detail Закрыть gallery 'Действия с темами'
navigate gallery Назад settings2 'Размер текста'
navigate settings2 'Фон чатов' backgrounds 'Фон по умолчанию'
navigate backgrounds Закрыть settings3 'Размер текста'
navigate settings3 Новости final 'Добавлены'
adb logcat -b events -d > "$OUT/events.txt"
adb logcat -b crash -d > "$OUT/crash.txt"
! grep -E "am_(crash|anr).*($PKG)" "$OUT/events.txt" || fail "app crash or ANR"
adb shell pidof "$PKG" || fail "App terminated"
