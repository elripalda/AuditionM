#!/bin/bash
# Tests of the app's native part. The first four need neither Wine nor any
# Adobe file.
#
#   build     compile it into a bare app bundle
#   shots     a picture of every window it can show, with made-up content
#   flow      the real launcher functions talking to the real windows
#   warnings  fail if the compiler warned about anything
#   full APP  a real first start of a fully built app, with a stand-in package
#
# Pictures and logs go to build/ui-shots.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
OUT="$ROOT/build/ui-shots"
APP="$ROOT/build/ui/AuditionM.app"
BIN="$APP/Contents/MacOS/Audition15"

build() {
    rm -rf "$ROOT/build/ui" "$OUT"
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OUT"
    sed -e "s/@VERSION@/0.0.0/g" -e "s/@BUILD@/1/g" "$ROOT/mac/Info.plist" >"$APP/Contents/Info.plist"
    plutil -lint "$APP/Contents/Info.plist"
    printf 'APPL????' >"$APP/Contents/PkgInfo"
    sed "s/@VERSION@/0.0.0/g" "$ROOT/mac/launcher.sh" >"$APP/Contents/Resources/launcher.sh"
    /bin/bash -n "$APP/Contents/Resources/launcher.sh"

    echo "==> Compiling"
    if ! bash "$ROOT/mac/app/build-stub.sh" "$APP" >"$OUT/compile.log" 2>&1; then
        cat "$OUT/compile.log"
        echo "::error::the native part did not compile"
        exit 1
    fi
    cat "$OUT/compile.log"
    if grep -q 'warning:' "$OUT/compile.log"; then
        echo "::warning::the native part compiled with warnings"
    fi
    echo "    $(file -b "$BIN" | head -n 1)"
    ls "$APP/Contents/Resources/ui" | sed 's/^/    /'
}

warnings() {
    if grep -q 'warning:' "$OUT/compile.log"; then
        grep -c 'warning:' "$OUT/compile.log" | sed 's/^/compiler warnings: /'
        echo "::error::the native part must compile without warnings"
        exit 1
    fi
    echo "No compiler warnings."
}

# shot MODE [NAME]: starts the app showing one window, takes its picture.
shot() {
    local mode="$1" name="${2:-$1}" id="" n=0 pid
    local log="$OUT/$name.txt"
    "$BIN" --ui-demo "$mode" --demo-seconds 15 --snapshot "$OUT/$name-own.png" >"$log" 2>&1 &
    pid=$!
    while [ -z "$id" ] && [ "$n" -lt 50 ]; do
        sleep 0.2
        id="$(awk '/^WINDOW /{print $2; exit}' "$log" 2>/dev/null || true)"
        n=$((n + 1))
    done
    sleep 3
    if [ -n "$id" ]; then
        screencapture -x -o -l"$id" "$OUT/$name.png" 2>>"$log" || echo "    $name: screencapture could not take the window"
    else
        echo "    $name: no window appeared"
    fi
    if [ "$name" = "setup" ] || [ "$name" = "splash" ]; then
        screencapture -x -t jpg "$OUT/$name-screen.jpg" 2>>"$log" || true
    fi
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if [ -s "$OUT/$name.png" ]; then
        echo "    $name: $(sips -g pixelWidth -g pixelHeight "$OUT/$name.png" 2>/dev/null | awk '/pixel/{printf "%s ", $2}')"
    elif [ -s "$OUT/$name-own.png" ]; then
        echo "    $name: only the app's own picture of the window"
    else
        echo "    $name: NO PICTURE"
        sed 's/^/        /' "$log" | tail -n 15
    fi
}

