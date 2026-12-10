#!/bin/bash
# Autosave, tried on a Windows PC against real Windows.
#
# Needs Git Bash, LLVM's clang, and the Visual Studio and Windows SDK
# libraries for 32-bit programs. Builds the Windows half of the shim and the
# stand-in program (shim/test/menuapp.c) as 32-bit programs, the kind
# Audition is, so the jumps into Windows' own libraries are there. No Mac
# half: what autosave is set to comes from the environment instead.
#
# The stand-in has a sound "open" and chooses its own commands on a schedule:
#   2 s   a change
#   18 s  a change, then from 20 s eight seconds of work in a loop of its
#         own, with another change in the middle
#   32 s  six seconds of "playing", with a change
#   44 s, 50 s   a command that changes nothing
# A copy is due every four seconds, and two copies of a sound are kept. What
# must come of it is checked at the end. Takes about a minute; the stand-in's
# window is far off the screen.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
CLANG="${CLANG:-/c/Program Files/LLVM/bin/clang}"
OUT="$(mktemp -d)"
FLAGS=(--target=i686-pc-windows-msvc -O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations
    -D_CRT_SECURE_NO_WARNINGS)

echo "==> Build (32-bit)"
"$CLANG" "${FLAGS[@]}" -shared -o "$OUT/auditionm.dll" "$ROOT"/shim/win/{shim,menutext,redirect,openfile,popup,arrivals,fonts,sound,autosave}.c \
    -luser32 -lgdi32 -lkernel32
"$CLANG" "${FLAGS[@]}" -o "$OUT/menuapp.exe" "$ROOT/shim/test/menuapp.c" \
    -luser32 -lgdi32 -lcomdlg32 -lshell32 -lwinmm -lkernel32 -Wl,/subsystem:windows

echo "==> Run (about a minute)"
mkdir -p "$OUT/copies"
export MENUAPP_HIDDEN=2 MENUAPP_SECONDS=62 MENUAPP_PLUGINS=30 MENUAPP_DOCUMENT=1
export MENUAPP_WORK_SECONDS=8 MENUAPP_PLAY_SECONDS=6
export MENUAPP_SCRIPT="2:304 18:304 20:305 22:304 32:306 33:304 44:303 50:303"
export MENUAPP_LOAD_SHIM="$(cygpath -w "$OUT/auditionm.dll")"
export MENUAPP_LOG="$(cygpath -w "$OUT/app.log")"
export AUDITIONM_SHIM_LOG="$(cygpath -w "$OUT/shim.log")"
export AUDITIONM_TEST_AUTOSAVE_SECONDS=4 AUDITIONM_TEST_AUTOSAVE_KEEP=2
export AUDITIONM_TEST_AUTOSAVE_DIR="$(cygpath -w "$OUT/copies")"
unset AUDITIONM_OPEN_REQUESTS AUDITIONM_FONT_FACE AUDITIONM_FONT_BOLD
"$OUT/menuapp.exe"

echo "--- the shim ---"
grep -E 'autosave|sound watch' "$OUT/shim.log" | cut -c1-200 | sed 's/^/    /'

line_of() {
    grep -n -- "$1" "$OUT/app.log" | head -n 1 | cut -d: -f1
}
fail() {
    echo "FAILED: $1"
    grep -v '^INITPOPUP' "$OUT/app.log" | sed 's/file=.*\\/file=...\\/' | cut -c1-160 | sed 's/^/    /'
    exit 1
}

echo "==> Check"
grep -q 'autosave: ready' "$OUT/shim.log" || fail "autosave was not ready"
grep -q 'sound watch: blocks played and blocks recorded are seen' "$OUT/shim.log" || fail "sound is not watched"
grep -q '^SAVEHOOK' "$OUT/app.log" && fail "the program's own save window was started"
for changes in 1 3 4; do
    [ -n "$(line_of "^SAVED id=106 changes=$changes ")" ] || fail "no copy of the sound after change $changes"
done
[ "$(line_of '^WORK ends')" -lt "$(line_of '^SAVED id=106 changes=3 ')" ] || fail "a copy was made in the middle of work"
[ "$(line_of '^PLAY ends')" -lt "$(line_of '^SAVED id=106 changes=4 ')" ] || fail "a copy was made while sound was playing"
grep -q 'in the middle of something' "$OUT/shim.log" || fail "the work was not noticed"
grep -q 'waiting because sound is' "$OUT/shim.log" || fail "the sound was not noticed"
grep -q 'was not kept' "$OUT/shim.log" || fail "a copy that was the same as the one before was kept"
[ "$(find "$OUT/copies" -type f | wc -l | tr -d ' ')" = "2" ] || fail "not two copies in the folder"
[ "$(cat "$OUT/copies"/*.wav | tr -d '\r' | sort | tr '\n' '|')" = "demo take, changed 3 times|demo take, changed 4 times|" ] ||
    fail "the two copies kept are not the newest two states"
echo "    copies kept: $(ls "$OUT/copies" | tr '\n' ';')"
rm -rf "$OUT"
echo "Autosave test on this PC passed."
