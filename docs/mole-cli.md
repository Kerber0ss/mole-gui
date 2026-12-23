# Mole CLI integration notes

Verified against Homebrew Mole 1.77.0 on Apple Silicon with macOS 27.3. The checks used a temporary home for previews and direct process launches with stdin closed and stdout and stderr captured separately. The Analyze test directories, application bundle, cache and Trash item were disposable. Mole could still see system directories during previews.

## Discovery and process environment

A temporary background app opened through LaunchServices with `open -W` ran `/opt/homebrew/bin/mo --version` successfully. All three streams reported no TTY and `USER` was set. Bare `mo` resolved in that launch on this Mac, but failed with a system-only PATH. Discover the Homebrew executable by absolute path and include Homebrew's bin directory in the controlled child PATH so Mole can discover `brew` for Cask metadata. Dispatch with argv and pass `HOME` and `USER`. The release application still needs its own Finder launch check.

Probe version and per-command help before enabling integrations. Capture diagnostics from both streams. Clean returned 0 while skipping system caches and a directory it could not access. Optimize without `USER` returned 0 with an unbound-variable error on stderr, while a completed Optimize preview with an individual task failure returned 1 and printed its summary on stdout.

## Observed outputs

| Invocation | Process result and output |
| --- | --- |
| `clean --dry-run` | 0, text on stdout and a separate target list at `~/.config/mole/clean-list.txt`. Read the list only when a fresh export was produced. |
| `uninstall --list` | 0, JSON array on stdout without a TTY. Fields include `name`, `bundle_id`, `source`, `uninstall_name`, `path` and a display string for `size`. |
| `uninstall --dry-run NAME` | 0, text with terminal escape sequences and proposed paths. A missing app returned 1 with a warning on stdout. |
| `optimize --dry-run` | Text on stdout. Summary can report skipped, unavailable and failed tasks. |
| `analyze --json PATH1 PATH2` | One JSON value per path on stdout. A missing path returned 1 with an error object and a valid result for its sibling in the same stream. A single unreadable directory returned 1, empty stdout and a permission error on stderr. |
| `status --json` / `status --watch` | JSON snapshot / NDJSON stream. Several fields can be null in the first watch sample. The probe stopped the watch after its sample. |
| `history --json --limit 5` | 0, object with `logs`, `limit`, `sessions` and `deletions`. Scoping HOME to a fresh directory yielded empty arrays. |

## Scope and reversibility

- Clean rejects `--select`, `--categories` and `--exclude` in the installed script. Optimize rejects `--select`. Whitelist management is separate from preview. Show the whole available operation in each section.
- Clean dry-run listed the temporary Trash item by default. With the literal entry `$HOME/.Trash` in the temporary home's `~/.config/mole/whitelist`, a second preview omitted Trash. The installed `lib/clean/user.sh` checks that directory against the whitelist before enumerating or removing its contents. Clean apply routes through the CLI itself (decision 2026-12-22, `PLAN.md` 06.1): the whitelist is enforced by Mole, so the app neither re-implements removal nor promises Trash recovery. The check here covers the home Trash branch and preview behavior.
- A named ordinary test bundle and its cache appeared in a noninteractive Uninstall preview and remained intact. The installed `lib/uninstall/batch.sh` requires a terminal for actual confirmation. Ordinary app removal routes through Mole's Trash mode by default. The GUI should use a system Trash API for reviewed, supported objects. Finder restoration and actual removal are acceptance checks for stage 07.
- A Homebrew Cask preview with Homebrew in PATH showed the `[Brew]` marker. On apply, the installed script calls `brew uninstall --cask` without `--zap` for the Cask itself. That call is independent of Mole's Trash routing, so Cask removal stays preview-only under the Trash-only requirement.

[Anonymized CLI fixtures](cli-fixtures/1.77.0/) preserve output structure, including escape sequences. Names, paths and device details were redacted where needed. The command results above provide the expected exit and stream context for the captures.
