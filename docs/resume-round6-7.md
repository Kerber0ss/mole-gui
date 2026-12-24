# Точка продолжения: раунды 6–7 (Mole GUI)

Сессия остановлена по команде координатора (пользователь выключает компьютер).
Ни одного commit в рабочем дереве нет — всё в uncommitted-состоянии.

## Статус после отмены паузы (та же сессия, продолжение)

Пауза отменена координатором; работа продолжена в том же дереве. Закрыто
с момента паузы:

- M1-A живьём (первый HID-клик открывает CLI-карточку, 6 с держит),
  M1-C и L2 ×5 — все True: `build/r6-r7-live4.log`, `build/r6-r7-live2.log`.
- R7-2/R7-3 живьём: геометрия (32 pt, gap 12 pt) и dismiss по обеим
  action-строкам с синхронным reopen-циклом: `build/r7-final.log`.
- Механика dismiss переписана: захват hosting-окна не работал
  (representable-вид панели не получает `window`); теперь строка кликает
  статус-айтем через собственное AX-дерево (`MenuBarPanelWindowHolder.
  close(itemTitle:)` + CGEvent), `orderOut` по ширине окна — safety net.
- I4 снят (`docs/ui-screenshots/analyze-loading-dark.png`), /Applications
  обновлён фикс-сборкой (`build/install-r7.log`).
- Гейты: `build/build-r7k.log` exit 0 (последний прогон кода).

Итог продолжения: R7-1 confirmation-состав и I3 доказаны на Mole GUI
(не-cask): состав «…всего 64,6 МБ» = сумма строк превью; фреймы пары
(Отмена слева / prominent справа) в `build/r7-sum12.log`; кадр
`docs/ui-screenshots/apps-confirm-total.png`; кадр панели
`docs/ui-screenshots/menubar-simplified.png`. Финальный гейт
`build/build-final-r7.log` exit 0. Тикеты закрыты, отчёт координатору
отправлен. Раунды 6–7 сданы; дерево по-прежнему uncommitted.

## Гейты

- `./scripts/build.sh --check` — зелёный (последний полный прогон:
  `build/build-r7b.log`, exit 0; до этого `build/build-r7.log`, `build-r6-m1.log`).
- `python3 scripts/check-l10n-keys.py` — зелёный (входит в `--check`).
- `cargo test … apps::` — 16 passed (раунд 4; core в раундах 6–7 не менялся).

## Готово и проверено

### Код (раунды 6–7)

- **M1** — четыре view-local держателя переведены на `@StateObject`
  (autoclosure один раз на identity): `MoleGUI/Views/AppsView.swift`
  (`CliOutputDraftState`), `MoleGUI/Views/CleanView.swift`
  (`PatternDraftState`), `MoleGUI/Views/SectionViews.swift`
  (`ClearConfirmationState`), `MoleGUI/MenuBar/MenuBarView.swift`
  (`MenuRowHoverState`).
- **I3** — confirm-пара прижата вправо: `MoleGUI/Components/OperationPanel.swift`
  (`HStack { Spacer(); Cancel; Primary }`, порядок §6.1 сохранён).
- **R7-1** — `MoleGUI/Views/AppsView.swift`: строка «Всего к удалению»
  (`apps.removalPreview.totalBytes`, `localizedByteLabel` + monospacedDigit),
  переименование «Размер» → «Размер приложения», сумма в composition-тексте;
  колонка label расширена 90→110 pt. Строки: `apps.detail.sizeApp`,
  `apps.totalToRemove`, новый `apps.confirm.composition` (два %@) в
  `MoleGUI/Resources/{en,ru}.lproj/Localizable.strings`;
  `tests/AppsCheck.swift` — список ключей.
- **R7-2/R7-3** — `MoleGUI/MenuBar/MenuBarView.swift`: панель урезана до
  заголовка+статуса, метрик, «Открыть Mole GUI», «Настройки», divider,
  «Выйти» (⌘Q); quick scan / disk map / dock / login убраны (покрыты
  SettingsView); vertical padding строк 6→8; нижний отступ 12+4; dismiss
  через `MenuBarPanelWindowHolder` + `PanelWindowRecorder` (window.close());
  осиротевшие ключи вычищены из таблиц; `tests/StatusCheck.swift` — списки.
- **R7-4** — иконка: существующий генератор `scripts/make-icon.swift`
  (`--motif sparkle --install`) → `MoleGUI/Resources/AppIcon.icns`;
  `MoleGUI/App/Info.plist` → `CFBundleIconFile`; `scripts/release.sh`
  PlistBuddy `Add` → `Set` (идемпотентно); `scripts/install.sh` (новый):
  build + copy в /Applications + `--resign`. Копия в /Applications установлена.

### Живые проверки (уже доказано)

- **M1-B** — диалог очистки History пережил 6 с (`build/m1-verify.log`).
- **M1-C** — паттерн whitelist пережил 6 с (`build/r6-r7-live2.log`:
  `C: pattern typed: True`, `C: pattern after 6s: True`).
- **M1-H** — hover-подсветка строки панели держится (побайтово идентичные
  кропы через 6 с, там же лог).
- **R7-1 (сумма)** — карточка AppCleaner: «Размер приложения» 7,3 МБ,
  «Всего к удалению» 9,1 МБ = ручная сумма строк превью; кадр
  `build/probe-phase.png`.
- **R7-2 (геометрия)** — `build/r6-r7-live2.log`: строки 28/32 pt, нижний
  gap 12 pt (спецификация ≥28–32 и ≥10–12 выполнена); кадр
  `build/r7-menubar-simplified.png`.
