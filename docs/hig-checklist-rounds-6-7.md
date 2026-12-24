# HIG-чеклист раундов 6–7 (Mole GUI, macOS 27)

Продолжение `docs/hig-checklist-round5.md`. Цитаты — дословно из
`.agents/skills/hig42-design/` (SKILL.md + references/). Отклонения помечены
**deliberate deviation**. Живые проверки — раздел «Живые проверки» внизу.

## Раунд 6 (микро-находки ревью раунда 5)

### M1 — держатели состояний переживают тики модели

AppModel пробрасывает `objectWillChange` всех подмоделей (монитор — раз в
2 с, `StatusMonitor.swift`); RootView наблюдает модель и на каждый тик
заново инициализирует pane. View-local `@ObservedObject`-держатели
пересоздавались этим инициализатором: раскрытая CLI-карточка схлопывалась,
паттерн whitelist стирался, hover гас, диалог очистки закрывался.

Фикс: все четыре держателя (`CliOutputDraftState`, `PatternDraftState`,
`MenuRowHoverState`, `ClearConfirmationState`) переведены на `@StateObject` —
autoclosure выполняется один раз на identity view, объект переживает
реинициализацию struct'а. Тот же паттерн, что у `DrillNavigation` /
`DrillHoverState` в AppModel.

Цитата принципа (references/accessibility.md, три требования HIG):
> «**Intuitive** (familiar, **consistent interactions**), Perceivable
> (never convey information in only one way), Adaptable (respond to system
> settings).»

Состояние, введённое пользователем, обязано вести себя согласованно между
перерисовками — иначе взаимодействие «не familiar». Внутренний прецедент —
комментарий `DrillNavigation` в `MoleGUI/Services/AppModel.swift`:
держатель состояния вынесён из view именно потому, что pane пересоздаётся.

### L2 — первый клик по переключателю CLI-карточки

Первоначальная находка раунда 5 («первый клик иногда глотается») после M1
перепроверена: 5 повторов первого клика сразу после phase-перехода.
Результат — в «Живых проверках». При остаточных глотках cross-fade
(`smoothPhaseChange`, `SectionViews.swift`) сужается на текстовые фазы,
не на hit-регионы.

### I3 — confirm-пара справа

> macos-components.md §6.1: «**button order puts confirm on the right with
> Cancel to its left**».

Пара в confirmation card прижата вправо (`HStack { Spacer(); Cancel;
Primary }`, `OperationPanel.swift`), как в idle-фазе и как кнопки системных
sheet; порядок Отмена/primary сохранён.

### I4 — dark-кадр фазы loading

Документированное ограничение харнесса (микро-раунд 8, Q2): dark-кадр
фазы loading не снят — две попытки (меню-команда «Пересканировать» и
CTA + NSOpenPanel с go-to-путём) не попали фазу в окно опроса: скан
завершался быстрее цикла. Вёрстка фаз одна с light — единственный
`loadingPane` (`AnalyzeView.swift`), доказана кодом и light-кадром раунда 5
`docs/ui-screenshots/analyze-loading-light.png`. Прежнее содержимое
`analyze-loading-dark.png` (Settings в dark с dock/login-тумблерами и
ошибкой login item) сохранено как `docs/ui-screenshots/settings-dark-r7-3b.png`
— доказательство R7-3(b); idle-панель — `analyze-idle-dark.png`.

## Раунд 7 (фидбэк пользователя)

### R7-1 — суммарный размер к удалению

Карточка деталей Apps показывала только размер апп-бандла; удаляется же
апп + все остаточные файлы. Фикс: строка «Всего к удалению» =
`AppRemovalPreview.totalBytes` (сумма размеров всех preview-items,
считается в core при разборе превью — нового скана нет), тот же
`localizedByteLabel` + `monospacedDigit`; confirmation-текст состава
называет сумму («Состав: приложение «X» и его остаточные файлы — всего Y»).

Строка размера переименована в «Размер приложения» (deliberate choice из
двух предложенных): значение — размер бандла, а не итог удаления; label
обязан называть ровно то, что показывает.

> macos-components.md §2: «Edit menu: Undo/Redo should **name what they
> act on** ("Undo Typing"); don't call Delete "Clear" or "Erase."»

Принцип имён: подпись называет именно тот объект, к которому относится
значение; «Размер» рядом с новой суммой стал бы двусмысленным.

### R7-2 — строка «Выйти» в menu-bar

Высота строки действия: внутренний вертикальный padding 6→8 pt (строка
≈32 pt, в полосе 28–32); нижний отступ панели под последней строкой —
12 pt панели + 4 pt под строкой = 16 pt (≥10–12); divider перед
quit-группой сохранён (паттерн Tailscale/CodexBar).

> typography-layout.md §5.1: «macOS | 28×28 | 20×20 … These are hit areas;
> the visual can be smaller — make up the difference with padding or
> `.contentShape()`.»
> macos-components.md §2: «**within a group, either all items have icons
> or none do**» — все строки панели несут иконки.

Замер на живом окне и скриншот — в «Живых проверках».

### R7-3 — закрытие по действию + упрощение панели

