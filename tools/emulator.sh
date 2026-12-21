#!/usr/bin/env bash
# Fetch a real KOReader desktop build, install this plugin into it, and either
# run it interactively or drive the in-KOReader smoke test.
#
# Why a release build rather than building KOReader from source: the source
# build pulls a large toolchain and takes the better part of an hour, and
# nothing here needs to modify KOReader itself. The published Linux build is
# the same frontend the devices run.
#
#   tools/emulator.sh smoke   # headless: every widget step, then playback across
#                             # file manager <-> reader switches and on exit
#   tools/emulator.sh run     # interactive window, click around
#
# The SDL "dummy" video driver is what makes `smoke` work with no display at
# all, which is also what makes it usable in CI and over SSH.
set -euo pipefail

KOREADER_VERSION="${KOREADER_VERSION:-v2026.07.1}"
MODE="${1:-smoke}"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLUGIN_NAME="podcast.koplugin"
WORK_DIR="${KOREADER_TEST_DIR:-$REPO_DIR/.koreader-test}"
KO_ROOT="$WORK_DIR/koreader/lib/koreader"
KO_DATA="$WORK_DIR/home"
TARBALL="$WORK_DIR/koreader-$KOREADER_VERSION.tar.xz"

mkdir -p "$WORK_DIR"

trap 'rm -f "${TARBALL}.partial"' EXIT
if [ ! -f "$TARBALL" ]; then
    echo "==> downloading KOReader $KOREADER_VERSION"
    if command -v gh >/dev/null 2>&1; then
        gh release download "$KOREADER_VERSION" -R koreader/koreader \
            -p 'koreader-linux-x86_64-*.tar.xz' -O "$TARBALL"
    else
        curl --proto '=https' --tlsv1.2 -fsSL -o "${TARBALL}.partial" \
            "https://github.com/koreader/koreader/releases/download/$KOREADER_VERSION/koreader-linux-x86_64-$KOREADER_VERSION.tar.xz"
        mv "${TARBALL}.partial" "$TARBALL"
    fi
fi

if [ ! -d "$KO_ROOT" ]; then
    echo "==> extracting"
    rm -rf "$WORK_DIR/koreader"
    mkdir -p "$WORK_DIR/koreader"
    tar -xJf "$TARBALL" -C "$WORK_DIR/koreader"
fi

echo "==> installing $PLUGIN_NAME"
rm -rf "$KO_ROOT/plugins/$PLUGIN_NAME"
cp -r "$REPO_DIR/$PLUGIN_NAME" "$KO_ROOT/plugins/"

# A document directory, so KOReader opens the file manager rather than
# prompting, and two books for the switch test to open.
mkdir -p "$WORK_DIR/books"
[ -f "$WORK_DIR/books/README.txt" ] || echo "podcast emulator scratch" > "$WORK_DIR/books/README.txt"
printf 'Book A\n\nThe episode plays on.\n' > "$WORK_DIR/books/book-a.txt"
printf 'Book B\n\nStill playing.\n' > "$WORK_DIR/books/book-b.txt"

# One headless KOReader run with the given user patches; prints its SMOKE lines
# and fails unless the patches report a clean tally. VAR=value arguments after
# `--` are passed through to KOReader's environment.
#   run_smoke <label> <log> <patch>... [-- VAR=value...]
run_smoke() {
    local label="$1" log="$2"; shift 2
    local patches=() vars=()
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do patches+=("$1"); shift; done
    [ "${1:-}" = "--" ] && shift
    vars=("$@")

    # A fresh data dir each run: a stale library would make the round-trip
    # assertions pass for the wrong reason.
    rm -rf "$KO_DATA"
    mkdir -p "$KO_DATA/patches"
    for patch in "${patches[@]}"; do cp "$REPO_DIR/spec/emulator/$patch" "$KO_DATA/patches/"; done

    echo "==> $label"
    (
        cd "$KO_ROOT"
        timeout 120 env SDL_VIDEODRIVER=dummy KO_HOME="$KO_DATA" \
            PODCAST_SMOKE_OFFLINE="${PODCAST_SMOKE_OFFLINE:-0}" \
            PODCAST_SMOKE_MPV_URL="${PODCAST_SMOKE_MPV_URL:-}" \
            PODCAST_SMOKE_ABS_URL="${PODCAST_SMOKE_ABS_URL:-}" \
            PODCAST_SMOKE_ABS_BOOKS_URL="${PODCAST_SMOKE_ABS_BOOKS_URL:-}" \
            PODCAST_SWITCH_BOOKS="$WORK_DIR/books" \
            ${vars[@]+"${vars[@]}"} \
            ./reader.lua -d "$WORK_DIR/books" > "$log" 2>&1
    ) || true

    grep -a "SMOKE" "$log" | sed -e 's/^[0-9/:-]* *WARN *//' || true

    local result
    result="$(grep -a "SMOKE RESULT" "$log" | tail -1 || true)"
    if [ -z "$result" ]; then
        echo
        echo "FAILED: $label never reported. Last lines of $log:"
        tail -25 "$log"
        return 1
    fi
    # The patch reports its own tally; trust that over the exit code, since
    # KOReader exits 0 even when a scheduled task raised.
    if ! echo "$result" | grep -q " 0 failed"; then
        echo
        echo "FAILED: $label: $result"
        return 1
    fi
    echo "OK: $result"
    echo
}

