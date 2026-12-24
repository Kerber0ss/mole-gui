# Mole CLI 1.77.0 ↔ Mole GUI — аудит паритета

Дата: 2026-12-22. CLI: Homebrew Mole 1.77.0 (`/opt/homebrew/bin/mo`), macOS 27.3, arm64.
Репозиторий: `main` @ `f2d5995` (этапы 01–08 закоммичены, рабочее дерево чистое).
Этап 08 (Optimize) — `core/src/optimize.rs`, `OptimizeModel`/`OptimizeView`, `tests/OptimizeCheck.swift`;
`cargo test --locked` — 66 passed; `./scripts/build.sh --check` — exit 0, включая `optimize-check`.

Решение 2026-12-22 (после аудита): Clean переводится на полный паритет — применение выполняет
сам `mo clean`, GUI собственного удаления не делает (план — `PLAN.md` 06.1). Описанное ниже
поведение GUI Clean фиксирует состояние на момент аудита.

Метод: только чтение — `mo --help` и `--help` каждой команды, разбор `libexec`-скриптов
(`/opt/homebrew/Cellar/mole/1.77.0/libexec`: роутер `mole`, `bin/*.sh`, `lib/**/*.sh`, Go-бинарники
`analyze-go`/`status-go`), код GUI и Rust-мостов, фикстуры `docs/cli-fixtures/1.77.0/`.
Реальный apply/удаление не запускались; живые прогоны — только `--help`, `--version` и read-only
`mo optimize --dry-run` (exit 0, формат совпал с фикстурой; снимок в `build/parity/`, каталог gitignored).

Обозначения статуса: **есть** — паритет достигнут; **частично** — работает, но с отклонениями (перечислены);
**нет** — в GUI отсутствует; **н/д** — Применимо только к CLI (отклоняется самим CLI).

## 1. Факты CLI 1.77.0

### 1.1 Точка входа и маршрутизация

- `/opt/homebrew/bin/mo` → symlink → `Cellar/mole/1.77.0/bin/mo` → `libexec/mole` (bash-роутер, 512 строк).
- Роутер отказывается работать под root: `EUID=0` → stderr «Run Mole without sudo…» и exit 1.
  Отдельные операции сами запрашивают админ-права (см. 1.3).
- Непродуцируемый cwd → exit 1, кроме `--version/-V/version/--help/-h/help` (они отвечают из `/`).
- Досрочный диспетч (до `source lib/core/common.sh`):
  - `history …` → `bin/history.sh`;
  - `analyze|analyse|status …` → Go-бинарники `bin/analyze-go`/`bin/status-go`, если stdout/stderr не TTY
    или среди аргументов есть `--json/--ndjson/--watch/--help/-h/--version/-V/--list`.
    Иначе — `bin/analyze.sh`/`bin/status.sh` (обёртки с TUI).
- Команды роутера: `(без аргументов)` меню, `clean`, `uninstall`, `optimize|optimise`, `analyze|analyse`,
  `status`, `purge`, `installer`, `slim`, `touchid` (exec), `completion` (exec), `update`, `remove`,
  `help|--help|-h`, `version|--version|-V`. Неизвестная команда → stderr + exit 1.
- Глобальные флаги: `--debug` (export `MO_DEBUG=1`, детальнее логи) и `--` (конец опций, в парсинге
  uninstall). Переменные окружения управления: `MOLE_TEST_MODE`, `MOLE_SKIP_MAIN`, `MOLE_DRY_RUN`,
  `MOLE_DELETE_MODE`, `MOLE_DEBUG` — внутренние, в help не документированы.
- `mo` без аргументов → `check_for_updates` + интерактивное меню (↑↓/Enter или 1–5, `M` help, `V` версия,
  `T` TouchID, `U` update, `Q` выход; клавиши 1–5 запускают clean/uninstall/optimize/analyze/status).
- `mo update`: `--force|-f`, `--nightly`, `--help`; неизвестная опция → exit 1.
- `mo remove`: `--dry-run|-n`, `--help`; неизвестная опция → exit 1.

### 1.2 Окружение, файлы, логи

- Требуются `HOME` и `USER` в окружении дочернего процесса: без `USER` `mo optimize` даёт
  unbound-variable в stderr (exit 0 при dry-run, фикстура `optimize-missing-user.stderr.txt`).
- `~/.config/mole/`:
  - `whitelist` — защищаемые пути Clean (и slim: slim читает тот же файл);
  - `whitelist_optimize` (+ легаси `whitelist_checks`) — защищаемые элементы Optimize;
  - `purge_paths` — каталоги сканирования Purge (правится `mo purge --paths`, шаблон с комментариями);
  - `clean-list.txt` — экспорт целей dry-run Clean. **Побочный эффект даже у `--dry-run`**: файл обновляется
    (staging + rename); GUI следит за mtime и требует свежего preview (`listFresh`).
  - `install_channel` — канал установки (stable/nightly) для update-потока.
