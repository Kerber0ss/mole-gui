#!/usr/bin/env python3
"""Static localization-key check for `scripts/build.sh --check`.

Collects every localization key the Swift code asks L10n for — the literal
`l10n.string("…")` / `localization.string("…")` calls and the prefixes of
keys built by interpolation (``"metric.\\(metric.rawValue)"``) — and compares
them with both `MoleGUI/Resources/{en,ru}.lproj/Localizable.strings` tables:

* every literal key must exist in the en and the ru table;
* every interpolation prefix must have at least one key in each table;
* a table key nobody asks for (neither a literal nor covered by a prefix) is
  a leftover;
* a key defined twice in one table and any en/ru key-set asymmetry are
  reported too.

The script is stdlib-only and exits 1 when anything is missing, extra or
asymmetric, printing each offending key. Heuristic, like any textual check:
a key mentioned in a comment counts as used, and a key passed to `string(_:)`
as a variable is invisible — acceptable for a release gate, where the Swift
checks still enforce the en/ru parity of the tables themselves.
"""

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SWIFT_DIR = REPO / "MoleGUI"
TABLES = {"en": REPO / "MoleGUI/Resources/en.lproj/Localizable.strings",
          "ru": REPO / "MoleGUI/Resources/ru.lproj/Localizable.strings"}

# `.string("key")` — the literal contents, escapes included. The same pattern
# also captures a key up to its closing quote when the key is built by
# interpolation (`"metric.\(metric.rawValue)"`); such captures are split off
# below by the `\(` marker.
USE_RE = re.compile(r'\.string\(\s*"((?:[^"\\]|\\.)*)"')
# One `"key" = …` entry of a `.strings` table.
ENTRY_RE = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=')


def swift_key_usage():
    """Literal keys and interpolation prefixes used by the MoleGUI sources."""
    literals: set[str] = set()
    prefixes: set[str] = set()
    files = sorted(SWIFT_DIR.rglob("*.swift"))
    for path in files:
        for match in USE_RE.finditer(path.read_text(encoding="utf-8")):
            captured = match.group(1)
            marker = captured.find("\\(")
            if marker == -1:
                literals.add(captured)
            else:
                prefixes.add(captured[:marker])
    return files, literals, prefixes


def table_entries(path: Path):
    """The ordered keys of a `.strings` table; duplicates come back twice."""
    keys: list[str] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        match = ENTRY_RE.match(line)
        if match:
            keys.append(match.group(1))
    return keys


def main() -> int:
    files, literals, prefixes = swift_key_usage()
    tables = {}
    for language, path in TABLES.items():
        if not path.is_file():
            print(f"check-l10n-keys: missing table {path}", file=sys.stderr)
            return 1
        tables[language] = table_entries(path)

    print(f"check-l10n-keys: {len(files)} Swift files, "
          f"{len(literals)} literal keys, {len(prefixes)} dynamic prefix(es): "
          + ", ".join(sorted(prefixes) or "—"))

    findings: list[str] = []
    key_sets = {language: set(keys) for language, keys in tables.items()}

    # 1. Every literal key must exist in both tables.
    for key in sorted(literals):
        for language in ("en", "ru"):
            if key not in key_sets[language]:
                findings.append(f"missing in {language}: {key!r} (used as a literal)")

    # 2. Every interpolation prefix must have at least one key per table.
    for prefix in sorted(prefixes):
        for language in ("en", "ru"):
            if not any(key.startswith(prefix) for key in key_sets[language]):
                findings.append(
                    f"missing in {language}: no key starts with {prefix!r} "
                    "(an interpolation prefix with no table entry)")

    # 3. Leftovers: table keys the code never asks for.
    def covered(key: str) -> bool:
        return key in literals or any(key.startswith(p) for p in prefixes)

    for language in ("en", "ru"):
        for key in sorted(key_sets[language]):
            if not covered(key):
                findings.append(f"leftover in {language}: {key!r} "
                                "(in the table, asked for by no key or prefix)")

    # 4. A key defined twice in one table (the loader keeps the last one).
    for language in ("en", "ru"):
        seen: set[str] = set()
        for key in tables[language]:
            if key in seen:
                findings.append(f"duplicate in {language}: {key!r}")
            seen.add(key)

    # 5. The two tables must hold the same keys (the Swift checks repeat this;
    #    the static gate reports it before any build runs).
    for key in sorted(key_sets["en"] - key_sets["ru"]):
        findings.append(f"asymmetry: {key!r} is in en only")
    for key in sorted(key_sets["ru"] - key_sets["en"]):
        findings.append(f"asymmetry: {key!r} is in ru only")

    for finding in findings:
        print(f"check-l10n-keys: {finding}")
    if findings:
        print(f"check-l10n-keys: FAILED ({len(findings)} finding(s))")
        return 1
    print("check-l10n-keys: OK (both tables cover every key the code asks for)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
