# Mole GUI

A native graphical shell for [Mole](https://mole.fit/) — the macOS clean-up
and maintenance CLI. The app runs the Homebrew-installed `mo`, shows its data
in a native interface, and asks for explicit confirmation before every
changing action.

[Русская версия](README.md)

## What this is

Mole GUI is a window and a menu-bar item on top of the Mole CLI: five
sections (Clean, Apps, Optimize, Analyze, Status), a local operation history
and settings. SwiftUI, Liquid Glass, SF Symbols; light and dark themes;
Russian and English interfaces. Data stays local: the GUI only runs `mo` and
parses its output — the app itself has no network or telemetry.

Removal in the Apps and Analyze sections goes to the Trash only (restore via
Finder). Clean applies `mo clean` itself — irreversibly (see "Safety").

## Requirements

- macOS 27.0 or newer.
- Apple Silicon (arm64): building and running on arm64 only.
- [Homebrew](https://brew.sh) and Mole CLI 1.77 or newer.
- For building: Command Line Tools (`xcrun --show-sdk-path` must work) and
  Rust/Cargo (for example, `brew install rust`). No Xcode project is needed:
  the build goes through `cargo` and `xcrun swiftc`.

## Installing Mole

```sh
brew install mole
mo --version    # for example: Mole version 1.77.0
```

The app looks for `mo` at the standard Homebrew paths: `/opt/homebrew/bin/mo`
and `/usr/local/bin/mo`. When Mole is not found, the sections show "Mole CLI
was not found on this Mac" and the probe status is visible in Settings; the
installation instructions are in this section.

The GUI accepts any non-empty CLI version: a compatible Mole update does not
require rebuilding. If the output format changes, the operation shows an
error carrying the CLI's text.

- `mo optimize` depends on `bc`; if the CLI asks for it — `brew install bc`.
- There is no Mole update from the GUI: `brew upgrade mole` or `mo update` in
  a terminal.

## Building

From the repository root in an arm64 terminal:

```sh
./scripts/build.sh              # debug build → build/Mole GUI.app
./scripts/build.sh --check      # + Swift–Rust bridge and model checks
./scripts/release.sh            # release → build/release/Mole GUI.app
                                #   + build/release/Mole-GUI-<version>.dmg
./scripts/release.sh --check    # smoke: build, signature, structure; no DMG
./scripts/release.sh --skip-dmg # build and sign, no DMG
```

- Both builds run on Command Line Tools (no Xcode project) and are signed
  ad-hoc (`codesign --sign -`).
- The release build differs from the debug one: `-O` optimization, debug
  symbols stripped, output under `build/release/`, and the image
  `build/release/Mole-GUI-<version>.dmg` with the app and an Applications
  symlink. The version in the image name comes from
  `CFBundleShortVersionString` in `MoleGUI/App/Info.plist`.
- The scripts are idempotent; the release one never touches
  `build/Mole GUI.app` from the regular build.
- If `MoleGUI/Resources/AppIcon.icns` exists, the release copies the icon
  into the bundle and sets `CFBundleIconFile`; otherwise the build warns and
  ships without an icon.

## Installing from the DMG and Gatekeeper

1. Open the `Mole-GUI-<version>.dmg` image.
2. Drag **Mole GUI** into **Applications**.

The signature is ad-hoc: there is no Developer ID and no notarization. On the
first launch Gatekeeper may reject the app ("cannot be verified";
`spctl --assess` rejects such a build — that is expected). Fix: right-click
the app → **Open**, or "System Settings → Privacy & Security → Open Anyway".

## Permissions

- **Full Disk Access** — for the Analyze section: "System Settings → Privacy
  & Security → Full Disk Access" → add Mole GUI. Without it some folders stay
  unavailable and show the Full Disk Access hint.
- **Admin rights** — for system caches in Clean. They are requested by the
  standard system dialog (Touch ID or password): `sudo -v` in the same pty
  session where `mo clean` then runs. The password never passes through argv,
  env or the app's stdin, never reaches the logs or the Keychain, and is
  stored nowhere.
- In Optimize the password is requested by Mole's own dialog; on refusal the
  sudo tasks are skipped with a note instead of failing.

## Sections

- **Clean** — the `mo clean --dry-run` preview: categories, paths, sizes and
  the total; a whitelist editor (protected paths from
  `~/.config/mole/whitelist`); applying runs a single `mo clean` call
  (irreversible).
- **Apps** — the `mo uninstall --list` catalog: icons, search by name and
  bundle id, sorting by name and size, Homebrew/Running/System marks; removal
  goes to the Trash only; Homebrew Casks are preview-only.
- **Optimize** — `mo optimize --dry-run` and applying through a single CLI
  call; a per-task report: applied, skipped, failed.
- **Analyze** — a disk map (treemap) from `mo analyze --json`: nested
  folders, largest files, Show in Finder and Quick Look, moving a selection
  to the Trash with a re-check.
- **Status** — CPU, RAM, swap, disk, network, battery, processes and
  available temperatures; the menu bar carries the same metrics, a quick scan
  (`mo clean --dry-run`, capture only), a Dock toggle, login item (off by
  default) and it keeps working with the window closed.
- **History** — local operation reports (SQLite) and the Mole log
  (`mo history --json`).
- **Settings** — language (System/EN/RU), theme (System/Light/Dark), polling
  interval, metric set, Mole CLI status.

## Safety

- Preview-only (dry-run) by default. Every changing action requires explicit
  confirmation with its volume and consequences; cancelling the confirmation
  changes nothing.
- **Apps and Analyze**: the only removal path is the Trash
  (`FileManager.trashItem`); before the move each object is re-checked (path,
  type, identity, protected folders, symlinks). Restore via Finder.
- **Clean**: `mo clean` itself applies — irreversible `rm -rf`, the "Trash"
  category may empty `~/.Trash`, and there is no undo. The GUI does not
  duplicate the removal and does not promise recovery; the only path
  protection is Mole's whitelist.
- Cancellation or a timeout during a run gives an honest `partial` status
  with whatever completed; cancelling does not guarantee a rollback.
- The CLI runs through an argv array without a shell command line; the tests
  never run the real `mo clean` without `--dry-run`.

## The real apply gate (Clean)

The real `mo clean` stays blocked until acceptance:

- the Cargo feature `destructive-clean` — off by default; neither the regular
  nor the release build enables it;
- the `MOLE_GUI_CLEAN_APPLY` env token — required when the feature is on;
- for the standard Homebrew paths (`/opt/homebrew/bin/mo`,
  `/usr/local/bin/mo`) `MOLE_GUI_ALLOW_REAL_MOLE=1` is required as well.

Without the gate, applying returns `ApplyDisabled`: no sudo dialog appears,
no process is created, nothing is deleted. The gate is enabled manually only
— for the live apply acceptance (stage 10, with the user); the release image
ships with the gate off. Development rule: `mo clean` in a terminal — only
with `--dry-run`.

## Known limitations

- **Clean: no per-file or per-category selection.** CLI 1.77 rejects
  `--select`, `--categories` and `--exclude`; the choice is limited to the
  scope (admin / user-level) and the whitelist.
- **Clean: the preview may diverge from the apply.** The CLI rescans when
  applying, so the removed set may differ slightly from what was shown.
- **`mo clean --external` is not supported** (cleaning an external volume).
- **Homebrew Casks in Apps are preview-only**: their apply goes through
  `brew uninstall --cask`, bypassing the Trash.
- **Apps: a running application is not moved** (close it yourself); the
  personal-data review (`--with-data`/`--keep-data`) is not reproduced.
- **No Developer ID and no notarization** — the Gatekeeper warning on first
  launch.
- **No CLI update from the GUI** — `brew upgrade mole` or `mo update` in a
  terminal.
- CPU/GPU temperatures may show as "unavailable" (on some machines the
  sensors report 0).
- `mo history` in the GUI: the limit is fixed (20) and unknown records are
  shown as compact JSON.
- There is no UI-test target (Command Line Tools build): theme rendering,
  sleep/wake and the live apply are checked manually.

## History and data

- The local operation history is SQLite:
  `~/Library/Application Support/Mole GUI/history.sqlite3`. Records are
  preview/applied/cancelled/failed/partial for the clean, apps and optimize
  sections; clearing happens only after confirmation.
- Mole's data: `~/.config/mole/` — `whitelist` (Clean), `whitelist_optimize`
  (Optimize), `clean-list.txt` (the dry-run Clean target export; it is
  refreshed even during dry-runs). Mole's log: `~/Library/Logs/mole/` — the
  source of `mo history`.
- Interface settings live in UserDefaults.
- All data stays on the machine: the GUI sends nothing anywhere except through
  CLI invocations.

## License and attribution

- **Mole CLI** — [mole.fit](https://mole.fit), GPL-3.0-or-later (the `mole`
  formula in homebrew-core). Mole GUI is an independent graphical shell: it
  uses the installed `mo` as a child process and contains no Mole code.
- The license of the Mole GUI code is not declared in the repository yet
  (there is no LICENSE file).