- `~/Library/Logs/mole/`: `mole.log`, `operations.log`, `deletions.log` — источники `mo history`;
  сохраняются при `mo remove`.
- `~/.cache/mole/`: `update_message` (кэш уведомления об обновлении для меню),
  `uninstall_app_metadata_v6` (+`.lock`) — кэш метаданных приложений, TTL 7 суток.
- Удаление: `mole_delete` (lib/core/file_ops.sh) — `MOLE_DELETE_MODE=trash|permanent`, по умолчанию
  **permanent** (`rm -rf`); невалидное значение → ошибка и return 1. `safe_remove`/`safe_sudo_remove`/
  `safe_find_delete` — примитивы clean/purge, всегда `rm -rf` (permanent). Uninstall выставляет
  `MOLE_DELETE_MODE=trash` по умолчанию (`--permanent` — обратно); slim явно `trash` для оригинала.

### 1.3 Права (sudo)

Модель: роутер никогда не root; каждая операция запрашивает админ-права сама.
`request_sudo_access` (lib/core/sudo.sh): TTY — пароль в терминале; не-TTY — диалог
`osascript display dialog … with hidden answer` («Mole»). Есть keep-alive сессии sudo
(`adopt_sudo_session`/`ensure_sudo_session`/`stop_sudo_session`).

- **Clean apply, TTY**: если sudo-сессия уже активна — принимается; иначе интерактивный запрос
  «System caches need sudo. Enter continue, Space skip» (Enter → аутентификация, ввод пароля с клавиатуры
  тоже принимается, Space → пропуск, ESC/QUIT → «Canceled», exit 0).
- **Clean apply, не-TTY (GUI)**: «Running in non-interactive mode» — принимается только уже активная
  sudo-сессия; иначе системная секция молча пропускается («System-level cleanup skipped, requires sudo»),
  пользовательская очистка продолжается автоматически. **Диалога пароля нет.**
- **Clean dry-run**: системная секция показывается только если sudo-сессия уже закеширована
  (`sudo -v`); иначе предупреждение «run `sudo -v && mo clean --dry-run` for full preview».
- **Clean apply**: `refuse_cleanup_without_write_access` — если `~/Library/Caches` или `~/Library/Logs`
  (или `--external` том) не записываемы → отказ, exit 1 (dry-run не проверяет).
- **Optimize apply**: `ensure_sudo_session "System optimization requires admin access"` (TTY-промпт или
  osascript-диалог в GUI-режиме). Отказ → `MOLE_OPTIMIZE_SUDO_AVAILABLE=false`, все sudo-задачи
  пропускаются с сообщением «Skipping sudo-required optimizations: admin access not granted».
  Dry-run: флаг по умолчанию `true`, чтобы список задач разворачивался полностью.
- **TouchID**: правит `/etc/pam.d/sudo_local` (Sonoma+) либо `/etc/pam.d/sudo` через sudo.
- **Update/remove**: могут запросить sudo для записи в каталог установки (зеркалит `needs_sudo` install.sh).

### 1.4 Команды: флаги, интерактивность, коды выхода, вывод

**`mo clean`** — флаги: `--dry-run|-n`, `--external PATH` (очистка метаданных смонтированного внешнего
тома; путь валидируется `validate_external_volume_target`), `--whitelist` (интерактивный редактор
`~/.config/mole/whitelist`), `--debug`, `-h`. Отклоняются с exit 1: `--select`, `--categories`,
`--exclude` («was removed in this release»), неизвестные опции и позиционные аргументы.
Вывод: текст (заголовки `=== Категория ===`, элементы `путь  # размер`, `# size unknown`), плюс экспорт
`clean-list.txt`. Категории include в т.ч. «Trash» (`clean_trash` — опорожняет `~/.Trash`, но защищённые
whitelist-элементы и кэши скомпилированных моделей не трогает). Apply: последовательное удаление
`safe_remove` (rm -rf), отмена по ESC (exit 0, статус idle), тайм-багет секций (пропуск с пометкой).
Exit: 0 в обычном случае (даже с пропусками), 1 при отказе по записи/флагам.

