#!/bin/bash
# Производительность Mole GUI (этап 09, PLAN.md 09).
#
# Три замера, без интерактивного вмешательства:
#   1) Analyze-скан синтетического дерева через CLI, который графический
#      раздел и вызывает: время и пиковый RSS процесса (`/usr/bin/time -l`).
#   2) Каталог Apps: `mo uninstall --list` — время и пиковый RSS.
#   3) Простой собранного приложения: CPU (среднее/пик) и RSS за 30 с,
#      пока приложение в фоне (окно при запуске открыто: это худший случай).
#
# Запуск: ./scripts/perf.sh [--no-app]
#   --no-app — пропустить замер приложения (без GUI-сессии).
#
# Пороги — потолки, не цели (переопределяются env):
#   PERF_IDLE_CPU_MAX    средний CPU простоя приложения, % (по умолчанию 5)
#   PERF_IDLE_RSS_MAX_MB RSS приложения, МБ (300)
#   PERF_ANALYZE_MAX_SEC время analyze-скана дерева, с (120)
#
# Скрипт не удаляет пользовательских данных: временное дерево создаётся
# в mktemp -d и удаляется после прогона; `mo clean` не вызывается вовсе.

set -u

repo="$(cd "$(dirname "$0")/.." && pwd)"
app="$repo/build/Mole GUI.app"
mo="${MOLE_BIN:-/opt/homebrew/bin/mo}"
tmp=""
fail=0

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"

cleanup() {
    if [[ -n "$tmp" && -d "$tmp" && "$tmp" == "$base_tmp"/mole-perf.* ]]; then
        rm -rf "$tmp"
    fi
}
trap cleanup EXIT

fail_msg() {
    echo "perf: FAIL $*" >&2
    fail=1
}

skip() {
    echo "perf: skip $*"
}

# wall_seconds <seconds-float>
over() {
    awk -v v="$1" -v max="$2" 'BEGIN { exit !(v > max) }'
}

: "${PERF_IDLE_CPU_MAX:=5}"
: "${PERF_IDLE_RSS_MAX_MB:=300}"
: "${PERF_ANALYZE_MAX_SEC:=120}"

[[ -x "$mo" ]] || { echo "perf: Mole CLI not found at $mo"; exit 2; }

tmp="$(mktemp -d "$base_tmp/mole-perf.XXXXXX")"
tree="$tmp/tree"
mkdir -p "$tree"

echo "perf: synthetic tree $tree"
count=0
for d in $(seq 1 200); do
    dir="$tree/Папка $d"
    mkdir -p "$dir"
    for f in $(seq 1 50); do
        printf 'x' > "$dir/file $f.txt"
        count=$((count + 1))
    done
done
echo "perf: $count files in 200 directories"

# --- 1) Analyze -----------------------------------------------------------
analyze_log="$tmp/analyze.log"
/usr/bin/time -l "$mo" analyze --json "$tree" > /dev/null 2> "$analyze_log"
analyze_rc=$?
analyze_rss_bytes="$(awk '/maximum resident set size/ { print $1; exit }' "$analyze_log")"
analyze_wall="$(awk '/ real / { print $1; exit }' "$analyze_log")"
if [[ $analyze_rc -ne 0 ]]; then
    fail_msg "analyze exited $analyze_rc"
else
    rss_mb="$(awk -v b="${analyze_rss_bytes:-0}" 'BEGIN { printf "%.1f", b / 1048576 }')"
    echo "perf: analyze wall=${analyze_wall:-?}s max_rss=${rss_mb}MB"
    over "${analyze_wall:-0}" "$PERF_ANALYZE_MAX_SEC" && \
        fail_msg "analyze took ${analyze_wall}s (ceiling ${PERF_ANALYZE_MAX_SEC}s)"
fi

# --- 2) Apps catalog ------------------------------------------------------
apps_log="$tmp/apps.log"
/usr/bin/time -l "$mo" uninstall --list > /dev/null 2> "$apps_log"
apps_rc=$?
apps_rss_bytes="$(awk '/maximum resident set size/ { print $1; exit }' "$apps_log")"
apps_wall="$(awk '/ real / { print $1; exit }' "$apps_log")"
if [[ $apps_rc -ne 0 ]]; then
    skip "apps list exited $apps_rc"
else
    apps_rss_mb="$(awk -v b="${apps_rss_bytes:-0}" 'BEGIN { printf "%.1f", b / 1048576 }')"
    echo "perf: apps wall=${apps_wall:-?}s max_rss=${apps_rss_mb}MB"
fi

# --- 3) Idle application --------------------------------------------------
if [[ "${1:-}" == "--no-app" ]]; then
    skip "application (--no-app)"
elif [[ ! -d "$app" ]]; then
    skip "application (build/Mole GUI.app not built)"
else
    open -g "$app" || fail_msg "cannot launch the app"
    # Warm-up: the first status frame, the catalog probe and the initial
    # scans belong to startup, not to idle.
    sleep 15
    pid="$(pgrep -f "$app/Contents/MacOS/MoleGUI" | head -1)"
    if [[ -z "$pid" ]]; then
        fail_msg "application process not found"
    else
        # The menu-bar model polls the CLI every interval: sample while idle.
        samples="$tmp/idle.txt"
        : > "$samples"
        for _ in $(seq 1 30); do
            ps -o %cpu=,rss= -p "$pid" >> "$samples" 2>/dev/null
            sleep 1
        done
        read -r cpu_avg cpu_max rss_mb <<< "$(awk '
            { cpu[NR] = $1; rss = $2 }
            END {
                if (NR == 0) { print "0 0 0"; exit }
                sum = 0; max = 0
                for (i = 1; i <= NR; i++) { sum += cpu[i]; if (cpu[i] > max) max = cpu[i] }
                printf "%.2f %.2f %.1f", sum / NR, max, rss / 1024
            }' "$samples")"
        echo "perf: app idle cpu=${cpu_avg}% avg, ${cpu_max}% peak, rss=${rss_mb}MB"
        over "$cpu_avg" "$PERF_IDLE_CPU_MAX" && \
            fail_msg "idle CPU ${cpu_avg}% (ceiling ${PERF_IDLE_CPU_MAX}%)"
        over "$rss_mb" "$PERF_IDLE_RSS_MAX_MB" && \
            fail_msg "idle RSS ${rss_mb}MB (ceiling ${PERF_IDLE_RSS_MAX_MB}MB)"
        osascript -e 'quit app "Mole GUI"' > /dev/null 2>&1 || kill "$pid" 2>/dev/null || true
    fi
fi

if [[ $fail -ne 0 ]]; then
    echo "perf: RESULT=warn"
    exit 1
fi
echo "perf: RESULT=ok"