# With PODCAST_SMOKE_ABS_URL: after the widget run, the Audiobookshelf tokens
# must be in the account file and nowhere else -- not in the library, the
# player's files, KOReader's log or the crash log -- and the password in no
# file at all. Run before the next run wipes the data directory.
abs_secrets_check() {
    local account="$KO_DATA/settings/podcast-abs.lua" status=0 secret password
    local places=("$KO_DATA" "$WORK_DIR/smoke.log")
    [ -f "$KO_ROOT/crash.log" ] && places+=("$KO_ROOT/crash.log")
    if [ ! -f "$account" ]; then
        echo "FAILED: no Audiobookshelf account file"
        return 1
    fi
    local secrets
    secrets="$(sed -n 's/.*\["\(access\|refresh\)_token"\] = "\([^"]*\)".*/\2/p' "$account")"
    if [ -z "$secrets" ]; then
        echo "FAILED: no token in the Audiobookshelf account file"
        return 1
    fi
    for secret in $secrets; do
        if grep -rlaF -- "$secret" "${places[@]}" | grep -vxF "$account"; then
            echo "FAILED: an Audiobookshelf token is in the files above"
            status=1
        fi
    done
    if [ -n "${PODCAST_SMOKE_ABS_PASSWORD_FILE:-}" ]; then
        password="$(head -n 1 "$PODCAST_SMOKE_ABS_PASSWORD_FILE")"
        if [ -n "$password" ] && grep -rlaF -- "$password" "${places[@]}"; then
            echo "FAILED: the Audiobookshelf password is in the files above"
            status=1
        fi
    fi
    [ "$status" -eq 0 ] && echo "OK: the token is only in podcast-abs.lua; the password is in no file or log"
    return "$status"
}

case "$MODE" in
smoke)
    if [ "${PODCAST_SMOKE_OFFLINE:-0}" = "1" ]; then
        offline=" (offline: skipping live-API steps)"
    else
        offline=""
    fi
    status=0
    run_smoke "widget smoke test$offline" "$WORK_DIR/smoke.log" 2-podcast-smoke.lua || status=1
    if [ -n "${PODCAST_SMOKE_ABS_URL:-}" ]; then
        abs_secrets_check || status=1
    fi
    # With PODCAST_SMOKE_MPV_URL set, the switch runs play it through mpv, so
    # a real player process has to survive every switch.
    run_smoke "file manager <-> reader switch, leaving by the Exit event" \
        "$WORK_DIR/switch-exit.log" 2-podcast-switch.lua 8-podcast-switch-exit.lua \
        -- PODCAST_SWITCH_EXIT=event || status=1
    run_smoke "file manager <-> reader switch, leaving by closing the file manager" \
        "$WORK_DIR/switch-close.log" 2-podcast-switch.lua 8-podcast-switch-exit.lua \
        -- PODCAST_SWITCH_EXIT=close || status=1
    if [ -n "${PODCAST_SMOKE_MPV_URL:-}" ]; then
        # The backend is a real process here; nothing may outlive KOReader.
        for log in "$WORK_DIR/switch-exit.log" "$WORK_DIR/switch-close.log"; do
            for pid in $(grep -a "SMOKE switch backend pid:" "$log" | sed 's/.*pid: //' | sort -u); do
                if kill -0 "$pid" 2>/dev/null; then
                    echo "FAILED: backend pid $pid from $(basename "$log") outlived KOReader"
                    kill "$pid" 2>/dev/null || true
                    status=1
                fi
            done
        done
    fi
    [ "$status" -eq 0 ] && echo "OK: all smoke runs passed"
    exit "$status"
    ;;
run)
    mkdir -p "$KO_DATA"
    echo "==> launching KOReader (Tools -> Podcasts)"
    cd "$KO_ROOT"
    exec env KO_HOME="$KO_DATA" ./reader.lua "$WORK_DIR/books"
    ;;
*)
    echo "usage: tools/emulator.sh [smoke|run]" >&2
    exit 2
    ;;
esac