**`mo uninstall`** — флаги: `--list` (каталог; JSON при перенаправлении stdout, иначе таблица),
`--dry-run|-n`, `--permanent` (rm -rf вместо Корзины), `--with-data` / `--keep-data` (начальное состояние
выбора личных данных в ревью; клавиша `D` переключает выбор в TTY), `--debug`, `-h`, `--` (имена после
разделителя). `--whitelist` отклоняется (exit 1, «supported by: mo clean/optimize --whitelist»).
Имена приложений — позиционно; несколько имён → пакетное удаление.
Интерактив (TTY): селектор приложений (`lib/ui/app_selector.sh`), ревью данных (personal data remove/kept,
клавиша `D`), одно подтверждение «Remove N apps, size [Running]» перед sudo и удалением.
Не-TTY apply: гейт — «Uninstall confirmation needs an interactive terminal; no apps were removed»
(batch return 3); **ничего не удаляется**; процесс выходит 0, потому что вызывающий код проверяет только
`MOLE_UNINSTALL_FAILED_APPS` (прочитано по коду, эмпирически не запускалось). Не-TTY dry-run: план
печатается, «Dry run complete» (batch return 4), exit 0.
Запущенные приложения: метка `[Running]`, попытка мягкого выхода через osascript
(`tell application id … to quit`, best-effort, может зависнуть на промпте несохранённых данных).
Homebrew Cask: apply идёт через `brew uninstall --cask` **без `--zap`**, минует Корзину Mole.
Вывод dry-run: текст с ANSI (`✓ путь · размер`), заголовок с именем, которое вернул CLI.
Exit: 0 успех; 1 — сбой скана/нет совпадений/ упавшие приложения (`Warning: No application found matching…`
→ exit 1, проверено).

**`mo optimize`** — флаги: `--dry-run|-n`, `--whitelist` (редактор `whitelist_optimize`), `--debug`, `-h`.
Неизвестная опция (включая `--select`) → exit 1. Зависимость `bc` (нет → exit 1 «Install with: brew
install bc»). Сборка health-JSON обязательна (сбой/битый JSON → exit 1).
Поток: header → системное здоровье (`⚙ System …`) → давление памяти (`◎`) → «Performance diagnosis» →
задачи `➤ Имя` с строками-иконками: `○` план/dry-run, `✓` успех (apply), `◎` внимание, `☻` ошибка,
`-` недоступно, `•⊙⚙` инфо. Диагностика: смонтированные образы — предложение detach (TTY: Enter/Space;
не-TTY: только список, «Review these mounted images»). Apply: sudo-модель (1.3), задачи идут подряд,
результат каждой пишется в outcomes; incomplete outcomes → exit 1; падение одной задачи → exit 1, но
stdout содержит валидный отчёт и сводку после `======` (в т.ч. «Would apply N optimizations»,
«X unchanged | Y skipped | Z unavailable» в dry-run). Вывод — только текст, JSON нет.

**`mo analyze`** — Go-бинарник. Флаги: `--json` (для нескольких путей — JSONL, по значению на строку),
`-h`. TTY — интерактивная карта; не-TTY — JSON. Один путь → один JSON-объект
(`Size/TotalSize/DurationMs` int64, записи `name/path/size/status`, возможны `total_files`, `large_files`).
Exit: 0 успех; 1 — отсутствующий путь (error-объект в потоке, соседние пути валидны) или нечитаемый
каталог (пустой stdout, permission-ошибка в stderr). Отмена/таймаут — через обёртку `analyze.sh`.

**`mo status`** — Go-бинарник. Флаги: `--json` (один снимок), `--watch` (NDJSON-поток),
`--interval DURATION` (по умолчанию 1s), `--proc-cpu-alerts` (по умолчанию true),
`--proc-cpu-threshold PERCENT` (100), `--proc-cpu-window DURATION` (5m), `-h`.
TTY — интерактивный дашборд; не-TTY без флагов — одиночный JSON-снимок. В первом кадре watch поля могут
быть null. GUI использует `--watch --interval N --proc-cpu-alerts=false` (алерты выключены).

**`mo history`** — `--json`, `--limit N` (1–200; невалидный → exit 1), `-h`. Источники:
`operations.log` и `deletions.log`. JSON: объект `{logs (пути), limit, sessions, deletions}`; при пустом
HOME — пустые массивы. Человекочитаемый формат — текст (GUI его не воспроизводит).

**`mo purge`** — «Remove old project build artifacts». Флаги: `--paths` (интерактивный редактор
`~/.config/mole/purge_paths`), `--dry-run|-n`, `--include-empty` (каталоги артефактов нулевого размера),
`--yes` (очистка без подтверждения), `--debug`, `-h`. Каталоги по умолчанию: `~/www`, `~/dev`,
`~/Projects`, `~/GitHub`, `~/Code`, `~/Workspace`, `~/Repos`, `~/Development`, `~/Developer`,
`~/.codex/worktrees`, `~/.claude/worktrees`, `~/.t3/worktrees` (плюс настраиваемые).
Интерактив: выбор проектов в TTY. Не-TTY без `--yes` и не dry-run → «Purge requires confirmation. Run
mo purge in a terminal, or use --dry-run … and --yes …» stderr, exit 1 (outcome `cancelled`).
Исходы: `completed | incomplete | no_candidates | cancelled | scan_failed`; incomplete маппится в failed.
Удаление — `safe_remove` (rm -rf, необратимо).

