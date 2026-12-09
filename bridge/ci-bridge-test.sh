#!/bin/bash
# End-to-end test of the plugin bridge, with no Adobe software and no
# third-party plugins: a tiny 32-bit Windows host runs under the app's Wine,
# loads the stand-in plugin, and sends audio through Apple's own low-pass
# filter Audio Unit hosted by the native helper.
set -euo pipefail

APP="${1:?usage: ci-bridge-test.sh path/to/the built .app}"
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
OUT="$ROOT/build/bridge"
LAUNCH="$APP/Contents/MacOS/Audition15"
PORT=47815

mkdir -p "$OUT"

to_z() {
    printf 'Z:%s' "$(printf '%s' "$1" | tr '/' '\\')"
}

echo "==> Windows compiler"
if ! command -v i686-w64-mingw32-gcc >/dev/null 2>&1; then
    brew install mingw-w64
fi
i686-w64-mingw32-gcc --version | head -n 1

echo "==> Building the Mac helper"
clang -O2 -Wall -Wextra -fobjc-arc -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
    -framework Foundation -framework Cocoa -framework AudioToolbox -framework AudioUnit -framework CoreAudio -framework CoreAudioKit \
    -o "$OUT/aubridge-host" "$ROOT/bridge/mac/aubridge_host.m"

echo "==> Building the Windows stand-in and test host"
i686-w64-mingw32-gcc -O2 -Wall -Wextra -shared -static-libgcc \
    -o "$OUT/AULowpass.dll" "$ROOT/bridge/win/bridge_stub.c" "$ROOT/bridge/win/bridge_stub.def" -lws2_32 -lgdi32
i686-w64-mingw32-gcc -O2 -Wall -Wextra -static-libgcc \
    -o "$OUT/test_host.exe" "$ROOT/bridge/win/test_host.c" -lm
printf 'type=aufx\nsubtype=lpas\nmanufacturer=appl\nname=AULowpass\n' >"$OUT/AULowpass.aubridge"
file "$OUT/AULowpass.dll" "$OUT/test_host.exe"

echo "==> Effect Audio Units on this machine (first 12)"
"$OUT/aubridge-host" --list | head -n 12 || true

echo "==> Starting the helper"
"$OUT/aubridge-host" --port "$PORT" >"$OUT/helper.log" 2>&1 &
HELPER=$!
trap 'kill "$HELPER" 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do
    grep -q LISTENING "$OUT/helper.log" 2>/dev/null && break
    sleep 0.2
done
grep LISTENING "$OUT/helper.log"

echo "==> Running audio through the bridge"
export AUDITION15_NONINTERACTIVE=1
export AUDITION15_DATA_DIR="$OUT/data"
export AUDITION15_LOG_DIR="$OUT/logs"
export AUBRIDGE_PORT="$PORT"
export WINEDEBUG=-all
set +e
RESULT="$("$LAUNCH" --wine "$(to_z "$OUT/test_host.exe")" "$(to_z "$OUT/AULowpass.dll")")"
STATUS=$?
set -e
RESULT="$(printf '%s' "$RESULT" | tr -d '\r')"
printf '%s\n' "$RESULT" | sed 's/^/    /'
echo "--- helper log ---"
sed 's/^/    /' "$OUT/helper.log"
if [ "$STATUS" -ne 0 ] || ! grep -q '^BRIDGE_OK$' <<<"$RESULT"; then
    echo "Bridge test FAILED (exit $STATUS)"
    exit 1
fi

echo "==> The app's own stand-ins (made by the launcher, connecting on first use)"
kill "$HELPER" 2>/dev/null || true
wait "$HELPER" 2>/dev/null || true
# Started the way the launcher starts it: named like the session, so the menu
# bar says AuditionM while a plugin's window is in front.
CFProcessPath="$APP/Contents/Resources/AuditionM.app/Contents/MacOS/AuditionM" \
    "$APP/Contents/Resources/bridge/aubridge-host" --port "$PORT" >"$OUT/helper2.log" 2>&1 &
