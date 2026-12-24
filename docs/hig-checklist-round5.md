# HIG-чеклист раунда 5 (Mole GUI, macOS 27)

Источник: `.agents/skills/hig42-design/` (SKILL.md + references/). Цитаты — дословно из
reference-страниц скила; колонка «где» — файлы и скриншоты раунда 5
(`docs/ui-screenshots/`). Отклонения помечены **deliberate deviation** с обоснованием.

## §8 Empty states, loading, errors, launch (macos-components.md)

> «**Loading**: show something as soon as possible (placeholders); beyond a second or two,
> use a progress indicator; **use determinate progress whenever you can**; keep progress
> accurate; **avoid vague descriptions like "Loading…"** — say specifically what's
> happening; if it can be interrupted, offer Cancel; **don't switch from a spinner to a
> progress bar**…»

- Analyze: скан показывает индикатор, elapsed-время тикером 1 раз в секунду и Cancel
  (`AnalyzeView.loadingPane` / `scanningBanner`, `analyze.elapsed`); путь скана в подписи.
  Скриншоты: `analyze-loading-light.png`.
- Apps: apply-прогресс determinate (done/total) со строкой обрабатываемого пути
  (`OperationPanel.progressBody`, `context.reportProgress(current:)`).
- Clean/Optimize preview-загрузка — индикатор с конкретной подписью фазы.

> «**Errors**: show them next to the problem; don't blame; explain how to fix it;
> **no "oops" or "whoops"**; **don't use "we"**; no machine-speak…»

- Analyze failure pane (`AnalyzeView.errorPane`): текст проблемы рядом с местом скана,
  объяснение как починить (`analyze.error.hint` / `timedOutHint` / `unavailableHint`),
  ряд кнопок: secondary «Выбрать другое место» слева, primary «Повторить» справа.
  Скриншоты: `analyze-failure-light.png`, `analyze-failure-dark.png`.
- Apps/Optimize/Clean failure-панели — тот же паттерн (текст + объяснение + retry).

> «**Empty states**: give a clear next step, ideally with a button; use
> `ContentUnavailableView`…»

- Все пустые/cancelled-панели — `EmptyStatePane` / `ContentUnavailableView` с одним
  prominent-действием внутри компонента (`apps-empty-light.png`, `optimize-empty-light.png`).

## §6.1 Buttons (macos-components.md)

> «**At most 1–2 prominent buttons per screen**; convey importance with style, not size.»

- Один prominent на фазу: idle → «Предпросмотр»; previewReady → «Применить…» (или
  concrete-глагол); confirming → confirm-кнопка. Остальные ряды — bordered.

> «macOS: **buttons that open another window/view get a trailing "…" in the title**;
> square (+/−) buttons contain only icons and go inside a view; … button order puts
> confirm on the right with Cancel to its left.»

- «Удалить и очистить «ChatGPT»…» — trailing «…» у кнопки-перехода к подтверждению
  (`apps.confirm.action`); confirm справа, «Отмена» слева
  (`apps-detail-confirm-light.png`).
- Failure-ряд: secondary слева, primary справа (см. §8 выше).
- Квадратный «−» whitelist-редактора — только иконка внутри представления
  (раунд 4, deliberate deviation: `.bordered` не бывает квадратной — оболочка вручную).

> «Icon buttons need a tooltip (`.help("...")`) and an accessibility label…»

- Шеврон CLI-карточки — полновесная строка-переключатель с `.help` и
  `.accessibilityLabel` (`apps.cliOutputShow` / `apps.cliOutputHide`); статус-айтем
  MenuBarExtra — `.accessibilityLabel` на Image (§3.2 ниже).

## §6.2 Toggle-style controls (macos-components.md)

> «Checkbox | **The default choice**; use when there's hierarchy (indented child
> settings); can have a mixed state» … «All three belong only in the content area,
> not in the toolbar.»

- Menu-bar панель: «Показывать в Dock» и «Запускать при входе» — checkbox в content
  area, не в toolbar (`menubar-light.png`, `menubar-dark.png`).
- **Deliberate deviation**: строки Optimize-drill без checkbox — CLI не имеет
  per-task выбора (`mo optimize` гонит весь набор), checkbox солгал бы; anatomy
  (dividers, Headline-хедер, meta trailing, hit ≥28) при этом как у Clean drill
  (`optimize-drill-light.png`).

## §4.1 charts-live-data (charts-live-data.md)

> «**Don't rely on color alone** to distinguish data or convey important information.
> Pair it with shapes or patterns…»
> «Separate adjacent color blocks …»

- Treemap: тайлы — вертикальный градиент fill→shade-токен (доминирующий объект не
  плоская цветная плита; светлая подпись читается на тёмной половине), палитра —
  токены light/dark, stroke-разделители между тайлами; данные дублируются рядами
  под картой (icon → name → % → size → «Открыть») (`analyze-loaded-light.png`,
  `analyze-loaded-dark.png`).