**`mo installer`** — «Find and remove installer files (.dmg, .pkg, .iso, .xip, .zip)». Флаги:
`--dry-run|-n`, `--debug`, `-h`. Сканирование через `fd` (`--hidden --no-ignore --type f --max-depth N`).
Интерактив (TTY): пагинированное меню выбора, подтверждение «Delete N installers, size — Enter confirm,
ESC cancel». Удаление — `mole_delete` при unset `MOLE_DELETE_MODE` → **permanent**.
Коды выхода: 0 успех; 3 — cleanup incomplete (`INSTALLER_EXIT_INCOMPLETE`, сводка печатается);
4 — scan failed (`INSTALLER_EXIT_SCAN_FAILED`); таймаут в фазе удаления — сводка с «left in place,
retry mo installer» и rc фазы.

**`mo slim`** — «Remove the Intel code from universal apps on Apple Silicon». Флаги: `--dry-run|-n`,
`--debug`, `-h`. Каждый app сжимается на копии, которая обязана пройти `codesign --verify --deep
--strict` + `spctl --assess` (Gatekeeper) + проверку thin-arm64, затем заменяет оригинал; оригинал
уходит в Корзину (`MOLE_DELETE_MODE=trash mole_delete`). Оригиналы, которые Gatekeeper уже отвергает,
кандидатами не предлагаются. Whitelist-aware (`~/.config/mole/whitelist`). Обновление приложения
возвращает Intel-код. Интерактив: выбор приложений только в TTY; не-TTY без dry-run → печать списка
+ «Run mo slim in a terminal to choose apps», exit 0. Exit: 1 при упавших приложениях; preflight-сбой
→ 1. Вывод — текст (`[N/M] имя · размер`, причины skips в `--debug`).

**`mo touchid`** — подкоманды `enable | disable | status`, `--dry-run`, `-h`; без подкоманды —
интерактивное меню. Меняет PAM-конфиг sudo (`/etc/pam.d/sudo_local` на Sonoma+, иначе `/etc/pam.d/sudo`)
через sudo; `status` — только чтение.

**`mo completion`** — `bash | zsh | fish`; без аргумента — автодетект шелла и установка. `--dry-run` —
превью без записи. Пишет строку инициализации в rc-файл шелла (атомарная перезапись temp+rename в том же
каталоге, сохранение прав) либо, для fish, в `~/.config/fish/completions/` (+чистка старых записей в
`config.fish`).

**`mo update`** — `--force|-f` (переустановка последней stable), `--nightly` ( unreleased-сборка main),
`--help`. Поиск версии: GitHub + Homebrew; загрузка `curl -fsSL` с ретраями; переустановка через
install.sh-путь (может запросить sudo). Для nightly-установок уведомление в меню предлагает
`mo update --nightly`. Exit 0.

**`mo remove`** — `--dry-run|-n`, `--help`. Удаляет Mole с машины; `~/Library/Logs/mole` сохраняются.

### 1.5 Коды выхода (сводка)

| Вызов | Exit 0 | Exit 1 | Прочее |
| --- | --- | --- | --- |
| роутер: неизвестная команда / `sudo mo` / недоступный cwd | — | да | — |
| `clean --dry-run` | да (даже с пропусками; system-секция только при кэшированном sudo) | отказ по флагам/аргументам, неписабельные цели (apply) | apply: rc `perform_cleanup`; ESC → 0 |
| `uninstall --list` | да | сбой скана | — |
| `uninstall --dry-run NAME` | план | нет совпадений / сбой скана | не-TTY apply-гейт: ничего не удалено, процесс 0 |
| `uninstall NAME` (apply) | все удалены | упавшие приложения / сбой скана | TTY-only подтверждение |
| `optimize --dry-run` | отчёт (задачи могут быть failed/unavailable) | нет `bc`, битый health, `--select` | apply: 1 при падении задачи или incomplete outcomes, stdout валиден |
| `analyze --json` | да | отсутствующий путь / нечитаемый каталог | error-объект в JSON-потоке |
| `status --json/--watch` | да | — | поток NDJSON |
| `history --json` | да | невалидный `--limit` | — |
| `purge` | completed/no_candidates | не-TTY без `--yes`, scan_failed | incomplete → failed; `--dry-run`/`--yes` обходят гейт |
| `installer` | да | 3 = incomplete, 4 = scan failed | таймаут удаления — rc фазы + сводка |
| `slim` | да / список в не-TTY | упавшие приложения, preflight | — |
| `touchid/completion/update/remove` | да | — | — |

### 1.6 Форматы вывода (сводка)

