# Фаза 4 — прогон «blind-r3»

Дата: 2026-12-20 03:44:39 · macOS Version 27.4 (Build 26D5036g) · библиотека: 203 команд, 2878 шаблонов фраз · приложений в каталоге: 86

## Итог

| набор | команд | маршрут верный | слоты верны | выполнено / план корректен | полный успех |
|---|---|---|---|---|---|
| все | 150 | 140/150 (93%) | 147/150 (98%) | 142/150 (94%) | 137/150 (91%) |
| слепые (ни разу не виденные) | 100 | 91/100 (91%) | 97/100 (97%) | 92/100 (92%) | 88/100 (88%) |
| уже виденные | 50 | 49/50 (98%) | 50/50 (100%) | 50/50 (100%) | 49/50 (98%) |

Различных команд библиотеки в тесте: 103 · ожидалось разных: 109

## Режимы выполнения

| режим | строк | успех |
|---|---|---|
| live | 0 | — |
| live (приложение/URL подменены) | 0 | — |
| live в отдельном Brave | 0 | — |
| только план | 150 | 137/150 (91%) |

## Время до первого действия (текст готов → первое действие, мс)

Живые прогоны: n=0 · медиана — · p95 — · худшее —

Разбор команды до готового плана (все строки): n=142 · медиана 3.5 · p95 538.0 · худшее 834.2

Браузер: не запрашивался

- Brave пользователя: процессы до [32011] / после [32011] — те же; окон до 4 / после 4 — идентичны (id, размеры, заголовки)

## Не прошли (13) — материал для модели и правок данных

- #6 [blind] «Открой вацап и тэлэграм разом.» — маршрут: нет совпадения вместо app.open_parallel
- #9 [blind] «Блендер завис намертво, прибей его принудительно.» — маршрут: нет совпадения вместо app.force_quit
- #18 [blind] «Найди вкладку с курсом доллара и переключись на неё.» — слоты: text: ждали «курс доллара», получили «курсом доллара и переключись на неё»
- #19 [blind] «Верни обратно вкладку, которую я только что закрыл.» — маршрут: нет совпадения вместо br.tab.restore
- #20 [blind] «Страница не грузится, перезагрузи её.» — маршрут: нет совпадения вместо br.tab.reload
- #46 [blind] «Сколько будет триста сорок пять умножить на двенадцать?» — слоты: e: ждали «345*12», получили «триста сорок пять умножить на двенадцать»
- #52 [blind] «Сколько там ещё осталось по таймеру?» — маршрут: нет совпадения вместо timer.status
- #56 [blind] «Включи мне что-нибудь у Земфиры.» — маршрут: нет совпадения вместо media.search
- #61 [blind] «Поставь в календарь созвон с Димой на полчаса.» — слоты: d: нет
- #73 [blind] «Мы вообще подключены к вайфаю?» — маршрут: нет совпадения вместо wifi.status
- #77 [blind] «Сфоткай экран и закинь в буфер обмена.» — маршрут: нет совпадения вместо screenshot.clipboard
- #84 [blind] «Открой системные настройки.» — маршрут: app.open вместо settings.open
- #146 [seen] «нажми энтер» — маршрут: keys.enter вместо keys.press

## Таблица