HELPER=$!
for _ in $(seq 1 50); do
    grep -q LISTENING "$OUT/helper2.log" 2>/dev/null && break
    sleep 0.2
done
grep LISTENING "$OUT/helper2.log"

INSTALL="$OUT/data/prefix/drive_c/Program Files (x86)/Adobe/Audition 1.5"
mkdir -p "$INSTALL"
COUNT="$("$LAUNCH" --bridge-setup)"
GENERATED="$INSTALL/vstplugins/Mac Audio Units"
echo "    stand-ins made: $COUNT"
ls "$GENERATED" | grep -c '\.dll$' | sed 's/^/    dll files: /'
ls "$GENERATED" | grep '\.dll$' | sed -n '1,8s/^/      /p'
test -f "$GENERATED/AULowpass.dll"
echo "    --- AULowpass.aubridge ---"
sed 's/^/      /' "$GENERATED/AULowpass.aubridge"
grep -q '^params=2$' "$GENERATED/AULowpass.aubridge"

set +e
RESULT="$("$LAUNCH" --wine "$(to_z "$OUT/test_host.exe")" "$(to_z "$GENERATED/AULowpass.dll")")"
STATUS=$?
set -e
RESULT="$(printf '%s' "$RESULT" | tr -d '\r')"
printf '%s\n' "$RESULT" | sed 's/^/    /'
if [ "$STATUS" -ne 0 ] || ! grep -q '^BRIDGE_OK$' <<<"$RESULT"; then
    echo "Bridge test with the app's own stand-in FAILED (exit $STATUS)"
    sed 's/^/    /' "$OUT/helper2.log"
    exit 1
fi

echo "==> A second start does not redo the plugin list"
AGAIN="$("$LAUNCH" --bridge-setup)"
[ "$AGAIN" = "$COUNT" ]

echo "==> A maker choice left by a version before 1.0 no longer limits the list"
# Those versions asked for makers at first start; nobody is asked any more.
printf 'Nobody Inc\n' >"$OUT/data/plugin-makers.txt"
OLD="$("$LAUNCH" --bridge-setup)"
echo "    with an old choice of a maker that does not exist: $OLD"
[ "$OLD" = "$COUNT" ]
test ! -e "$OUT/data/plugin-makers.txt"
test -f "$OUT/data/plugin-makers.txt.before-1.0"

echo "==> Showing only makers chosen by hand"
# What the maintenance menu leaves behind: the list, and a note that it was chosen by hand.
: >"$OUT/data/.makers-by-hand"
printf 'Nobody Inc\n' >"$OUT/data/plugin-makers.txt"
NONE="$("$LAUNCH" --bridge-setup)"
echo "    with a maker that does not exist: $NONE"
[ "$NONE" = "0" ]
printf 'Apple\n' >"$OUT/data/plugin-makers.txt"
ONLY="$("$LAUNCH" --bridge-setup)"
echo "    with Apple chosen: $ONLY"
[ "$ONLY" = "$COUNT" ]
rm "$OUT/data/plugin-makers.txt"
ALL="$("$LAUNCH" --bridge-setup)"
echo "    with no choice made: $ALL"
[ "$ALL" = "$COUNT" ]

echo "==> The helper ends when the process it was told to watch has gone"
sleep 30 &
WATCHED=$!
"$APP/Contents/Resources/bridge/aubridge-host" --port $((PORT + 1)) --exit-with "$WATCHED" >"$OUT/helper3.log" 2>&1 &
THIRD=$!
sleep 1
kill "$WATCHED" 2>/dev/null || true
for _ in $(seq 1 30); do
    kill -0 "$THIRD" 2>/dev/null || break
    sleep 0.2
done
if kill -0 "$THIRD" 2>/dev/null; then
    kill "$THIRD" 2>/dev/null || true
    echo "The helper kept running after its app had gone"
    exit 1
fi

echo "Bridge test passed."