| Команда | Формат |
| --- | --- |
| `clean` | текст (`=== Категория ===`, `путь  # размер`) + экспорт `~/.config/mole/clean-list.txt` (в т.ч. dry-run) |
| `uninstall --list` | JSON (поля `name`, `bundle_id`, `source`, `uninstall_name`, `path`, `size` — строка вида `108.8MB` или `--`) при pipe |
| `uninstall --dry-run` | текст с ANSI (`✓ путь · размер`) |
| `optimize` | только текст (`➤ задача`, иконки строк, сводка после `======`); JSON нет |
| `analyze --json` | JSON-объект на путь; JSONL при нескольких путях |
| `status --json` / `--watch` | JSON-снимок / NDJSON-поток |
| `history --json` | `{logs, limit, sessions, deletions}` |
| `purge/installer/slim/touchid/completion/update/remove` | текст |

## 2. Таблица паритета

Экраны GUI (рабочее дерево): «Clean» = `CleanView`/`CleanModel` + `core/src/clean.rs`;
«Apps» = `AppsView`/`AppsModel` + `apps.rs`; «Optimize» = `OptimizeView`/`OptimizeModel` + `optimize.rs`
(этап 08, закоммичен); «Analyze» = `AnalyzeView`/`AnalyzeModel` + `analyze.rs`;
«Status» = `StatusView` + `StatusMonitorModel` + `monitor.rs` (+ меню-бар `MenuBarView`);
«История» = `HistoryView`/`HistoryModel` + `history.rs` (SQLite); «Настройки» = `SettingsView`;
обнаружение CLI = `MoleCLI`/`MoleProbeModel` (`lib.rs`, `--version`).