| # | набор | фраза | ожидалось | выбрано | уверенность | режим | статус | до первого действия, мс | разбор, мс | итог |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | blind | Так, стоп, остановись. | agent.stop | agent.stop | 1.00 | только план | succeeded | — | 0.3 | ✓ |
| 2 | blind | А что ты вообще умеешь? | agent.help | agent.help | 1.00 | только план | succeeded | — | 0.6 | ✓ |
| 3 | blind | Переключись на быстрый режим. | agent.mode_fast | agent.mode_fast | 1.00 | только план | succeeded | — | 44.7 | ✓ |
| 4 | blind | Запусти мне калькулятор, пожалуйста. | app.open | app.open | 1.00 | только план | succeeded | — | 265.2 | ✓ |
| 5 | blind | Давай откроем Claude. | app.open | app.open | 1.00 | только план | succeeded | — | 2.1 | ✓ |
| 6 | blind | Открой вацап и тэлэграм разом. | app.open_parallel | — | — | только план | не маршрутизировано | — | — | ✗ |
| 7 | blind | Hide Telegram for a second. | app.hide | app.hide | 0.91 | только план | succeeded | — | 70.0 | ✓ |
| 8 | blind | Закрой заметки, я закончил. | app.quit | app.quit | 0.94 | только план | succeeded | — | 222.9 | ✓ |
| 9 | blind | Блендер завис намертво, прибей его принудительно. | app.force_quit | — | — | только план | не маршрутизировано | — | — | ✗ |
| 10 | blind | Переключись на Терминал. | app.activate | app.activate | 1.00 | только план | succeeded | — | 9.0 | ✓ |
| 11 | blind | Скрой все остальные приложения. | app.hide_others | app.hide_others | 1.00 | только план | succeeded | — | 210.9 | ✓ |
| 12 | blind | Открой приватное окно в Brave. | br.window.private | br.window.private | 1.00 | только план | succeeded | — | 833.0 | ✓ |
| 13 | blind | Открой Хабр в новой вкладке. | br.tab.new_site | br.tab.new_site | 1.00 | только план | succeeded | — | 769.4 | ✓ |
| 14 | blind | Ну всё, эту вкладку можно закрывать. | br.tab.close | br.tab.close | 0.97 | только план | succeeded | — | 99.3 | ✓ |
| 15 | blind | Оставь только эту вкладку, остальные закрой. | br.tabs.close_others | br.tabs.close_others | 0.94 | только план | succeeded | — | 76.3 | ✓ |
| 16 | blind | Закрой все вкладки с ютубом. | br.tabs.close_site | br.tabs.close_site | 0.98 | только план | succeeded | — | 263.0 | ✓ |
| 17 | blind | Перейди на пятую вкладку. | br.tab.goto_index | br.tab.goto_index | 1.00 | только план | succeeded | — | 42.2 | ✓ |
| 18 | blind | Найди вкладку с курсом доллара и переключись на неё. | br.tab.goto_title | br.tab.goto_title | 0.98 | только план | succeeded | — | 109.1 | ✗ |
| 19 | blind | Верни обратно вкладку, которую я только что закрыл. | br.tab.restore | — | — | только план | не маршрутизировано | — | — | ✗ |
| 20 | blind | Страница не грузится, перезагрузи её. | br.tab.reload | — | — | только план | не маршрутизировано | — | — | ✗ |
| 21 | blind | Go back to the previous page. | br.tab.back | br.tab.back | 1.00 | только план | succeeded | — | 19.8 | ✓ |
| 22 | blind | Скопируй адрес страницы. | br.tab.copy_url | br.tab.copy_url | 1.00 | только план | succeeded | — | 0.4 | ✓ |
| 23 | blind | Что у меня сейчас в буфере обмена? | clip.read | clip.read | 1.00 | только план | succeeded | — | 0.7 | ✓ |
| 24 | blind | Скопируй в буфер «встреча в пятницу в три». | clip.set | clip.set | 0.98 | только план | succeeded | — | 0.8 | ✓ |
| 25 | blind | Открой-ка папку с загрузками. | fs.open_folder | fs.open_folder | 0.95 | только план | succeeded | — | 55.8 | ✓ |
| 26 | blind | Открой файл договор аренды. | fs.open_named_file | fs.open_named_file | 0.98 | только план | succeeded | — | 658.8 | ✓ |
| 27 | blind | Покажи в Finder файл отчёт за квартал. | fs.reveal_named | fs.reveal_named | 0.98 | только план | succeeded | — | 283.6 | ✓ |
| 28 | blind | Открой то, что я только что скачал. | fs.latest_download | fs.latest_download | 1.00 | только план | succeeded | — | 458.3 | ✓ |
| 29 | blind | Открой мой последний скриншот. | fs.latest_screenshot | fs.latest_screenshot | 1.00 | только план | succeeded | — | 740.5 | ✓ |
| 30 | blind | Создай папку «Фото с отпуска». | fs.new_folder | fs.new_folder | 0.98 | только план | succeeded | — | 38.2 | ✓ |
| 31 | blind | Переименуй выбранное в черновик. | fs.rename_selected | fs.rename_selected | 0.98 | только план | succeeded | — | 0.3 | ✓ |
| 32 | blind | Заархивируй то, что я выделил. | fs.compress | fs.compress | 1.00 | только план | succeeded | — | 0.3 | ✓ |
| 33 | blind | Покажи скрытые файлы. | fs.toggle_hidden | fs.toggle_hidden | 1.00 | только план | succeeded | — | 85.4 | ✓ |
| 34 | blind | Нажми Command Shift N. | keys.press | keys.press | 0.99 | только план | succeeded | — | 0.6 | ✓ |
| 35 | blind | Напечатай «добрый день, коллеги». | keys.type | keys.type | 0.98 | только план | succeeded | — | 0.3 | ✓ |
| 36 | blind | Скопируй выделенное. | keys.copy | keys.copy | 1.00 | только план | succeeded | — | 0.4 | ✓ |
| 37 | blind | Paste it here. | keys.paste | keys.paste | 1.00 | только план | succeeded | — | 0.1 | ✓ |
| 38 | blind | Ой, отмени последнее действие. | keys.undo | keys.undo | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 39 | blind | Выдели всё. | keys.select_all | keys.select_all | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 40 | blind | Сохрани документ. | keys.save | keys.save | 1.00 | только план | succeeded | — | 0.4 | ✓ |
| 41 | blind | Открой поиск в этом окне. | keys.find | keys.find | 1.00 | только план | succeeded | — | 473.2 | ✓ |
| 42 | blind | Прокрути в самый конец страницы. | keys.scroll_bottom | keys.scroll_bottom | 1.00 | только план | succeeded | — | 0.7 | ✓ |
| 43 | blind | Увеличь масштаб. | keys.zoom_in | keys.zoom_in | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 44 | blind | Открой Mission Control. | keys.mission_control | keys.mission_control | 1.00 | только план | succeeded | — | 149.4 | ✓ |
| 45 | blind | Вызови спотлайт. | keys.spotlight | keys.spotlight | 1.00 | только план | succeeded | — | 0.9 | ✓ |
| 46 | blind | Сколько будет триста сорок пять умножить на двенадцать? | calc.eval | calc.eval | 0.98 | только план | succeeded | — | 4.4 | ✗ |
| 47 | blind | Скажи, сколько будет 70 килограммов в фунтах. | convert.unit | convert.unit | 0.95 | только план | succeeded | — | 8.3 | ✓ |
| 48 | blind | Кинь кубик, пусть судьба решит. | random.dice | random.dice | 0.91 | только план | succeeded | — | 39.1 | ✓ |
| 49 | blind | Который сейчас час в Токио? | time.city | time.city | 1.00 | только план | succeeded | — | 0.3 | ✓ |
| 50 | blind | Поставь таймер на пятнадцать минут. | timer.start | timer.start | 1.00 | только план | succeeded | — | 2.7 | ✓ |
| 51 | blind | Заведи таймер на 25 минут, буду готовить. | timer.start | timer.start | 0.94 | только план | succeeded | — | 3.5 | ✓ |
| 52 | blind | Сколько там ещё осталось по таймеру? | timer.status | — | — | только план | не маршрутизировано | — | — | ✗ |
| 53 | blind | Приостанови музыку. | media.pause | media.pause | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 54 | blind | Давай следующий трек. | media.next | media.next | 1.00 | только план | succeeded | — | 0.4 | ✓ |
| 55 | blind | А что сейчас играет? | media.now | media.now | 1.00 | только план | succeeded | — | 0.7 | ✓ |
| 56 | blind | Включи мне что-нибудь у Земфиры. | media.search | — | — | только план | не маршрутизировано | — | — | ✗ |
| 57 | blind | Выбери в меню пункт Экспортировать как PDF. | menu.click | menu.click | 0.98 | только план | succeeded | — | 54.8 | ✓ |
| 58 | blind | В Предпросмотре нажми пункт меню Обрезать. | menu.click_in_app | menu.click_in_app | 0.97 | только план | succeeded | — | 673.0 | ✓ |
| 59 | blind | Запиши заметку: купить молоко и хлеб. | notes.new | notes.new | 0.98 | только план | succeeded | — | 0.9 | ✓ |
| 60 | blind | Remind me in twenty minutes to call mom. | reminders.in | reminders.in | 0.98 | только план | succeeded | — | 0.3 | ✓ |
| 61 | blind | Поставь в календарь созвон с Димой на полчаса. | calendar.event | calendar.event | 0.98 | только план | succeeded | — | 3.0 | ✗ |
| 62 | blind | Напиши письмо Ивану, что отчёт будет готов завтра. | mail.to | mail.to | 0.96 | только план | succeeded | — | 2.0 | ✓ |
| 63 | blind | Отправь Маше сообщение, что я опаздываю. | msg.send | msg.send | 0.96 | только план | succeeded | — | 41.5 | ✓ |
| 64 | blind | Set the volume to forty percent. | vol.set | vol.set | 1.00 | только план | succeeded | — | 0.4 | ✓ |
| 65 | blind | Прибавь громкость на десять. | vol.up_by | vol.up_by | 1.00 | только план | succeeded | — | 0.6 | ✓ |
| 66 | blind | Что-то слишком громко, сделай потише. | vol.down | vol.down | 0.91 | только план | succeeded | — | 5.3 | ✓ |
| 67 | blind | Выруби звук. | vol.mute | vol.mute | 1.00 | только план | succeeded | — | 7.8 | ✓ |
| 68 | blind | Яркость на 70 процентов. | bright.set | bright.set | 1.00 | только план | succeeded | — | 0.3 | ✓ |
| 69 | blind | Сделай экран поярче. | bright.up | bright.up | 1.00 | только план | succeeded | — | 2.3 | ✓ |
| 70 | blind | Включи тёмную тему. | appearance.dark | appearance.dark | 1.00 | только план | succeeded | — | 151.9 | ✓ |
| 71 | blind | Не беспокоить включи, у меня созвон. | dnd.on | dnd.on | 0.91 | только план | succeeded | — | 85.1 | ✓ |
| 72 | blind | Выключи вай фай. | wifi.off | wifi.off | 1.00 | только план | succeeded | — | 24.9 | ✓ |
| 73 | blind | Мы вообще подключены к вайфаю? | wifi.status | — | — | только план | не маршрутизировано | — | — | ✗ |
| 74 | blind | Lock the screen. | power.lock | power.lock | 1.00 | только план | succeeded | — | 0.1 | ✓ |
| 75 | blind | Перезагрузи мак. | power.restart | power.restart | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 76 | blind | Сделай скрин шот области. | screenshot.area | screenshot.area | 1.00 | только план | succeeded | — | 2.3 | ✓ |
| 77 | blind | Сфоткай экран и закинь в буфер обмена. | screenshot.clipboard | — | — | только план | не маршрутизировано | — | — | ✗ |
| 78 | blind | Не давай маку засыпать, я скачиваю фильм. | caffeinate.on | caffeinate.on | 0.91 | только план | succeeded | — | 82.2 | ✓ |
| 79 | blind | How much battery do I have left? | info.battery | info.battery | 0.97 | только план | succeeded | — | 0.5 | ✓ |
| 80 | blind | Много ли свободного места на диске? | info.disk | info.disk | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 81 | blind | Какое сегодня число? | info.date | info.date | 1.00 | только план | succeeded | — | 0.9 | ✓ |
| 82 | blind | Скажи мой айпи адрес. | info.ip | info.ip | 1.00 | только план | succeeded | — | 0.6 | ✓ |
| 83 | blind | Открой настройки блю тус. | settings.open_pane | settings.open_pane | 0.98 | только план | succeeded | — | 426.8 | ✓ |
| 84 | blind | Открой системные настройки. | settings.open | app.open | 1.00 | только план | succeeded | — | 319.4 | ✗ |
| 85 | blind | Зайди на Википедию. | web.open_site | web.open_site | 1.00 | только план | succeeded | — | 0.6 | ✓ |
| 86 | blind | Мне нужен Reddit, открой его. | web.open_site | web.open_site | 0.94 | только план | succeeded | — | 219.1 | ✓ |
| 87 | blind | Открой ютюб в брэйве. | web.open_site_in_browser | web.open_site_in_browser | 0.93 | только план | succeeded | — | 442.8 | ✓ |
| 88 | blind | Открой адрес docs.python.org. | web.open_url | web.open_url | 0.99 | только план | succeeded | — | 529.4 | ✓ |
| 89 | blind | Найди на гит хабе репозиторий pytorch. | web.search_site | web.search_site | 0.98 | только план | succeeded | — | 125.6 | ✓ |
| 90 | blind | Открой Кинопоиск и найди там Интерстеллар. | web.open_and_search | web.open_and_search | 0.98 | только план | succeeded | — | 815.7 | ✓ |
| 91 | blind | Google how to center a div. | web.google | web.google | 0.98 | только план | succeeded | — | 0.3 | ✓ |
| 92 | blind | Построй маршрут до аэропорта Домодедово. | web.maps_route | web.maps_route | 0.98 | только план | succeeded | — | 0.3 | ✓ |
| 93 | blind | Переведи на немецкий «где находится вокзал». | web.translate | web.translate | 0.98 | только план | succeeded | — | 1.9 | ✓ |
| 94 | blind | What's the weather like in London? | web.weather | web.weather | 1.00 | только план | succeeded | — | 0.9 | ✓ |
| 95 | blind | Найди видео про настройку Docker. | web.youtube_video | web.youtube_video | 0.98 | только план | succeeded | — | 114.6 | ✓ |
| 96 | blind | Сверни это окно. | win.minimize | win.minimize | 1.00 | только план | succeeded | — | 19.6 | ✓ |
| 97 | blind | Поставь окно в левую половину экрана. | win.left | win.left | 1.00 | только план | succeeded | — | 2.5 | ✓ |
| 98 | blind | Перекинь это окно на второй монитор. | win.next_display | win.next_display | 1.00 | только план | succeeded | — | 0.4 | ✓ |
| 99 | blind | Закрой все окна Safari. | win.close_all | win.close_all | 1.00 | только план | succeeded | — | 168.1 | ✓ |
| 100 | blind | Сколько у меня мониторов подключено? | display.count | display.count | 1.00 | только план | succeeded | — | 1.2 | ✓ |
| 101 | seen | открой Brave | app.open | app.open | 1.00 | только план | succeeded | — | 42.5 | ✓ |
| 102 | seen | открой Калькулятор | app.open | app.open | 1.00 | только план | succeeded | — | 68.9 | ✓ |
| 103 | seen | скрой Калькулятор | app.hide | app.hide | 1.00 | только план | succeeded | — | 27.7 | ✓ |
| 104 | seen | открой Заметки и Календарь | app.open_parallel | app.open_parallel | 1.00 | только план | succeeded | — | 538.0 | ✓ |
| 105 | seen | открой настройки звука | settings.open_pane | settings.open_pane | 1.00 | только план | succeeded | — | 404.0 | ✓ |
| 106 | seen | открой папку Загрузки | fs.open_folder | fs.open_folder | 1.00 | только план | succeeded | — | 397.1 | ✓ |
| 107 | seen | открой папку Документы | fs.open_folder | fs.open_folder | 1.00 | только план | succeeded | — | 416.0 | ✓ |
| 108 | seen | какая громкость | vol.get | vol.get | 1.00 | только план | succeeded | — | 0.8 | ✓ |
| 109 | seen | переключись на Telegram | app.activate | app.activate | 1.00 | только план | succeeded | — | 5.5 | ✓ |
| 110 | seen | текущая папка Finder | fs.front_folder | fs.front_folder | 1.00 | только план | succeeded | — | 0.3 | ✓ |
| 111 | seen | громкость 30 | vol.set | vol.set | 1.00 | только план | succeeded | — | 0.3 | ✓ |
| 112 | seen | поставь громкость на 50 процентов | vol.set | vol.set | 1.00 | только план | succeeded | — | 2.9 | ✓ |
| 113 | seen | сделай потише | vol.down | vol.down | 1.00 | только план | succeeded | — | 2.9 | ✓ |
| 114 | seen | выключи звук | vol.mute | vol.mute | 1.00 | только план | succeeded | — | 10.9 | ✓ |
| 115 | seen | включи тёмную тему | appearance.dark | appearance.dark | 1.00 | только план | succeeded | — | 154.7 | ✓ |
| 116 | seen | включи светлую тему | appearance.light | appearance.light | 1.00 | только план | succeeded | — | 175.5 | ✓ |
| 117 | seen | заблокируй экран | power.lock | power.lock | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 118 | seen | сделай скриншот | screenshot.full | screenshot.full | 1.00 | только план | succeeded | — | 3.5 | ✓ |
| 119 | seen | сколько заряда | info.battery | info.battery | 1.00 | только план | succeeded | — | 0.9 | ✓ |
| 120 | seen | поставь таймер на 5 минут | timer.start | timer.start | 1.00 | только план | succeeded | — | 2.7 | ✓ |
| 121 | seen | сколько будет 15 процентов от 200 | calc.eval | calc.eval | 0.98 | только план | succeeded | — | 2.8 | ✓ |
| 122 | seen | переведи 10 километров в мили | convert.unit | convert.unit | 1.00 | только план | succeeded | — | 1.6 | ✓ |
| 123 | seen | открой в Brave YouTube и найди ролик про Unreal Engine | web.search_site_in_browser | web.search_site_in_browser | 0.98 | только план | succeeded | — | 834.2 | ✓ |
| 124 | seen | найди на YouTube макбук | web.search_site | web.search_site | 0.98 | только план | succeeded | — | 59.9 | ✓ |
| 125 | seen | открой apple.com | web.open_site | web.open_site | 1.00 | только план | succeeded | — | 123.7 | ✓ |
| 126 | seen | открой GitHub в Brave | web.open_site_in_browser | web.open_site_in_browser | 1.00 | только план | succeeded | — | 451.9 | ✓ |
| 127 | seen | погода в Москве | web.weather | web.weather | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 128 | seen | построй маршрут до аэропорта | web.maps_route | web.maps_route | 0.98 | только план | succeeded | — | 0.3 | ✓ |
| 129 | seen | новая вкладка | br.tab.new | br.tab.new | 1.00 | только план | succeeded | — | 0.4 | ✓ |
| 130 | seen | закрой вкладку | br.tab.close | br.tab.close | 1.00 | только план | succeeded | — | 57.8 | ✓ |
| 131 | seen | закрой все остальные вкладки | br.tabs.close_others | br.tabs.close_others | 1.00 | только план | succeeded | — | 261.3 | ✓ |
| 132 | seen | закрой вкладки про YouTube | br.tabs.close_word | br.tabs.close_word | 0.98 | только план | succeeded | — | 219.1 | ✓ |
| 133 | seen | перейди на вкладку GitHub | br.tab.goto_title | br.tab.goto_title | 0.98 | только план | succeeded | — | 46.9 | ✓ |
| 134 | seen | перейди на вкладку 3 | br.tab.goto_index | br.tab.goto_index | 1.00 | только план | succeeded | — | 28.6 | ✓ |
| 135 | seen | закрепи вкладку | br.tab.pin | br.tab.pin | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 136 | seen | обнови страницу | br.tab.reload | br.tab.reload | 1.00 | только план | succeeded | — | 0.2 | ✓ |
| 137 | seen | сверни окно | win.minimize | win.minimize | 1.00 | только план | succeeded | — | 7.7 | ✓ |
| 138 | seen | окно влево | win.left | win.left | 1.00 | только план | succeeded | — | 5.4 | ✓ |
| 139 | seen | сколько мониторов | display.count | display.count | 1.00 | только план | succeeded | — | 0.7 | ✓ |
| 140 | seen | включи музыку | media.play | media.play | 1.00 | только план | succeeded | — | 43.2 | ✓ |
| 141 | seen | что играет | media.now | media.now | 1.00 | только план | succeeded | — | 0.5 | ✓ |
| 142 | seen | покажи последнюю загрузку | fs.reveal_latest_download | fs.reveal_latest_download | 1.00 | только план | succeeded | — | 120.0 | ✓ |
| 143 | seen | удали выбранное | fs.trash_selected | fs.trash_selected | 1.00 | только план | succeeded | — | 0.6 | ✓ |
| 144 | seen | что в буфере обмена | clip.read | clip.read | 1.00 | только план | succeeded | — | 0.6 | ✓ |
| 145 | seen | нажми command s | keys.press | keys.press | 0.99 | только план | succeeded | — | 0.5 | ✓ |
| 146 | seen | нажми энтер | keys.press | keys.enter | 1.00 | только план | succeeded | — | 0.5 | ✗ |
| 147 | seen | прокрути вниз | keys.scroll_down | keys.scroll_down | 1.00 | только план | succeeded | — | 0.6 | ✓ |
| 148 | seen | отмени | keys.undo | keys.undo | 1.00 | только план | succeeded | — | 0.4 | ✓ |
| 149 | seen | в Notes нажми меню Новая папка | menu.click_in_app | menu.click_in_app | 0.98 | только план | succeeded | — | 445.3 | ✓ |
| 150 | seen | напомни через 10 минут позвонить маме | reminders.in | reminders.in | 0.98 | только план | succeeded | — | 0.8 | ✓ |