shots() {
    mkdir -p "$OUT"
    echo "==> Screen: $(system_profiler SPDisplaysDataType 2>/dev/null | awk -F': ' '/Resolution/{print $2; exit}')"
    local mode
    for mode in setup setup-file setup-error setup-installer progress progress-installer progress-plugins splash alert ask ask3 makers \
        maintenance working; do
        shot "$mode"
    done

    echo "==> The setup window and the splash again, with the system in dark mode"
    if osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true' >/dev/null 2>&1; then
        sleep 2
        shot setup setup-dark
        shot splash splash-dark
        osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false' >/dev/null 2>&1 || true
    else
        echo "    could not switch the system to dark mode"
    fi
}

# A transfer package made of placeholder files only.
make_package() {
    local dir="$1"
    mkdir -p "$dir/pkg/app/en_us" "$dir/pkg/runtime" "$dir/pkg/appdata" "$dir/pkg/registry"
    printf 'MZ placeholder, not a real program' >"$dir/pkg/app/Audition.exe"
    echo "placeholder" >"$dir/pkg/app/en_us/readme.txt"
    printf '[Placeholder]\r\n' >"$dir/pkg/appdata/AUDITION.INI"
    echo '{ "format": 1, "product": "Adobe Audition", "productVersion": "1.5", "fileVersion": "1.5.0.0" }' >"$dir/pkg/manifest.json"
    (cd "$dir/pkg" && zip -qr "$dir/Audition15-Transfer.zip" .)
}

expect() {
    if grep -Fq -- "$1" "$OUT/flow.log"; then
        echo "    ok: $1"
    else
        echo "    MISSING: $1"
        return 1
    fi
}

flow() {
    local T status=0
    T="$(cd "$(mktemp -d)" && pwd -P)"
    make_package "$T"
    mkdir -p "$OUT"
    : >"$OUT/flow.log"

    export AUDITION15_DATA_DIR="$T/data" AUDITION15_LOG_DIR="$T/logs"
    export AUDITIONM_UI_TEST=1 AUDITIONM_LAUNCHER="$ROOT/mac/app/ci-flow.sh"
    export AUDITIONM_UI_TEST_PACKAGE="$T/Audition15-Transfer.zip" AUDITIONM_UI_AUTO_ANSWER=2.5 AUDITIONM_SKIP_MIC=1
    export FLOW_OUT="$OUT" FLOW_REAL_LAUNCHER="$APP/Contents/Resources/launcher.sh"

    echo "==> Quick package check, as the setup window asks for it"
    local code=0
    /bin/bash "$FLOW_REAL_LAUNCHER" --check-package "$T/Audition15-Transfer.zip" || code=$?
    echo "    stand-in zip: $code (0 expected)"
    [ "$code" = "0" ]
    code=0
    /bin/bash "$FLOW_REAL_LAUNCHER" --check-package "$T/pkg" || code=$?
    echo "    its folder: $code (0 expected)"
    [ "$code" = "0" ]
    code=0
    (cd "$T" && zip -q other.zip pkg/appdata/AUDITION.INI)
    /bin/bash "$FLOW_REAL_LAUNCHER" --check-package "$T/other.zip" || code=$?
    echo "    some other zip: $code (3 expected)"
    [ "$code" = "3" ]

    echo "==> The launcher's functions against the real windows"
    perl -e 'alarm 300; exec @ARGV' "$BIN" >"$OUT/flow-stub.txt" 2>&1 || status=$?
    sed 's/^/    | /' "$OUT/flow.log"
    echo "    exit status: $status (7 expected)"
    if [ -s "$OUT/flow-stub.txt" ]; then
        echo "    what the app printed:"
        sed 's/^/    | /' "$OUT/flow-stub.txt" | tail -n 20
    fi
    [ "$status" = "7" ]
    expect "ui_active: yes"
    expect "choose_package: [$T/Audition15-Transfer.zip]"
    expect "mic: ["
    expect "ask: [Save Report]"
    expect "alert: returned"
    expect "makers: cancelled"
    expect "maintenance: returned"
    expect "done"
    expect "after-exit: 7"
    echo "Flow test passed."
}