| Команда/сценарий CLI | Текущий экран GUI | Статус | Что нужно доделать | Как проверить |
| --- | --- | --- | --- | --- |
| `mo --version` (обнаружение CLI) | `MoleProbeModel`: loading/установлен/ошибка/нет CLI; «Настройки» → Check again | есть | — | `BridgeCheck` в `build.sh --check`; ручной запуск из Finder |
| `mo` — интерактивное главное меню (TUI) | Боковая панель `RootView` (5 разделов + Настройки, История) | есть (эквивалент навигации) | — | ручной прогон GUI |
| `--debug` (глобальный флаг) | — | нет | опционально: проброс `--debug`/`MO_DEBUG` и показ диагностики в raw-output disclosure | новый fixture-тест в чеке раздела |
| `sudo mo …` (отказ root) | GUI никогда не запускает sudo; права запрашивает сам Mole | есть (обработано моделью) | — | код: сканеры собирают argv без sudo |
| `mo clean --dry-run` | «Clean»: категории, пути, размеры, итог; баннер устаревшего списка (`listFresh=false`) | есть | — | `CleanCheck` (`build.sh --check`, `--live`); fixture `clean.stdout.txt` |
| `mo clean` (apply) | «Clean»: подтверждение → один вызов `mo clean` (этап 06.1) | есть, кроме живого прогона | применяет сам CLI: безвозвратное `rm -rf`, системные кэши при admin-доступе, категория «Trash» (может опорожнить `~/.Trash`); scope (admin/user-level), отмена и сводка — из вывода CLI. Гейт до релиза: `destructive-clean` + `MOLE_GUI_CLEAN_APPLY` (+ `MOLE_GUI_ALLOW_REAL_MOLE` для Homebrew), без него `ApplyDisabled` и процесс не создаётся | `CleanCheck` на stub-`mo` (complete/cancelled/interrupted/failed, scope, гейт, токены); живой apply — этап 10 вручную |
| `mo clean --external PATH` | — | нет | новый сценарий: выбор внешнего тома, валидация цели, те же правила безопасности | новый чек + ручной прогон на реальном томе |
| `mo clean --whitelist` | «Clean»: protect/unprotect по шаблону (атомарная запись, комментарии/дубли сохраняются) | есть (GUI правит файл напрямую; интерактивный редактор CLI не воспроизводится — сознательно) | — | `CleanCheck`: protect/unprotect на реальном файле |
| `mo clean --select/--categories/--exclude` | — | н/д (CLI отклоняет, exit 1) | — | fixture `clean-select.stderr.txt` |
| `mo uninstall --list` | «Apps»: каталог с иконками, поиск (имя/bundle id), сортировка по имени/размеру, отметки Homebrew/Running/System | есть | — | `AppsCheck`; `cargo test` (apps.rs) |
| `mo uninstall --dry-run NAME` | «Apps»: предпросмотр связанных файлов (`✓ путь · размер`) | есть; мульти-совпадение (`matched_count > 1`) отклоняется с локализованной ошибкой | — | `AppsCheck`: ambiguous match, fixture |
| `mo uninstall NAME` (apply) | «Apps»: подтверждение → `trashItem` по каждому объекту с повторной проверкой identity/типа | частично | Режим Корзины совпадает с дефолтом CLI; не воспроизведены: ревью личных данных (`--with-data/--keep-data`, клавиша `D`), prompt «закрыть приложение?» для Running (GUI просто пропускает), `--permanent` | `AppsCheck`: safety rules, cask/running gates, real trash move |
| `mo uninstall --permanent` | — | нет (сознательное отклонение: безвозвратного удаления в GUI нет) | — | `AppsCheck` (правила безопасности), grep кода: `rm -rf` отсутствует |
| `mo uninstall --whitelist` | — | н/д (CLI отклоняет) | — | help uninstall |
| Homebrew Cask: apply через `brew uninstall --cask` | «Apps»: Cask — только предпросмотр (контроллер без apply-handler) | частично (сознательное: см. раздел 3.2) | решение 2026-12-24: preview-only остаётся для v1; apply-handler через brew отложен за рамки первой версии | `AppsCheck`: cask gate |
| `mo optimize --dry-run` | «Optimize»: задачи `➤`, иконки по kind, заметки здоровья, сводка CLI отдельно, raw stdout | есть (этап 08) | — | `OptimizeCheck` (`build.sh --check`), `cargo test`, `--live`; fixture `optimize.stdout.txt` |
| `mo optimize` (apply) | «Optimize»: одно подтверждение → один вызов CLI, отчёт по классификации (heuristic), история `section=optimize` | есть | — | `OptimizeCheck`: apply classification, history; ручной apply на тестовой машине |
| sudo в optimize (osascript-диалог Mole) | «Optimize»: подтверждение предупреждает — пароль запрашивает Mole, GUI не запускает sudo; отказ → sudo-задачи пропускаются | есть | — | `OptimizeCheck` (stub), ручной прогон |
| `mo optimize --whitelist` (`whitelist_optimize`) | — | нет | редактор optimize-whitelist по образцу CleanModel (тот же атомарный паттерн) | новый чек по образцу `CleanCheck` whitelist |
| `mo optimize --select` | — | н/д (CLI отклоняет; весь набор задач целиком) | — | help/parse optimize.sh |
| `mo analyze --json PATH` | «Analyze»: treemap, drill-down, хлебные крошки, топ-10, Show in Finder/Quick Look | есть | — | `AnalyzeCheck`, `--live`; fixtures `analyze*.jsonl` |
| `mo analyze` (обзор всей машины, без PATH) | Стартовая панель «Analyze»: быстрые места + внешние тома | частично (обзор всей машины не сканируется: корень защищён) | опционально: скан `/` с partial-статусом либо задокументировать | ручной прогон |
| перенос файла из карты в Корзину | «Analyze»: `trashItem` с перепроверкой (protected roots, симлинк, identity, размер) | есть | — | `AnalyzeCheck`: реальный перенос temp-файла |
| `mo status --watch --interval` | `StatusMonitorModel`: NDJSON, reconnect 1→16 c, idle-детект, 240 снимков; «Status» + меню-бар | есть (GUI передаёт `--proc-cpu-alerts=false`) | — | `StatusCheck` (fixture-поток), `--live` |
| `--proc-cpu-alerts/--proc-cpu-threshold/--proc-cpu-window` | — (алерты выключены) | нет | опционально: CPU-алерты в меню-баре | новый чек |
| `mo status --json` (одиночный снимок) | не используется (GUI владеет `--watch`) | нет | не нужно; при желании — разовый refresh через `--json` | — |
| `mo status` (TUI-дашборд) | «Status»: графики Swift Charts, метрики CPU/RAM/swap/диск/сеть/батарея/процессы/температуры | есть (эквивалент) | — | `StatusCheck`, ручной прогон |
| `mo history --json --limit N` | «История»: блок Mole — пути логов, сессии, удаления | частично (`--limit` зафиксирован на 20; человекочитаемый формат не воспроизводится; неизвестные записи — компактный JSON) | опционально: настраиваемый limit | `CleanCheck` (разбор `mo history`), fixture `history-empty.json` |
| локальная история операций | «История»: SQLite `reports` (clean/apps/optimize; preview/applied/cancelled/failed/partial), очистка с подтверждением | есть (специфика GUI) | — | `CleanCheck` (SQLite roundtrip/limit/clear) |
| `mo purge` (+`--dry-run/--yes/--include-empty/--paths`) | — | нет (за рамками v1 по PLAN) | новый раздел «Purge»: скан проектов, выбор, правила безопасности, редактор `purge_paths`; не-TTY-гейт CLI (нужен `--yes`) учесть в подтверждении | новый чек по образцу `CleanCheck` |
| `mo installer` | — | нет (за рамками v1 по PLAN) | новый раздел/часть Clean: .dmg/.pkg/.iso/.xip/.zip; exit-коды 3/4 маппить в отчёт | новый чек |
| `mo slim` | — | нет (за рамками v1 по PLAN) | новый сценарий: universal→arm64, копия+codesign+Gatekeeper, оригинал в Корзину; требует реального apply для проверки | новый чек + ручной прогон на универсальном app |
| `mo touchid enable/disable/status` | — | нет | опционально: в «Настройках» статус + кнопка enable с подтверждением (правит PAM через sudo) | ручной прогон |
| `mo completion bash/zsh/fish` | — | нет | не нужно GUI (терминальная возможность); упомянуть в README | — |
| `mo update [--force/--nightly]` | — | нет | опционально: «Проверить обновление Mole» в «Настройках» (канал установки, brew/nightly) | ручной прогон |
| `mo remove [--dry-run]` | — | нет | инструкция в README вместо GUI-действия | — |
| Quick scan (меню-бар) = `mo clean --dry-run` (захват текста) | Удалён (микро-раунд 8, Q1): дубль Clean-превью — тот же `mo clean --dry-run` и тот же сырой текст; `QuickScanModel`/`clean_preview`/`QuickScanRunner` вычищены | удалено | — | — |
| Меню-бар: метрики, Dock, автозапуск, выход | `MenuBarView`: работает при закрытом окне; `SMAppService` (off по умолчанию) | есть (специфика GUI) | автозапуск не активировался в проверках — может потребовать папку «Программы» | ручной прогон |
| Настройки: язык/тема/интервал/метрики | `SettingsView` + UserDefaults | есть (специфика GUI) | — | `StatusCheck` (paritet/en-ru ключей), ручной прогон |