- Optimize-строки: symbol + текстовая мета вида строки (`optimize.kind.*`) — цвет
  никогда не единственный носитель.

## §1.3 typography (typography-layout.md)

> «Body | Regular | 13 | 16 | Semibold» / «Headline | **Bold** | 13 | 16 | Heavy»

- Имена/значения строк — Body 13; meta — Caption secondary; хедеры секций — Headline;
  breadcrumb: сегменты-ссылки secondary, текущий компонент Body semibold
  (`AnalyzeView.breadcrumbs`); key-value карточка Apps: label Caption secondary,
  value Body (`apps-detail-light.png`).

## §5.1 Minimum control sizes (typography-layout.md)

> «macOS | 28×28 | 20×20» … «These are hit areas; the visual can be smaller — make up
> the difference with padding or `.contentShape()`.»

- Menu-строки панели, drill-строки, строки CLI-карточки, toggle-строки — hit ≥28pt
  (`minHeight: 28` + `.contentShape(Rectangle())`).

## §3 Menu bar extras (macos-components.md)

> «**Clicking shows a menu by default**; use the window style only when the
> functionality is too complex for a menu.» … «**Make the main functionality reachable
> elsewhere too** (main window, Settings, Dock menu).»

- Панель — window style: мониторинг-панель с метриками, действиями и toggles —
  «too complex for a menu» (§3.2: «.window (only for information-dense monitoring
  panels)»). Все действия панели продублированы в окне приложения.
- Анатомия панели (R5-5): заголовок + статус shape+text; key-value метрики без
  карточек; menu-style строки с hover-highlight; quick scan первой строкой действия с
  description caption secondary; «Выйти из Mole GUI» внизу после divider.

## §7 Keyboard (macos-components.md)

> «Common standards: ⌘, Settings, ⌘Q Quit, ⌘W Close …»

- «Выйти из Mole GUI» — ⌘Q (`menuRow("quit", …).keyboardShortcut("q")`);
  подтверждение — Esc (cancelAction) без default-shortcut у apply.

## §9.2 Reduce Motion (macos-components.md)

- Phase-переходы — `.smoothPhaseChange` (cross-fade), под Reduce Motion мгновенно
  (паттерн раундов 3–4, не менялся в R5).

## Deliberate deviations (сводно за раунд 5)

1. **Optimize-строки без checkbox** — CLI не выбирает задачи поштучно (§6.2 ниже
   правила: checkbox был бы неточным; anatomy сохранена).
2. **Status-лейбл MenuBarExtra** при связке «настройка dark + система light» рисуется
   светлыми глифами: лейбл наследует appearance окон приложения; per-view
   `preferredColorScheme`, environment colorScheme и переопределение appearance у
   NSStatusBarButton не берётся (проверено живьём). Панель и окна следят за настройкой
   корректно (`WindowAppearanceSync` в `MenuBarView.swift`); контраст лейбла в этой
   связке снижен — задокументировано как платформенное ограничение.
3. **Toolbar glass-chip** (раунды 1–2) — platform reality macOS 27 (Finder), подтверждено
   пользователем ранее.

## Живые проверки раунда 5

- Складывание/разворачивание: CLI-карточка Apps переключается реальным кликом мыши
  (CGEvent, центр строки) — App (ChatGPT) и Cask (Blender); DisclosureGroup раунда 3
  заменён строкой-переключателем (диагноз R5-1b: hit-регион рассинхронизирован).
  Замечание-риск: первый клик сразу после phase-перехода иногда глотается
  (наблюдено дважды), повторный — всегда; AXPress работает всегда.
- Back-пилюли и титулы drill-pane (Analyze/Optimize/Apps) — работают (раунд 3,
  перепроверено в R5-прогонах: титул = имя задачи/приложения, «Назад» возвращает).
- Таймаут: `scan(…, timeout_secs:)` — 600s выбранный путь / 180s стандартные места
  (`core/src/analyze.rs`, `AnalyzeCheck.checkTimeoutBound`); elapsed-тикер и Cancel
  живьём (`analyze-loading-light.png`).
- Cask: `mo uninstall --dry-run` в 1.77.0 возвращает exit 0 с полным планом
  (personal data секция); фикстура пересобрана из живого capture
  (`docs/cli-fixtures/1.77.0/apps-cask-preview.stdout.txt`), Rust-тесты apps-модуля —
  16 passed; `docs/parity.md` §3.2 обновлён.
- Menu-bar панель light/dark — скриншоты `menubar-light.png`, `menubar-dark.png`;
  login-item ошибка локанализована («Служба автозапуска недоступна.» видна на обоих).