(а) Action-строки («Открыть Mole GUI», «Настройки») закрывают панель:
`MenuBarExtra` window-style не даёт публичного dismiss, а захват hosting-
окна не сработал — representable-вид панели не получает `window` ни в
make, ни в update (проверено отладочным логом: «view has no window»).
Единственный dismiss, синхронный с presented-состоянием scene, — клик по
самому статус-айтему: `MenuBarPanelWindowHolder` находит `AXMenuBarItem` с
именем строки в собственном AX-дереве приложения и посит CGEvent-клик по
его центру — системный toggle закрывает панель. Прямой `orderOut` окна
оставлен safety-net'ом: он гасит панель, но рассинхронизирует presented-
состояние, и следующий клик по айтему «съедается» как toggle-off.

(б) Из панели убраны: «Быстрое сканирование» (+description), «Карта диска
(Analyze)», «Показывать в Dock», «Запускать при входе» (+ошибка login
item). Dock-тумблеры и ошибка login item покрыты Settings
(`SettingsView.swift`); disk map — это сайдбар Analyze основного окна;
quick scan удалён совсем (микро-раунд 8, Q1) как дубль Clean-превью —
тот же `mo clean --dry-run` и тот же сырой текст.

> macos-components.md §3.1, правило 6: «**Make the main functionality
> reachable elsewhere too** (main window, Settings, Dock menu).»
> macos-components.md §3.2: `.window` — «only for information-dense
> monitoring panels» — панель остаётся панелью мониторинга, не свалкой
> дублей.

### R7-4 — иконка и установка в /Applications

(а) Иконка генерируется программно существующим генератором репозитория
`scripts/make-icon.swift` (NSImage-отрисовка на сетке macOS, мотив
`sparkle`: rounded-rect градиент + глиф искры, читается на 16 px):
`xcrun swift scripts/make-icon.swift --motif sparkle --install` →
`MoleGUI/Resources/AppIcon.icns` (все размеры 16…1024 @1x/@2x через
iconutil). Базовый `Info.plist` несёт `CFBundleIconFile = AppIcon`,
поэтому и debug-бандл, и копия в /Applications показывают иконку;
`release.sh` registering переключён с `PlistBuddy Add` на `Set`
(идемпотентно — ключ уже в базовом plist).

> macos-components.md §3.1, правило 1 (про статус-айтем): иконка —
> template/SF-форма; для файла приложения действует тот же принцип
> читаемого силуэта на малых размерах.

(б) `scripts/install.sh`: build + `cp -R` в `/Applications` (+
`--resign` для повторной ad-hoc подписи; quit работающей копии в
/Applications перед заменой). TCC: копия в /Applications — другой bundle
path, Grants, выданные копии в `build/`, могут спроситься заново.

(в) Кадр: `docs/ui-screenshots/app-icon-finder.png` (Finder, выделение
«Mole GUI» в /Applications).

## Микро-раунд 8 (решение пользователя)

### Q1 — QuickScan удалён совсем

Дубль Clean-превью (тот же `mo clean --dry-run`, тот же сырой текст):
удалены `MoleGUI/Services/QuickScan.swift` и `tests/QuickScanCheck.swift`,
`quickScan`-держатель в AppModel, `clean_preview`/`QuickScanRunner` и
`run_clean_preview` в core; источники убраны из build.sh/release.sh.
`menu.quickScanClose` переименован в `operation.close` (значения en/ru не
меняются) — ключ подписывает кнопку закрытия trash-баннера AnalyzeView.

### Q3 — disk-строка панели

> macos-components.md §2: «Edit menu: Undo/Redo should **name what they
> act on** ("Undo Typing"); don't call Delete "Clear" or "Erase."»

Заголовок «/» не называет измеряемое. Паттерн карточки StatusView (R3/R5):
title = `metric.disk` («Disk»/«Диск»), mount-путь — в value после «·»
(`MenuBarView.swift`: `metricRow(..., l10n.string("metric.disk"),
percent + " · " + disk.mount)`). Живые кадры: `build/r8-panel-light.png`,
`build/r8-panel-dark.png`; AX-дамп панели: «Диск» / «94% · /» в light и
dark.

## Deliberate deviations

1. Статус-лейбл MenuBarExtra при «настройка dark + система light» —
   светлые глифы (платформенное ограничение, задокументировано в R5).
2. Optimize-строки без checkbox (CLI не выбирает задачи поштучно, R5).
3. QuickScan-сервис удалён совсем в микро-раунде 8 (Q1): дубль
   Clean-превью; вычищены `QuickScan.swift`, `QuickScanCheck.swift`,
   `clean_preview`/`QuickScanRunner`/`run_clean_preview` из core и
   списки источников build.sh/release.sh; `menu.quickScanClose`
   переименован в `operation.close`; parity-строка помечена удалённой.

## Живые проверки

Подтверждено (прогон раунда 6, инстанс на R7-сборке):

- **M1-B (диалог очистки History)**: диалог открыт и пережил 6 с удержания
  (два прогона): `B: dialog open: True`, `B: dialog after 6s: True`.