Счётчик покрытия: 13 команд CLI (+ роутер и глобальные флаги) покрыты полностью; из них полностью в GUI —
`clean --dry-run`, `clean --whitelist`, `uninstall --list`, `uninstall --dry-run`, `optimize` (dry-run+apply),
`analyze --json`, `status --watch`, `history --json`, обнаружение CLI; частично — `clean` apply,
`uninstall` apply (+Cask), `analyze` обзор машины, `history --limit`; без разделов GUI — `purge`,
`installer`, `slim`, `touchid`, `completion`, `update`, `remove`, `clean --external`, optimize-whitelist,
CPU-алерты, `--debug`.

## 3. Safety-отклонения GUI от CLI

### 3.1 Корзина против безвозвратного удаления

- CLI apply: `clean`, `purge`, `installer` — необратимо (`safe_remove`/`mole_delete` при
  `MOLE_DELETE_MODE` по умолчанию `permanent`, то есть `rm -rf`). `uninstall` — Корзина по умолчанию
  (`MOLE_DELETE_MODE=trash`), `--permanent` отключает. `slim` — оригинал всегда в Корзину.
- GUI Apps и Analyze: единственный путь удаления — `FileManager.trashItem`; `rm -rf` в коде
  приложения нет. Перед переносом каждый объект перепроверяется по снимку preview (identity, тип,
  защищённые корни, Корзина, симлинк); отмена/ошибка проверки — пропуск, не безвозвратное удаление.
  Место освобождается после очистки Корзины; TOCTOU-окно в микросекунды между перепроверкой и
  `trashItem` остаётся и задокументировано в PLAN.
- GUI Clean: собственное удаление снято (этап 06.1). Apply выполняет `mo clean`, то есть
  безвозвратное `rm -rf`, включая системные кэши при выданном admin-доступе и категорию «Trash»
  (может опорожнить `~/.Trash`); отката и восстановления из Корзины нет, защита путей — только
  whitelist Mole. v1 GUI (перенос в Корзину по элементам) была отклонением от CLI и больше не
  поддерживается. Apply заблокирован без свежего preview-токена и при устаревшем списке целей.
  Реальный apply в проверках не запускался — приёмка на этапе 10.

### 3.2 Cask через brew

- CLI: apply Homebrew Cask — `brew uninstall --cask` без `--zap`; этот путь минует Корзину Mole
  (brew сам удаляет файлы), поэтому обратимость Корзины для Cask не гарантируется.
- GUI: Cask определяется в каталоге (`source`), помечается и получает контроллер **без apply-handler** —
  только предпросмотр. Кнопка применения для Cask недоступна.
- Предпросмотр Cask (`mo uninstall --dry-run NAME`, проверено на 1.77.0): exit 0 и полный план —
  бандл плюс секция «Personal data to remove»; заголовок `◎ <name> [Brew] · <total>` несёт суммарный
  размер Cask (бандл + личные данные), а строки `✓` — свои размеры. GUI парсит это общим парсером
  (`parse_uninstall_preview`: имена из заголовков, байты из строк `✓`); фикстура
  `apps-cask-preview.stdout.txt` — анонимизированный capture 1.77.0 этой формы.