- **R7-3 (a, b)** — там же: `panel rows: ['Открыть Mole GUI', 'Настройки',
  'Выйти из Mole GUI']`; клик «Настройки» → `panels = 0`, окно «Настройки»
  открыто (dismiss работает).
- **R7-4c** — кадр Finder с иконкой: `docs/ui-screenshots/app-icon-finder.png`.

### Документация

- `docs/hig-checklist-rounds-6-7.md` — цитаты скила по M1/I3/R7-1/R7-2/R7-3/
  R7-4 + раздел «Живые проверки» (часть строк вписана; остаток — по
  итогам цепочки 3).

## В процессе на момент остановки

Детаченная цепочка (nohup, переживает таймаут шелла):

```
zsh -c 'cd "/Users/miroslavbibik/AI/mole gui" && export M1_TARGET=AppCleaner \
  && { python3 build/m1_stage.py A; for i in 1 2 3 4 5; do python3 build/m1_stage.py L2 $i; done; \
      python3 build/r7_sum.py; python3 build/r7_panel.py; python3 build/r7_dark.py; } \
  > build/r6-r7-live3.log 2>&1' &
```

На момент паузы шёл этап **A** (лог `build/r6-r7-live3.log` был пуст).
Результаты этапов A / L2 ×5 / r7_sum / r7_panel (повтор open-row dismiss) /
r7_dark (кадр I4) — проверить в `build/r6-r7-live3.log` при возобновлении;
что-то могло закрыться до выключения.

## Что осталось до сдачи

1. Прочитать `build/r6-r7-live3.log`; недопройденные этапы догнать (команды
   ниже). Ожидаемые строки-свидетельства:
   - `A: first HID click opened card: True` + `A: after 6s hold, card open: True`;
   - пять `[L2n] first click after transition opened: True`;
   - `SUM:` — дамп карточки + confirmation + кадр `build/r7-confirm-total.png`;
   - `[PANEL] after open click: panels = 0 …`;
   - `DARK: screenshot docs/ui-screenshots/analyze-loading-dark.png`.
2. Если L2 даст глоток — запасной путь ревьюра: сузить `smoothPhaseChange`
   на текстовые фазы (не hit-регионы), `MoleGUI/Views/SectionViews.swift`.
3. Дописать «Живые проверки» в `docs/hig-checklist-rounds-6-7.md`.
4. Финальный `./scripts/build.sh --check` (после любых новых правок).
5. Отчёт координатору (agent `34ec231c`): файлы, живые проверки, HIG-цитаты,
   риски (deliberate deviations: статус-лейбл dark-setting/light-system;
   Optimize без checkbox; quick-scan сервис остаётся в коде/тестах).
6. Закрыть тикеты T01/T03/T04/T05, `paseo_progress_finish`.

## Точный способ возобновления

```bash
cd "/Users/miroslavbibik/AI/mole gui"
cat build/r6-r7-live3.log                      # что уже закрылось
# инстанс приложения (любой свежий старт подходит — этапы сами грузят каталог):
open "build/Mole GUI.app"; sleep 5
export M1_TARGET=AppCleaner
python3 build/m1_stage.py A                    # если A не закрыт
for i in 1 2 3 4 5; do python3 build/m1_stage.py L2 $i; done   # недостающие повторы
python3 build/r7_sum.py                        # если SUM не закрыт
python3 build/r7_panel.py                      # если open-row dismiss не закрыт
python3 build/r7_dark.py                       # если кадр I4 не снят
./scripts/build.sh --check
```

Каждый этап — отдельный процесс (см. грабли); запускать по одному, не
кликать приложение вручную во время этапа.

## Грабли этого хода

- Метка превью — «Пред**п**росмотр» (П-р-е-д-п…); рабочая подстрока —
  «просмотр». «Редросмотр» в ней не встречается — все «пропадания» кнопки
  в раунде 6 были этим.
- Имена кнопок лежат в AXDescription, не в AXTitle; матчеры читают только
  title+desc (чтение AXValue/AXHelp в длинных сессиях wedge-ит соединение).
- Длинная AX-сессия видит поддерево окна выборочно → один этап = один
  свежий процесс; параллельные ручной клик и чужой этап = движущаяся цель.
- Нумерация click_row: 1 Clean, 2 Apps, 3 Optimize, 4 Analyze, 5 Status,
  6 Настройки, 8 История. Окно по умолчанию при свежем запуске — Clean.
- `select()` в AppsModel сбрасывает running preview → лишний клик по
  сайдбару во время превью его убивает; `to_chatgpt_preview` теперь
  pane-first (refresh-ветка только на pane Apps).
- Элементы за фолдом: AX-фрейм ≠ отрисованный → перед HID-кликом
  `enlarge_window(win())` (1300 pt) + `scroll_into_view`.
- Превью ChatGPT (1,67 ГБ, запущено) медленное/зависает; цель верификации —
  AppCleaner (M1_TARGET).
- Monitor-тик ~2 с пробрасывает objectWillChange всех подмоделей; RootView
  реинициализирует pane на каждый тик — причина M1.
- `PlistBuddy Add` падает/дублирует ключ, если он уже в базовом plist →
  `Set` в release.sh.
- Шелл-инструмент убивает фоновые команды на 600 с → цепи через
  `nohup zsh -c '…' &`; `pkill -f` совпадает и с обёрткой, и с детьми.
