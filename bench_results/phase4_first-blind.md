# Фаза 4 — прогон «first-blind»

Дата: 2026-12-20 03:27:03 · macOS Version 27.4 (Build 26D5036g) · библиотека: 203 команд, 2918 шаблонов фраз · приложений в каталоге: 86

## Итог

| набор | команд | маршрут верный | слоты верны | выполнено / план корректен | полный успех |
|---|---|---|---|---|---|
| все | 150 | 122/150 (81%) | 144/150 (96%) | 125/150 (83%) | 118/150 (78%) |
| слепые (ни разу не виденные) | 100 | 72/100 (72%) | 94/100 (94%) | 75/100 (75%) | 68/100 (68%) |
| уже виденные | 50 | 50/50 (100%) | 50/50 (100%) | 50/50 (100%) | 50/50 (100%) |

Различных команд библиотеки в тесте: 96 · ожидалось разных: 109

## Режимы выполнения

| режим | строк | успех |
|---|---|---|
| live | 0 | — |
| live (приложение/URL подменены) | 0 | — |
| live в отдельном Brave | 0 | — |
| только план | 150 | 118/150 (78%) |

## Время до первого действия (текст готов → первое действие, мс)

Живые прогоны: n=0 · медиана — · p95 — · худшее —

Разбор команды до готового плана (все строки): n=125 · медиана 663.4 · p95 1672.5 · худшее 2554.2

Браузер: не запрашивался

- Brave пользователя: процессы до [32011] / после [32011] — те же; окон до 8 / после 8 — отличаются (сверь заголовки: активная вкладка могла сменить страницу сама)

## Не прошли (32) — материал для модели и правок данных

- #6 [blind] «Открой вацап и тэлэграм разом.» — маршрут: нет совпадения вместо app.open_parallel
- #7 [blind] «Hide Telegram for a second.» — маршрут: нет совпадения вместо app.hide
- #8 [blind] «Закрой заметки, я закончил.» — маршрут: нет совпадения вместо app.quit
- #9 [blind] «Блендер завис намертво, прибей его принудительно.» — маршрут: нет совпадения вместо app.force_quit
- #14 [blind] «Ну всё, эту вкладку можно закрывать.» — маршрут: нет совпадения вместо br.tab.close
- #15 [blind] «Оставь только эту вкладку, остальные закрой.» — маршрут: нет совпадения вместо br.tabs.close_others
- #17 [blind] «Перейди на пятую вкладку.» — маршрут: br.tab.goto_title вместо br.tab.goto_index; слоты: n: нет
- #18 [blind] «Найди вкладку с курсом доллара и переключись на неё.» — слоты: text: ждали «курс доллара», получили «курсом доллара и переключись на неё»
- #19 [blind] «Верни обратно вкладку, которую я только что закрыл.» — маршрут: нет совпадения вместо br.tab.restore
- #20 [blind] «Страница не грузится, перезагрузи её.» — маршрут: нет совпадения вместо br.tab.reload
- #25 [blind] «Открой-ка папку с загрузками.» — маршрут: нет совпадения вместо fs.open_folder
- #29 [blind] «Открой мой последний скриншот.» — маршрут: нет совпадения вместо fs.latest_screenshot
- #32 [blind] «Заархивируй то, что я выделил.» — маршрут: нет совпадения вместо fs.compress
- #38 [blind] «Ой, отмени последнее действие.» — маршрут: нет совпадения вместо keys.undo
- #46 [blind] «Сколько будет триста сорок пять умножить на двенадцать?» — слоты: e: ждали «345*12», получили «триста сорок пять умножить на двенадцать»
- #47 [blind] «Скажи, сколько будет 70 килограммов в фунтах.» — маршрут: нет совпадения вместо convert.unit
- #48 [blind] «Кинь кубик, пусть судьба решит.» — маршрут: нет совпадения вместо random.dice
- #51 [blind] «Заведи таймер на 25 минут, буду готовить.» — маршрут: нет совпадения вместо timer.start
- #52 [blind] «Сколько там ещё осталось по таймеру?» — маршрут: нет совпадения вместо timer.status
- #56 [blind] «Включи мне что-нибудь у Земфиры.» — маршрут: нет совпадения вместо media.search
- #61 [blind] «Поставь в календарь созвон с Димой на полчаса.» — слоты: d: нет
- #66 [blind] «Что-то слишком громко, сделай потише.» — маршрут: нет совпадения вместо vol.down
- #71 [blind] «Не беспокоить включи, у меня созвон.» — маршрут: нет совпадения вместо dnd.on
- #73 [blind] «Мы вообще подключены к вайфаю?» — маршрут: нет совпадения вместо wifi.status
- #77 [blind] «Сфоткай экран и закинь в буфер обмена.» — маршрут: нет совпадения вместо screenshot.clipboard
- #78 [blind] «Не давай маку засыпать, я скачиваю фильм.» — маршрут: нет совпадения вместо caffeinate.on
- #79 [blind] «How much battery do I have left?» — маршрут: нет совпадения вместо info.battery
- #83 [blind] «Открой настройки блю тус.» — маршрут: нет совпадения вместо settings.open_pane
- #84 [blind] «Открой системные настройки.» — маршрут: app.open вместо settings.open
- #86 [blind] «Мне нужен Reddit, открой его.» — маршрут: нет совпадения вместо web.open_site
- #87 [blind] «Открой ютюб в брэйве.» — маршрут: menu.click_in_app вместо web.open_site_in_browser; слоты: site: нет; browser: нет
- #89 [blind] «Найди на гит хабе репозиторий pytorch.» — слоты: нет разбора слотов (выбрана web.search_site)