# A real first start of the whole app: setup window, the three steps with the
# real Wine set-up and import, splash, start. In place of Audition the package
# holds a small Windows program of our own that shows one window for fifteen
# seconds, so the hand-over from the splash to a real window is checked too.
full() {
    local app="${1:?usage: ci-ui-test.sh full path/to/AuditionM.app}" T status=0 shooter count
    local bin="$app/Contents/MacOS/Audition15"
    T="$(cd "$(mktemp -d)" && pwd -P)"
    make_package "$T"
    mkdir -p "$OUT"

    if ! arch -x86_64 /usr/bin/true 2>/dev/null; then
        softwareupdate --install-rosetta --agree-to-license
    fi

    echo "==> Stand-in for Audition (a window for fifteen seconds)"
    i686-w64-mingw32-gcc -O2 -Wall -Wextra -mwindows -o "$T/pkg/app/Audition.exe" "$ROOT/mac/app/ci-window.c"
    echo "    $(file -b "$T/pkg/app/Audition.exe")"
    rm -f "$T/Audition15-Transfer.zip"
    (cd "$T/pkg" && zip -qr "$T/Audition15-Transfer.zip" .)

    export AUDITION15_DATA_DIR="$T/data" AUDITION15_LOG_DIR="$T/logs" WINEDEBUG=-all
    export AUDITIONM_UI_TEST=1 AUDITIONM_UI_TEST_PACKAGE="$T/Audition15-Transfer.zip"
    export AUDITIONM_UI_AUTO_ANSWER=2.5 AUDITIONM_SKIP_MIC=1

    # A picture every three seconds, and which app is in front at that moment.
    : >"$OUT/full-front.txt"
    (
        n=0
        while [ "$n" -lt 200 ]; do
            screencapture -x -t jpg "$OUT/full-$(printf '%03d' "$n").jpg" 2>/dev/null || true
            front="$(lsappinfo front 2>/dev/null || true)"
            printf '%03d %s %s\n' "$n" "$(date '+%H:%M:%S')" \
                "$(lsappinfo info -only bundleid -only name "$front" 2>/dev/null | tr '\n' ' ')" >>"$OUT/full-front.txt"
            sleep 3
            n=$((n + 1))
        done
    ) &
    shooter=$!

    echo "==> First start"
    perl -e 'alarm 900; exec @ARGV' "$bin" >"$OUT/full-stub.txt" 2>&1 || status=$?
    kill "$shooter" 2>/dev/null || true
    wait "$shooter" 2>/dev/null || true
    echo "    exit status: $status (0 expected: the stand-in closes by itself)"
    echo "--- launcher.log"
    cat "$T/logs/launcher.log" || true
    echo "--- what the app printed"
    tail -n 20 "$OUT/full-stub.txt" || true
    echo "--- which app was in front, every three seconds"
    cut -c1-150 "$OUT/full-front.txt" || true

    WINEPREFIX="$T/data/prefix" "$app/Contents/Resources/wine/bin/wineserver" -k >/dev/null 2>&1 || true
    grep -q 'import finished' "$T/logs/launcher.log"
    grep -q 'starting Audition.exe' "$T/logs/launcher.log"
    test -f "$T/data/prefix/drive_c/Program Files (x86)/Adobe/Audition 1.5/Audition.exe"
    test -f "$T/data/prefix/system.reg"
    [ "$status" = "0" ]
    # The native part saw the stand-in's window and let go of the splash.
    grep -q "window is on screen" "$OUT/full-stub.txt"
    count="$(ls "$OUT"/full-*.jpg 2>/dev/null | wc -l | tr -d ' ')"
    echo "    pictures taken: $count"
    echo "First-start test passed."
}

case "${1:-}" in
    build) build ;;
    shots) shots ;;
    flow) flow ;;
    warnings) warnings ;;
    full) full "${2:-}" ;;
    *)
        echo "usage: ci-ui-test.sh build | shots | flow | warnings | full path/to/AuditionM.app" >&2
        exit 1
        ;;
esac