- Решение 2026-12-24 (утверждено владельцем в плане приёмки): для v1 сохраняется preview-only;
  apply-handler через brew с явным предупреждением о необратимости отложен за рамки первой версии.

### 3.3 Запущенные приложения

- CLI uninstall: `[Running]`-метка; перед удалением — best-effort попытка мягко закрыть приложение
  через osascript (`tell application id … to quit`); промпт несохранённых данных может зависнуть;
  запуск приложения во время удаления не переоткрывается автоматически.
- GUI Apps: запущенное приложение и его бандл **не перемещаются** (per-item running-гейт на apply);
  prompt «закрыть?» нет — пользователь закрывает приложение сам.
- CLI clean: guard файлов, занятых процессами (`_user_process_delete_guard`: подтверждённый idle-владелец);
  GUI clean: process-guard нет — только повторная проверка identity/типа и защищённых путей.
- CLI slim: копия обязана пройти codesign+Gatekeeper до замены оригинала; GUI slim-раздела нет.

### 3.4 Права и интерактивные гейты (дополнительно)

- GUI не выполняет sudo-команды сам и не хранит пароль. Clean (этап 06.1): один pty-сеанс,
  дочерний `/bin/sh -c 'sudo -v >/dev/null && exec "$0" "$@" </dev/null'` — `sudo -v` поднимает
  штатный диалог (Touch ID/пароль), `exec` сохраняет сессию, поэтому ticket виден `mo clean`.
  Спайк 2026-12-23: ticket привязан к сессии pty, а не к tty, поэтому проверка `sudo -n -v` из
  процесса приложения невозможна; привилегированный preview и apply — разные сеансы, значит до
  двух диалогов. Optimize: пароль запрашивает Mole своим диалогом, при отказе sudo-задачи
  пропускаются, а не падают.
- Не-TTY-гейты CLI (uninstall apply требует терминал; purge требует `--yes`; slim требует терминал для
  выбора) в GUI обходятся собственным workflow «предпросмотр → подтверждение → применение», поэтому
  эквивалентны по смыслу, но не по механизму.
- Побочный эффект dry-run Clean (обновление `clean-list.txt`) учитывается: Freshness-контроль списка
  (mtime за время запуска) и баннер «обновите preview».

## 4. Что не удалось проверить в этом аудите

- Реальный apply/удаление ни для одной меняющей команды (по условию задачи): clean apply, uninstall
  apply, optimize apply, purge, installer, slim, touchid enable, completion, update, remove.
- TTY-интерактивные сценарии прочитаны по коду, но не исполнялись в терминале: главное меню,
  sudo-промпт clean (Enter/Space/пароль), подтверждение uninstall и клавиша `D`, detach-промпт
  optimize, выбор проектов purge, меню installer, выбор slim, меню touchid.
- Не-TTY apply uninstall (гейт «нужен терминал», exit 0 при неудалённом) — прочитано по коду;
  эмпирический прогон потребовал бы реального приложения.
- `clean --external PATH` на реальном внешнем томе; TUI `analyze`/`status` (Go-бинарники — только
  `--help` и не-TTY форматы); `touchid enable` (изменил бы `/etc/pam.d`); `update`/`remove`
  (изменили бы установку).
- Ручное восстановление приложения из Корзины через Finder (пробел приёмки этапа 07, зафиксирован
  в PLAN.md) — не выполнялось.
- Живой запуск собранного GUI (приложение в этой сессии не открывалось); сон/пробуждение реального
  монитора status; температуры CPU/GPU на данной машине (сенсоры сообщают 0).

## 5. Проверки, выполненные в этой сессии

- `cd core && cargo test --locked` — **66 passed** (2 suites), включая тесты `optimize.rs`.
- `./scripts/build.sh --check` — **exit 0**: BridgeCheck, WorkflowCheck, StatusCheck, AnalyzeCheck,
  CleanCheck, AppsCheck, OptimizeCheck (dry-run fixture, отчёт при exit 1, отмена с reap'ом,
  классификация apply, история `section=optimize`, паритет EN/RU). Лог: `build/parity/build-check.log`.
- `mo optimize --dry-run` (живой, read-only) — exit 0, stderr пуст, формат задач и сводки совпадает
  с фикстурой `docs/cli-fixtures/1.77.0/optimize.stdout.txt`. Снимок: `build/parity/optimize-dryrun.*.txt`.
- `mo --version`, `mo --help`, `--help` всех 13 команд, проверка exit-кодов на read-only вызовах
  (неизвестная команда, отсутствующее приложение, `clean --select`) — см. разделы 1.4–1.5.