## Таблица

| # | набор | фраза | ожидалось | выбрано | уверенность | режим | статус | до первого действия, мс | разбор, мс | итог |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | blind | Так, стоп, остановись. | agent.stop | agent.stop | 1.00 | только план | succeeded | — | 127.3 | ✓ |
| 2 | blind | А что ты вообще умеешь? | agent.help | agent.help | 1.00 | только план | succeeded | — | 757.3 | ✓ |
| 3 | blind | Переключись на быстрый режим. | agent.mode_fast | agent.mode_fast | 1.00 | только план | succeeded | — | 1402.6 | ✓ |
| 4 | blind | Запусти мне калькулятор, пожалуйста. | app.open | app.open | 1.00 | только план | succeeded | — | 1030.6 | ✓ |
| 5 | blind | Давай откроем Claude. | app.open | app.open | 1.00 | только план | succeeded | — | 287.5 | ✓ |
| 6 | blind | Открой вацап и тэлэграм разом. | app.open_parallel | — | — | только план | не маршрутизировано | — | — | ✗ |
| 7 | blind | Hide Telegram for a second. | app.hide | — | — | только план | не маршрутизировано | — | — | ✗ |
| 8 | blind | Закрой заметки, я закончил. | app.quit | — | — | только план | не маршрутизировано | — | — | ✗ |
| 9 | blind | Блендер завис намертво, прибей его принудительно. | app.force_quit | — | — | только план | не маршрутизировано | — | — | ✗ |
| 10 | blind | Переключись на Терминал. | app.activate | app.activate | 1.00 | только план | succeeded | — | 843.1 | ✓ |
| 11 | blind | Скрой все остальные приложения. | app.hide_others | app.hide_others | 1.00 | только план | succeeded | — | 1282.9 | ✓ |
| 12 | blind | Открой приватное окно в Brave. | br.window.private | br.window.private | 1.00 | только план | succeeded | — | 2554.2 | ✓ |
| 13 | blind | Открой Хабр в новой вкладке. | br.tab.new_site | br.tab.new_site | 1.00 | только план | succeeded | — | 2074.9 | ✓ |
| 14 | blind | Ну всё, эту вкладку можно закрывать. | br.tab.close | — | — | только план | не маршрутизировано | — | — | ✗ |
| 15 | blind | Оставь только эту вкладку, остальные закрой. | br.tabs.close_others | — | — | только план | не маршрутизировано | — | — | ✗ |
| 16 | blind | Закрой все вкладки с ютубом. | br.tabs.close_site | br.tabs.close_site | 0.98 | только план | succeeded | — | 1359.3 | ✓ |
| 17 | blind | Перейди на пятую вкладку. | br.tab.goto_index | br.tab.goto_title | 0.98 | только план | succeeded | — | 1081.0 | ✗ |
| 18 | blind | Найди вкладку с курсом доллара и переключись на неё. | br.tab.goto_title | br.tab.goto_title | 0.98 | только план | succeeded | — | 1148.2 | ✗ |
| 19 | blind | Верни обратно вкладку, которую я только что закрыл. | br.tab.restore | — | — | только план | не маршрутизировано | — | — | ✗ |
| 20 | blind | Страница не грузится, перезагрузи её. | br.tab.reload | — | — | только план | не маршрутизировано | — | — | ✗ |
| 21 | blind | Go back to the previous page. | br.tab.back | br.tab.back | 1.00 | только план | succeeded | — | 249.3 | ✓ |
| 22 | blind | Скопируй адрес страницы. | br.tab.copy_url | br.tab.copy_url | 1.00 | только план | succeeded | — | 748.6 | ✓ |
| 23 | blind | Что у меня сейчас в буфере обмена? | clip.read | clip.read | 1.00 | только план | succeeded | — | 681.8 | ✓ |
| 24 | blind | Скопируй в буфер «встреча в пятницу в три». | clip.set | clip.set | 0.98 | только план | succeeded | — | 981.4 | ✓ |
| 25 | blind | Открой-ка папку с загрузками. | fs.open_folder | — | — | только план | не маршрутизировано | — | — | ✗ |
| 26 | blind | Открой файл договор аренды. | fs.open_named_file | fs.open_named_file | 0.98 | только план | succeeded | — | 1984.4 | ✓ |
| 27 | blind | Покажи в Finder файл отчёт за квартал. | fs.reveal_named | fs.reveal_named | 0.98 | только план | succeeded | — | 1373.4 | ✓ |
| 28 | blind | Открой то, что я только что скачал. | fs.latest_download | fs.latest_download | 1.00 | только план | succeeded | — | 1672.5 | ✓ |
| 29 | blind | Открой мой последний скриншот. | fs.latest_screenshot | — | — | только план | не маршрутизировано | — | — | ✗ |
| 30 | blind | Создай папку «Фото с отпуска». | fs.new_folder | fs.new_folder | 0.98 | только план | succeeded | — | 1012.6 | ✓ |
| 31 | blind | Переименуй выбранное в черновик. | fs.rename_selected | fs.rename_selected | 0.98 | только план | succeeded | — | 1515.3 | ✓ |
| 32 | blind | Заархивируй то, что я выделил. | fs.compress | — | — | только план | не маршрутизировано | — | — | ✗ |
| 33 | blind | Покажи скрытые файлы. | fs.toggle_hidden | fs.toggle_hidden | 1.00 | только план | succeeded | — | 818.4 | ✓ |
| 34 | blind | Нажми Command Shift N. | keys.press | keys.press | 0.99 | только план | succeeded | — | 1049.6 | ✓ |
| 35 | blind | Напечатай «добрый день, коллеги». | keys.type | keys.type | 0.98 | только план | succeeded | — | 1411.1 | ✓ |
| 36 | blind | Скопируй выделенное. | keys.copy | keys.copy | 1.00 | только план | succeeded | — | 441.1 | ✓ |
| 37 | blind | Paste it here. | keys.paste | keys.paste | 1.00 | только план | succeeded | — | 199.6 | ✓ |
| 38 | blind | Ой, отмени последнее действие. | keys.undo | — | — | только план | не маршрутизировано | — | — | ✗ |
| 39 | blind | Выдели всё. | keys.select_all | keys.select_all | 1.00 | только план | succeeded | — | 224.5 | ✓ |
| 40 | blind | Сохрани документ. | keys.save | keys.save | 1.00 | только план | succeeded | — | 355.1 | ✓ |
| 41 | blind | Открой поиск в этом окне. | keys.find | keys.find | 1.00 | только план | succeeded | — | 2029.7 | ✓ |
| 42 | blind | Прокрути в самый конец страницы. | keys.scroll_bottom | keys.scroll_bottom | 1.00 | только план | succeeded | — | 1094.8 | ✓ |
| 43 | blind | Увеличь масштаб. | keys.zoom_in | keys.zoom_in | 1.00 | только план | succeeded | — | 362.8 | ✓ |
| 44 | blind | Открой Mission Control. | keys.mission_control | keys.mission_control | 1.00 | только план | succeeded | — | 852.4 | ✓ |
| 45 | blind | Вызови спотлайт. | keys.spotlight | keys.spotlight | 1.00 | только план | succeeded | — | 322.9 | ✓ |
| 46 | blind | Сколько будет триста сорок пять умножить на двенадцать? | calc.eval | calc.eval | 0.98 | только план | succeeded | — | 1142.8 | ✗ |
| 47 | blind | Скажи, сколько будет 70 килограммов в фунтах. | convert.unit | — | — | только план | не маршрутизировано | — | — | ✗ |
| 48 | blind | Кинь кубик, пусть судьба решит. | random.dice | — | — | только план | не маршрутизировано | — | — | ✗ |
| 49 | blind | Который сейчас час в Токио? | time.city | time.city | 1.00 | только план | succeeded | — | 1099.6 | ✓ |
| 50 | blind | Поставь таймер на пятнадцать минут. | timer.start | timer.start | 1.00 | только план | succeeded | — | 1144.4 | ✓ |
| 51 | blind | Заведи таймер на 25 минут, буду готовить. | timer.start | — | — | только план | не маршрутизировано | — | — | ✗ |
| 52 | blind | Сколько там ещё осталось по таймеру? | timer.status | — | — | только план | не маршрутизировано | — | — | ✗ |
| 53 | blind | Приостанови музыку. | media.pause | media.pause | 1.00 | только план | succeeded | — | 438.4 | ✓ |
| 54 | blind | Давай следующий трек. | media.next | media.next | 1.00 | только план | succeeded | — | 412.1 | ✓ |
| 55 | blind | А что сейчас играет? | media.now | media.now | 1.00 | только план | succeeded | — | 523.1 | ✓ |
| 56 | blind | Включи мне что-нибудь у Земфиры. | media.search | — | — | только план | не маршрутизировано | — | — | ✗ |
| 57 | blind | Выбери в меню пункт Экспортировать как PDF. | menu.click | menu.click | 0.98 | только план | succeeded | — | 856.8 | ✓ |
| 58 | blind | В Предпросмотре нажми пункт меню Обрезать. | menu.click_in_app | menu.click_in_app | 0.97 | только план | succeeded | — | 2493.6 | ✓ |
| 59 | blind | Запиши заметку: купить молоко и хлеб. | notes.new | notes.new | 0.98 | только план | succeeded | — | 1205.4 | ✓ |
| 60 | blind | Remind me in twenty minutes to call mom. | reminders.in | reminders.in | 0.98 | только план | succeeded | — | 313.3 | ✓ |
| 61 | blind | Поставь в календарь созвон с Димой на полчаса. | calendar.event | calendar.event | 0.98 | только план | succeeded | — | 988.0 | ✗ |
| 62 | blind | Напиши письмо Ивану, что отчёт будет готов завтра. | mail.to | mail.to | 0.96 | только план | succeeded | — | 1041.8 | ✓ |
| 63 | blind | Отправь Маше сообщение, что я опаздываю. | msg.send | msg.send | 0.96 | только план | succeeded | — | 1286.8 | ✓ |
| 64 | blind | Set the volume to forty percent. | vol.set | vol.set | 1.00 | только план | succeeded | — | 286.8 | ✓ |
| 65 | blind | Прибавь громкость на десять. | vol.up_by | vol.up_by | 1.00 | только план | succeeded | — | 1185.7 | ✓ |
| 66 | blind | Что-то слишком громко, сделай потише. | vol.down | — | — | только план | не маршрутизировано | — | — | ✗ |
| 67 | blind | Выруби звук. | vol.mute | vol.mute | 1.00 | только план | succeeded | — | 243.7 | ✓ |
| 68 | blind | Яркость на 70 процентов. | bright.set | bright.set | 1.00 | только план | succeeded | — | 895.9 | ✓ |
| 69 | blind | Сделай экран поярче. | bright.up | bright.up | 1.00 | только план | succeeded | — | 633.1 | ✓ |
| 70 | blind | Включи тёмную тему. | appearance.dark | appearance.dark | 1.00 | только план | succeeded | — | 931.0 | ✓ |
| 71 | blind | Не беспокоить включи, у меня созвон. | dnd.on | — | — | только план | не маршрутизировано | — | — | ✗ |
| 72 | blind | Выключи вай фай. | wifi.off | wifi.off | 1.00 | только план | succeeded | — | 648.1 | ✓ |
| 73 | blind | Мы вообще подключены к вайфаю? | wifi.status | — | — | только план | не маршрутизировано | — | — | ✗ |
| 74 | blind | Lock the screen. | power.lock | power.lock | 1.00 | только план | succeeded | — | 173.8 | ✓ |
| 75 | blind | Перезагрузи мак. | power.restart | power.restart | 1.00 | только план | succeeded | — | 385.7 | ✓ |
| 76 | blind | Сделай скрин шот области. | screenshot.area | screenshot.area | 1.00 | только план | succeeded | — | 1040.8 | ✓ |
| 77 | blind | Сфоткай экран и закинь в буфер обмена. | screenshot.clipboard | — | — | только план | не маршрутизировано | — | — | ✗ |
| 78 | blind | Не давай маку засыпать, я скачиваю фильм. | caffeinate.on | — | — | только план | не маршрутизировано | — | — | ✗ |
| 79 | blind | How much battery do I have left? | info.battery | — | — | только план | не маршрутизировано | — | — | ✗ |
| 80 | blind | Много ли свободного места на диске? | info.disk | info.disk | 1.00 | только план | succeeded | — | 967.3 | ✓ |
| 81 | blind | Какое сегодня число? | info.date | info.date | 1.00 | только план | succeeded | — | 639.4 | ✓ |
| 82 | blind | Скажи мой айпи адрес. | info.ip | info.ip | 1.00 | только план | succeeded | — | 854.0 | ✓ |
| 83 | blind | Открой настройки блю тус. | settings.open_pane | — | — | только план | не маршрутизировано | — | — | ✗ |
| 84 | blind | Открой системные настройки. | settings.open | app.open | 1.00 | только план | succeeded | — | 1379.9 | ✗ |
| 85 | blind | Зайди на Википедию. | web.open_site | web.open_site | 0.99 | только план | succeeded | — | 490.8 | ✓ |
| 86 | blind | Мне нужен Reddit, открой его. | web.open_site | — | — | только план | не маршрутизировано | — | — | ✗ |
| 87 | blind | Открой ютюб в брэйве. | web.open_site_in_browser | menu.click_in_app | 0.93 | только план | succeeded | — | 1449.7 | ✗ |
| 88 | blind | Открой адрес docs.python.org. | web.open_url | web.open_url | 0.99 | только план | succeeded | — | 1299.6 | ✓ |
| 89 | blind | Найди на гит хабе репозиторий pytorch. | web.search_site | web.search_site | 0.98 | только план | succeeded | — | 1149.6 | ✗ |
| 90 | blind | Открой Кинопоиск и найди там Интерстеллар. | web.open_and_search | web.open_and_search | 0.98 | только план | succeeded | — | 2235.5 | ✓ |
| 91 | blind | Google how to center a div. | web.google | web.google | 0.98 | только план | succeeded | — | 326.4 | ✓ |
| 92 | blind | Построй маршрут до аэропорта Домодедово. | web.maps_route | web.maps_route | 0.98 | только план | succeeded | — | 1174.8 | ✓ |
| 93 | blind | Переведи на немецкий «где находится вокзал». | web.translate | web.translate | 0.98 | только план | succeeded | — | 1082.2 | ✓ |
| 94 | blind | What's the weather like in London? | web.weather | web.weather | 1.00 | только план | succeeded | — | 410.1 | ✓ |
| 95 | blind | Найди видео про настройку Docker. | web.youtube_video | web.youtube_video | 0.98 | только план | succeeded | — | 1113.8 | ✓ |
| 96 | blind | Сверни это окно. | win.minimize | win.minimize | 1.00 | только план | succeeded | — | 538.8 | ✓ |
| 97 | blind | Поставь окно в левую половину экрана. | win.left | win.left | 1.00 | только план | succeeded | — | 822.8 | ✓ |
| 98 | blind | Перекинь это окно на второй монитор. | win.next_display | win.next_display | 1.00 | только план | succeeded | — | 863.7 | ✓ |
| 99 | blind | Закрой все окна Safari. | win.close_all | win.close_all | 1.00 | только план | succeeded | — | 908.4 | ✓ |
| 100 | blind | Сколько у меня мониторов подключено? | display.count | display.count | 1.00 | только план | succeeded | — | 732.7 | ✓ |
| 101 | seen | открой Brave | app.open | app.open | 1.00 | только план | succeeded | — | 253.9 | ✓ |
| 102 | seen | открой Калькулятор | app.open | app.open | 1.00 | только план | succeeded | — | 345.0 | ✓ |
| 103 | seen | скрой Калькулятор | app.hide | app.hide | 1.00 | только план | succeeded | — | 313.3 | ✓ |
| 104 | seen | открой Заметки и Календарь | app.open_parallel | app.open_parallel | 1.00 | только план | succeeded | — | 1239.5 | ✓ |
| 105 | seen | открой настройки звука | settings.open_pane | settings.open_pane | 1.00 | только план | succeeded | — | 891.7 | ✓ |
| 106 | seen | открой папку Загрузки | fs.open_folder | fs.open_folder | 1.00 | только план | succeeded | — | 728.5 | ✓ |
| 107 | seen | открой папку Документы | fs.open_folder | fs.open_folder | 1.00 | только план | succeeded | — | 747.2 | ✓ |
| 108 | seen | какая громкость | vol.get | vol.get | 1.00 | только план | succeeded | — | 239.3 | ✓ |
| 109 | seen | переключись на Telegram | app.activate | app.activate | 1.00 | только план | succeeded | — | 538.3 | ✓ |
| 110 | seen | текущая папка Finder | fs.front_folder | fs.front_folder | 1.00 | только план | succeeded | — | 476.1 | ✓ |
| 111 | seen | громкость 30 | vol.set | vol.set | 1.00 | только план | succeeded | — | 212.4 | ✓ |
| 112 | seen | поставь громкость на 50 процентов | vol.set | vol.set | 1.00 | только план | succeeded | — | 663.4 | ✓ |
| 113 | seen | сделай потише | vol.down | vol.down | 1.00 | только план | succeeded | — | 216.2 | ✓ |
| 114 | seen | выключи звук | vol.mute | vol.mute | 1.00 | только план | succeeded | — | 243.8 | ✓ |
| 115 | seen | включи тёмную тему | appearance.dark | appearance.dark | 1.00 | только план | succeeded | — | 568.1 | ✓ |
| 116 | seen | включи светлую тему | appearance.light | appearance.light | 1.00 | только план | succeeded | — | 588.4 | ✓ |
| 117 | seen | заблокируй экран | power.lock | power.lock | 1.00 | только план | succeeded | — | 272.7 | ✓ |
| 118 | seen | сделай скриншот | screenshot.full | screenshot.full | 1.00 | только план | succeeded | — | 229.8 | ✓ |
| 119 | seen | сколько заряда | info.battery | info.battery | 1.00 | только план | succeeded | — | 219.9 | ✓ |
| 120 | seen | поставь таймер на 5 минут | timer.start | timer.start | 1.00 | только план | succeeded | — | 587.3 | ✓ |
| 121 | seen | сколько будет 15 процентов от 200 | calc.eval | calc.eval | 0.98 | только план | succeeded | — | 632.6 | ✓ |
| 122 | seen | переведи 10 километров в мили | convert.unit | convert.unit | 1.00 | только план | succeeded | — | 667.1 | ✓ |
| 123 | seen | открой в Brave YouTube и найди ролик про Unreal Engine | web.search_site_in_browser | web.search_site_in_browser | 0.98 | только план | succeeded | — | 1149.7 | ✓ |
| 124 | seen | найди на YouTube макбук | web.search_site | web.search_site | 0.98 | только план | succeeded | — | 585.9 | ✓ |
| 125 | seen | открой apple.com | web.open_site | web.open_site | 1.00 | только план | succeeded | — | 273.6 | ✓ |
| 126 | seen | открой GitHub в Brave | web.open_site_in_browser | web.open_site_in_browser | 1.00 | только план | succeeded | — | 830.5 | ✓ |
| 127 | seen | погода в Москве | web.weather | web.weather | 1.00 | только план | succeeded | — | 296.7 | ✓ |
| 128 | seen | построй маршрут до аэропорта | web.maps_route | web.maps_route | 0.98 | только план | succeeded | — | 705.9 | ✓ |
| 129 | seen | новая вкладка | br.tab.new | br.tab.new | 1.00 | только план | succeeded | — | 200.2 | ✓ |
| 130 | seen | закрой вкладку | br.tab.close | br.tab.close | 1.00 | только план | succeeded | — | 239.9 | ✓ |
| 131 | seen | закрой все остальные вкладки | br.tabs.close_others | br.tabs.close_others | 1.00 | только план | succeeded | — | 797.8 | ✓ |
| 132 | seen | закрой вкладки про YouTube | br.tabs.close_word | br.tabs.close_word | 0.98 | только план | succeeded | — | 784.3 | ✓ |
| 133 | seen | перейди на вкладку GitHub | br.tab.goto_title | br.tab.goto_title | 0.98 | только план | succeeded | — | 621.4 | ✓ |
| 134 | seen | перейди на вкладку 3 | br.tab.goto_index | br.tab.goto_index | 1.00 | только план | succeeded | — | 570.6 | ✓ |
| 135 | seen | закрепи вкладку | br.tab.pin | br.tab.pin | 1.00 | только план | succeeded | — | 226.9 | ✓ |
| 136 | seen | обнови страницу | br.tab.reload | br.tab.reload | 1.00 | только план | succeeded | — | 227.4 | ✓ |
| 137 | seen | сверни окно | win.minimize | win.minimize | 1.00 | только план | succeeded | — | 183.8 | ✓ |
| 138 | seen | окно влево | win.left | win.left | 1.00 | только план | succeeded | — | 151.6 | ✓ |
| 139 | seen | сколько мониторов | display.count | display.count | 1.00 | только план | succeeded | — | 236.0 | ✓ |
| 140 | seen | включи музыку | media.play | media.play | 1.00 | только план | succeeded | — | 259.6 | ✓ |
| 141 | seen | что играет | media.now | media.now | 1.00 | только план | succeeded | — | 145.5 | ✓ |
| 142 | seen | покажи последнюю загрузку | fs.reveal_latest_download | fs.reveal_latest_download | 1.00 | только план | succeeded | — | 599.9 | ✓ |
| 143 | seen | удали выбранное | fs.trash_selected | fs.trash_selected | 1.00 | только план | succeeded | — | 205.4 | ✓ |
| 144 | seen | что в буфере обмена | clip.read | clip.read | 1.00 | только план | succeeded | — | 415.4 | ✓ |
| 145 | seen | нажми command s | keys.press | keys.press | 0.99 | только план | succeeded | — | 380.5 | ✓ |
| 146 | seen | нажми энтер | keys.press | keys.press | 0.99 | только план | succeeded | — | 192.6 | ✓ |
| 147 | seen | прокрути вниз | keys.scroll_down | keys.scroll_down | 1.00 | только план | succeeded | — | 220.0 | ✓ |
| 148 | seen | отмени | keys.undo | keys.undo | 1.00 | только план | succeeded | — | 67.8 | ✓ |
| 149 | seen | в Notes нажми меню Новая папка | menu.click_in_app | menu.click_in_app | 0.98 | только план | succeeded | — | 850.8 | ✓ |
| 150 | seen | напомни через 10 минут позвонить маме | reminders.in | reminders.in | 0.98 | только план | succeeded | — | 588.0 | ✓ |