- **M1-H (hover-подсветка строки панели)**: кроп строки «Настройки» через
  `screencapture -R` до и после 6 с удержания курсора — побайтово
  идентичен: подсветка держится (`H: hover crop identical after 6s: True`).
- **M1-A (CLI-карточка)**: карточка свернута (`force_collapsed`), первый
  HID-клик по строке «Вывод CLI» открывает её
  (`A: first HID click opened card: True`), состояние переживает 6 с
  удержания (`A: after 6s hold, card open: True`) —
  `build/r6-r7-live4.log`.
- **M1-C (паттерн whitelist)**: `C: pattern typed: True`,
  `C: pattern after 6s: True` — `build/r6-r7-live2.log`.
- **L2 (первый клик сразу после phase-перехода)**: пять повторов, ни одного
  глотка: `[L21..L25] first click after transition opened: True` —
  `build/r6-r7-live4.log`.
- **R7-1 (сумма к удалению)**: карточка AppCleaner в previewReady —
  «Размер приложения» 7,3 МБ и «Всего к удалению» 9,1 МБ; ручная сумма
  строк превью (7,3 МБ + 127 КБ + 627 КБ + 639 КБ + 406 КБ + 4 КБ ≈ 9,1)
  совпадает с итоговой строкой — `build/r7-final.log`, кадр
  `build/probe-phase.png`.
- **R7-2 (геометрия строки «Выйти»)**: замер на живом окне —
  `row 'Выйти из Mole GUI': h=32.0pt, bottom gap to panel edge=12.0pt`,
  остальные строки 28 pt — `build/r7-final.log`; кадр
  `build/r7-menubar-simplified.png`.
- **R7-3 (a, b)**: состав панели — ровно три строки
  (`panel rows: ['Открыть Mole GUI', 'Настройки', 'Выйти из Mole GUI']`);
  клик по «Настройки» → `panels = 0` + окно «Настройки», клик по
  «Открыть Mole GUI» → `panels = 0` + окно «Status»; reopen-цикл работает
  (состояние toggle синхронно) — `build/r7-final.log`.
- **I4**: dark-кадр фазы loading — документированное ограничение
  харнесса (микро-раунд 8, Q2: две попытки, фаза вне окна опроса);
  вёрстка фаз одна с light (единственный `loadingPane`), light-кадр
  `analyze-loading-light.png` (раунд 5). Доказательство R7-3(b):
  `settings-dark-r7-3b.png` (Settings в dark с dock/login и ошибкой
  login item); idle-панель — `analyze-idle-dark.png`.
- **R7-4c**: кадр Finder с выделенной «Mole GUI» в /Applications и новой
  иконкой: `docs/ui-screenshots/app-icon-finder.png`; копия в /Applications
  обновлена фикс-сборкой (`scripts/install.sh`, `build/install-r7.log`).

Метод живых проверок (задокументировано для будущих раундов): имя кнопки
лежит в AXDescription; строки сайдбара — CGEvent-клик (`build/click_row.py`,
но из drill-состояния он не достаёт — там выход через «Назад»); панель
menu-bar — окно AXSystemDialog, открывается HID-кликом по статус-айтему
(AXPress срабатывает только когда приложение frontmost); длинные сессии
AX-клиента видят поддерево окна выборочно — каждый этап в свежем процессе
с повторными обходами. Подлог в поиске раунда 6: метка превью —
«Предпросмотр» (П-р-е-д-**п**…), а не «Предросмотр»; подстрока
«редросмотр» в ней не встречается.

Грабли верификации раундов 6–7: элементы за фолдом живут в AX-дереве, но
их HID-клик обязан попасть в отрисованный фрейм — окно enlarge'ится через
System Events (`set size of window 1`; путь через AXSize не работает:
`AXValueCreateCGSize` нет в pyobjc), а lazy-список Apps материализует
строки только у вьюпорта, поэтому цель ищется скроллом, а не фильтром
(AXValue-запись поля не fires'ит onChange; System Events `keystroke`
проходит через текущую раскладку клавиатуры). Колесо —
`CGEventCreateScrollWheelEvent` + `CGEventSetLocation` (у CGEventRef в этом
pyobjc нет `setLocation`). Confirm-пара существует лишь в фазе
`.confirming`: у Homebrew Cask нет apply- handler'а (`canApply == false`),
цель верификации — не-cask приложение.

- **R7-1 (confirmation-состав) + I3 (confirm-пара справа)**: карточка
  Mole GUI (не-cask, «Источник: App») в `.confirming` — «Размер
  приложения» 63,9 МБ + «Всего к удалению» 64,6 МБ (= сумма строк превью
  63,9 МБ + 688 КБ + 4 КБ); текст состава называет сумму: «Состав:
  приложение «Mole GUI» и его остаточные файлы — всего 64,6 МБ; всё
  перемещается в Корзину»; фреймы пары — «Отмена» (1083,625) слева и
  «Удалить и очистить «Mole GUI»…» (1164,625, prominent) справа, одна
  строка: `build/r7-sum12.log`; кадр
  `docs/ui-screenshots/apps-confirm-total.png`. Cask-приложения пары не
  показывают вовсе (нет apply-handler'а — deliberate: «Mole GUI не
  переносит Cask»).
