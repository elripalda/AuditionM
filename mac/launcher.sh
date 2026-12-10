#!/bin/bash
# AuditionM - launcher
#
# Runs your own copy of Adobe Audition 1.5 with the Wine build inside this app.
# The app contains no Adobe software. Your copy is imported once from the
# "Audition15-Transfer.zip" made on your Windows PC by tools/package-install.ps1.
#
# Written for the bash 3.2 that ships with macOS, using only tools present on
# a stock Mac (no Xcode, no Homebrew, no Python).

APP_NAME="AuditionM"
WRAPPER_VERSION="@VERSION@"

RES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
WINE_HOME="$RES/wine"
WINE="$WINE_HOME/bin/wine"
WINESERVER="$WINE_HOME/bin/wineserver"
# A copy of the Wine loader that sits beside the app's own executable, so
# macOS treats the running Audition as this app (Dock name and icon).
SESSION_EXE="$RES/$APP_NAME.app/Contents/MacOS/$APP_NAME"
WINE_MAIN="$SESSION_EXE"
[ -x "$WINE_MAIN" ] || WINE_MAIN="$WINE"
# This app's own executable (the native part that started this script).
APP_EXE="$(dirname "$RES")/MacOS/Audition15"

# Wine starts itself again from its own folder, so on its own macOS would name
# the running program "wine". CFProcessPath tells macOS's CoreFoundation which
# file to treat as the program, and so which app bundle it belongs to. Set
# only for Wine itself, right before it starts.
name_session() {
    local identity="$SESSION_EXE"
    # Being tried: the running Audition counted as this app itself instead of
    # as the small app inside it, so that an app kept in the Dock shows one
    # tile while it runs, not two. Switched on by AUDITIONM_IDENTITY=app or an
    # empty file ".one-dock-tile" in the data folder.
    if [ "${AUDITIONM_IDENTITY:-}" = "app" ] || [ -f "$DATA_DIR/.one-dock-tile" ]; then
        [ -x "$APP_EXE" ] && identity="$APP_EXE"
    fi
    [ -x "$identity" ] && export CFProcessPath="$identity"
    return 0
}

DATA_DIR="${AUDITION15_DATA_DIR:-$HOME/Library/Application Support/Audition 1.5}"
LOG_DIR="${AUDITION15_LOG_DIR:-$HOME/Library/Logs/Audition 1.5}"
NONINTERACTIVE="${AUDITION15_NONINTERACTIVE:-0}"

export WINEPREFIX="$DATA_DIR/prefix"
if [ -z "${WINEDEBUG:-}" ]; then
    if [ -f "$DATA_DIR/.detailed-logging" ]; then
        # Switched on from the maintenance menu when chasing an audio problem.
        export WINEDEBUG="fixme-all,+seh,+winmm,+mmdevapi,+coreaudio,+timestamp"
    else
        # +seh records the address of any fault, even one Audition handles itself.
        export WINEDEBUG="fixme-all,+seh"
    fi
fi
# No .NET/HTML engine download prompts, and no stray shortcut apps on the Mac.
export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:-mscoree=d;mshtml=d;winemenubuilder.exe=d}"
export PATH="$WINE_HOME/bin:$PATH"
export DYLD_FALLBACK_LIBRARY_PATH="$WINE_HOME/lib:/usr/lib${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}"

# Same location as on the Windows PC, so saved settings keep pointing at real files.
INSTALL_WIN='C:\Program Files (x86)\Adobe\Audition 1.5'
INSTALL_DIR="$WINEPREFIX/drive_c/Program Files (x86)/Adobe/Audition 1.5"
SYS32="$WINEPREFIX/drive_c/windows/syswow64"

# Plugin bridge: lets Audition use the Audio Unit plugins installed on this Mac.
BRIDGE_HOST="$RES/bridge/aubridge-host"
BRIDGE_DLL="$RES/bridge/aubridge.dll"
# One port per Mac user, so two people signed in at once each get their own helper.
BRIDGE_PORT="${AUBRIDGE_PORT:-$((47815 + $(id -u) % 1000))}"
VST_ROOT="$INSTALL_DIR/vstplugins"
VST_DIR="$VST_ROOT/Mac Audio Units"
# Optional list of plugin makers to show in Audition, one per line. Empty or missing = all.
MAKERS_FILE="$DATA_DIR/plugin-makers.txt"

# In-app shim: puts Audition's menus in the Mac menu bar and matches the title
# bar to the window. A small Windows library inside Audition (SHIM_DLL), its
# Mac half beside Wine's own libraries (SHIM_SO), and the program that starts
# Audition with the library loaded (SHIM_START).
SHIM_DLL="$WINE_HOME/lib/wine/i386-windows/auditionm.dll"
SHIM_SO="$WINE_HOME/lib/wine/x86_64-unix/auditionm.so"
SHIM_START="$RES/shim/auditionm-start.exe"
# Where a file opened from Finder is left for the Audition that is already
# running (--open writes a request here; the shim inside Audition takes it).
OPEN_REQUESTS="$DATA_DIR/open-requests"

PROGRESS_PID=""
FORCE_IMPORT=0
# Work that must not outlive this script if it is stopped (the app quit during
# setup): an unpacked transfer package, and a disc image it mounted.
CLEANUP_DIR=""
MOUNTED_IMAGE=""
# Set when the set of Mac plugin stand-ins was rebuilt during this start.
STANDINS_CHANGED=0

# ----------------------------------------------------------------------------
# Small helpers
# ----------------------------------------------------------------------------

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_DIR/launcher.log"
}

cleanup_on_exit() {
    if [ -n "$MOUNTED_IMAGE" ]; then
        /usr/bin/hdiutil detach -quiet -force "$MOUNTED_IMAGE" >/dev/null 2>&1
        MOUNTED_IMAGE=""
    fi
    if [ -n "$CLEANUP_DIR" ]; then
        rm -rf "$CLEANUP_DIR"
        CLEANUP_DIR=""
    fi
}

# Keeps a log that is only ever added to (launcher.log, setup.log) from
# growing for good: past 1 MB, only its last 2000 lines stay.
trim_log() {
    local file="$LOG_DIR/$1" size
    [ -f "$file" ] || return 0
    size="$(wc -c <"$file" 2>/dev/null | tr -d ' ')"
    if [ "${size:-0}" -gt 1048576 ]; then
        tail -n 2000 "$file" >"$file.trim" 2>/dev/null && mv "$file.trim" "$file"
    fi
}

# Is a usable copy of Audition in place? A setup that was cut short leaves
# the marker behind, and is done again.
audition_ready() {
    [ -f "$INSTALL_DIR/Audition.exe" ] && [ ! -f "$DATA_DIR/.setup-unfinished" ]
}

# ----------------------------------------------------------------------------
# Native windows
# ----------------------------------------------------------------------------
#
# The app's native part (Contents/MacOS/Audition15) draws every window. It
# listens on two named pipes in the folder AUDITIONM_UI_DIR: this script writes
# one request per line to "req" and, for a question, reads one line from "rep".
# Fields are separated by tabs; a line break inside a field travels as the
# character \036. Without that folder (command-line use, automated runs) the
# osascript dialogs further down are used instead.

UI_NL=$'\n'
UI_RS=$'\036'
UI_TAB=$'\t'

ui_active() {
    [ "$NONINTERACTIVE" != "1" ] && [ -n "${AUDITIONM_UI_DIR:-}" ] && [ -n "${AUDITIONM_UI_PID:-}" ] &&
        [ -p "$AUDITIONM_UI_DIR/req" ] && kill -0 "$AUDITIONM_UI_PID" 2>/dev/null
}

# ui_send verb [field...]
ui_send() {
    local line="$1" field
    shift
    for field in "$@"; do
        field="${field//$UI_TAB/ }"
        field="${field//$UI_NL/$UI_RS}"
        line="$line$UI_TAB$field"
    done
    # The native part gone (a crash, Force Quit): say nothing rather than wait.
    kill -0 "$AUDITIONM_UI_PID" 2>/dev/null || return 1
    # Opened for reading and writing, so opening never waits for a reader.
    { printf '%s\n' "$line" >&8; } 8<>"$AUDITIONM_UI_DIR/req"
}

# ui_request verb [field...]
# Sends a question and prints the answer. Gives up if the native part has gone.
ui_request() {
    local reply=""
    exec 9<>"$AUDITIONM_UI_DIR/rep" || return 1
    if ui_send "$@"; then
        while ! IFS= read -r -t 2 reply <&9; do
            kill -0 "$AUDITIONM_UI_PID" 2>/dev/null || break
        done
    fi
    exec 9<&-
    printf '%s' "${reply//$UI_RS/$UI_NL}"
}

alert() {
    log "ALERT: $1"
    if [ "$NONINTERACTIVE" = "1" ]; then
        printf '%s\n' "$1" >&2
        return 0
    fi
    if ui_active; then
        ui_request alert "$1" >/dev/null
        return 0
    fi
    /usr/bin/osascript \
        -e 'on run argv' \
        -e 'activate' \
        -e 'display dialog (item 2 of argv) with title (item 1 of argv) buttons {"OK"} default button 1' \
        -e 'end run' \
        "$APP_NAME" "$1" >/dev/null 2>&1
}

# ask "message" "default button" "second button" ["third button"]
# Prints the button that was clicked.
ask() {
    if ui_active; then
        if [ -n "${4:-}" ]; then
            ui_request ask "$1" "$2" "$3" "$4"
        else
            ui_request ask "$1" "$2" "$3"
        fi
        return 0
    fi
    if [ -n "${4:-}" ]; then
        /usr/bin/osascript \
            -e 'on run argv' \
            -e 'activate' \
            -e 'set r to display dialog (item 2 of argv) with title (item 1 of argv) buttons {item 5 of argv, item 4 of argv, item 3 of argv} default button 3' \
            -e 'return button returned of r' \
            -e 'end run' \
            "$APP_NAME" "$1" "$2" "$3" "$4" 2>/dev/null
    else
        /usr/bin/osascript \
            -e 'on run argv' \
            -e 'activate' \
            -e 'set r to display dialog (item 2 of argv) with title (item 1 of argv) buttons {item 4 of argv, item 3 of argv} default button 2' \
            -e 'return button returned of r' \
            -e 'end run' \
            "$APP_NAME" "$1" "$2" "$3" 2>/dev/null
    fi
}

progress_start() {
    log "$1"
    if [ "$NONINTERACTIVE" = "1" ]; then
        printf '%s\n' "$1" >&2
        return 0
    fi
    if ui_active; then
        ui_send progress "$1"
        return 0
    fi
    /usr/bin/osascript \
        -e 'on run argv' \
        -e 'activate' \
        -e 'display dialog (item 2 of argv) with title (item 1 of argv) buttons {"Working..."} giving up after 1200' \
        -e 'end run' \
        "$APP_NAME" "$1" >/dev/null 2>&1 &
    PROGRESS_PID=$!
}

progress_stop() {
    if ui_active; then
        ui_send progress-stop
    fi
    if [ -n "$PROGRESS_PID" ]; then
        kill "$PROGRESS_PID" >/dev/null 2>&1
        wait "$PROGRESS_PID" 2>/dev/null
        PROGRESS_PID=""
    fi
}

# progress_update DONE TOTAL
# Called while a long job advances, so its window can show "N of M".
progress_update() {
    if ui_active; then
        ui_send progress-count "$1" "$2"
    fi
}

fatal() {
    progress_stop
    alert "$1

Log files are in: $LOG_DIR"
    exit 1
}

run_wine() {
    "$WINE" "$@" >>"$LOG_DIR/setup.log" 2>&1
}

# /Users/me/x.wav -> Z:\Users\me\x.wav  (Wine maps Z: to the Mac's root folder)
to_z() {
    printf 'Z:%s' "$(printf '%s' "$1" | tr '/' '\\')"
}

# Make a non-C: drive letter exist, backed by a folder in the data directory.
ensure_drive() {
    local letter="$1"
    case "$letter" in
        [abd-y]) ;;
        *) return 1 ;;
    esac
    mkdir -p "$DATA_DIR/drives/$letter" "$WINEPREFIX/dosdevices"
    if [ ! -e "$WINEPREFIX/dosdevices/$letter:" ]; then
        ln -s "$DATA_DIR/drives/$letter" "$WINEPREFIX/dosdevices/$letter:"
    fi
}

# C:\Users\Me\Temp -> the matching folder inside the Wine prefix.
win_to_unix() {
    local path="$1" letter rest
    letter="$(printf '%s' "$path" | cut -c1 | tr 'A-Z' 'a-z')"
    rest="$(printf '%s' "$path" | cut -c3- | tr '\\' '/')"
    rest="${rest#/}"
    case "$rest" in
        Users/*) rest="users/${rest#Users/}" ;;
    esac
    if [ "$letter" = "c" ]; then
        printf '%s/drive_c/%s' "$WINEPREFIX" "$rest"
    elif ensure_drive "$letter"; then
        printf '%s/drives/%s/%s' "$DATA_DIR" "$letter" "$rest"
    else
        return 1
    fi
}

wine_user_dir() {
    local dir="$WINEPREFIX/drive_c/users/$(id -un)"
    if [ -d "$dir" ]; then
        printf '%s' "$dir"
        return 0
    fi
    for dir in "$WINEPREFIX/drive_c/users"/*; do
        case "$(basename "$dir")" in
            Public | public) continue ;;
        esac
        if [ -d "$dir" ]; then
            printf '%s' "$dir"
            return 0
        fi
    done
    return 1
}

option_key_held() {
    [ "$NONINTERACTIVE" = "1" ] && return 1
    # The app's native part has already looked.
    if [ -n "${AUDITIONM_OPTION_HELD:-}" ]; then
        [ "$AUDITIONM_OPTION_HELD" = "1" ]
        return
    fi
    [ "$(/usr/bin/osascript -l JavaScript -e 'ObjC.import("Cocoa"); ($.NSEvent.modifierFlags & 524288) ? "1" : "0"' 2>/dev/null)" = "1" ]
}

# ----------------------------------------------------------------------------
# Logs and problem reports
# ----------------------------------------------------------------------------

# Keep the logs of the last five runs instead of overwriting them.
# Starts a log anew and keeps what the run before wrote, as NAME.1.log. After
# a freeze the app gets opened again before anyone reads why it froze.
start_log() {
    local file="$LOG_DIR/$1.log"
    if [ -s "$file" ]; then
        mv -f "$file" "$LOG_DIR/$1.1.log"
    fi
    : >"$file"
}

rotate_logs() {
    local i
    rm -f "$LOG_DIR/wine.5.log"
    for i in 4 3 2 1; do
        if [ -f "$LOG_DIR/wine.$i.log" ]; then
            mv "$LOG_DIR/wine.$i.log" "$LOG_DIR/wine.$((i + 1)).log"
        fi
    done
    if [ -f "$LOG_DIR/wine.log" ]; then
        mv "$LOG_DIR/wine.log" "$LOG_DIR/wine.1.log"
    fi
    : >"$LOG_DIR/.last-launch"
}

# Audition writes "errorlog-<date>(<time>).log" when its own crash handler
# fires. Prints the ones found, newest first.
newest_error_logs() {
    local roots=()
    [ -d "$WINEPREFIX/drive_c" ] && roots+=("$WINEPREFIX/drive_c")
    [ -d "$DATA_DIR/drives" ] && roots+=("$DATA_DIR/drives")
    [ "${#roots[@]}" -gt 0 ] || return 0
    find "${roots[@]}" -type f -name 'errorlog-*.log' -exec ls -t {} + 2>/dev/null
}

# Gathers logs into a zip and a short text summary. Prints the zip's path.
collect_report() {
    local stamp out_dir work report summary name file count
    stamp="$(date +%Y%m%d-%H%M%S)"
    out_dir="${AUDITION15_REPORT_DIR:-$HOME/Desktop}"
    name="Audition15-Report-$stamp"
    work="$(mktemp -d "${TMPDIR:-/tmp}/audition15-report.XXXXXX")" || return 1
    report="$work/$name"
    summary="$report/summary.txt"
    mkdir -p "$report" "$out_dir"

    # The last two runs of Wine; the older ones can be large with detailed logging.
    for file in "$LOG_DIR"/*.log; do
        case "$(basename "$file")" in
            wine.[2-9].log) continue ;;
        esac
        [ -f "$file" ] && cp "$file" "$report/" 2>/dev/null
    done

    count=0
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        cp "$file" "$report/" 2>/dev/null
        count=$((count + 1))
        [ "$count" -ge 3 ] && break
    done <<EOF
$(newest_error_logs)
EOF

    # macOS's own crash and hang reports for Wine, if it made any.
    count=0
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        cp "$file" "$report/" 2>/dev/null
        count=$((count + 1))
        [ "$count" -ge 3 ] && break
    done <<EOF
$(ls -t "$HOME/Library/Logs/DiagnosticReports"/wine* "$HOME/Library/Logs/DiagnosticReports"/Audition15* 2>/dev/null)
EOF

    {
        printf '%s, wrapper %s\n' "$APP_NAME" "$WRAPPER_VERSION"
        printf 'Report made: %s\n' "$(date)"
        printf 'macOS %s, %s\n' "$(/usr/bin/sw_vers -productVersion 2>/dev/null)" "$(uname -m)"
        printf 'Microphone permission at last start: %s\n' "$(cat "$DATA_DIR/.mic-status" 2>/dev/null || printf 'not recorded')"
        printf 'Wine: %s\n' "$("$WINE" --version 2>/dev/null)"
        printf '\n--- Audio devices ---\n'
        /usr/sbin/system_profiler SPAudioDataType 2>/dev/null
    } >"$report/system.txt"

    {
        printf '%s - problem summary\n' "$APP_NAME"
        printf 'wrapper %s, macOS %s, %s, %s\n' "$WRAPPER_VERSION" \
            "$(/usr/bin/sw_vers -productVersion 2>/dev/null)" "$(uname -m)" "$(date '+%Y-%m-%d %H:%M')"
        printf 'Microphone permission at last start: %s\n' "$(cat "$DATA_DIR/.mic-status" 2>/dev/null || printf 'not recorded')"
        printf '\n=== Audio devices in use ===\n'
        grep -E '^ {8}[^ ].*:$|Default (Input|Output) Device|Current SampleRate|Input Channels|Output Channels' \
            "$report/system.txt" | cut -c1-110
        file="$(newest_error_logs | head -n 1)"
        if [ -n "$file" ]; then
            printf '\n=== Audition error log: %s ===\n' "$(basename "$file")"
            head -n 40 "$file" | tr -d '\r' | cut -c1-160
        else
            printf '\n=== Audition error log: none found ===\n'
        fi
        printf '\n=== Wine log: faults and errors (last run) ===\n'
        grep -E 'err:|Unhandled|code=c00|EXCEPTION' "$LOG_DIR/wine.log" 2>/dev/null | tail -n 25 | cut -c1-200
        printf '\n=== Wine log: last lines ===\n'
        tail -n 12 "$LOG_DIR/wine.log" 2>/dev/null | cut -c1-200
        # How much was written says how much work the logging itself is: faults
        # that Audition deals with by itself are each noted in full.
        printf '\n=== Size of the logs ===\n'
        printf 'wine.log: %s lines, %s faults noted\n' "$(wc -l <"$LOG_DIR/wine.log" 2>/dev/null | tr -d ' ')" \
            "$(grep -c 'seh:dispatch_exception' "$LOG_DIR/wine.log" 2>/dev/null)"
        # When each part of the last start happened.
        printf '\n=== Last start, step by step ===\n'
        grep -E 'launcher start|plugin list looked at|helper started|starting Audition|in-app shim' "$LOG_DIR/launcher.log" 2>/dev/null | tail -n 6 | cut -c1-160
        grep -E 'started, Mac half|main window .* attached|menu bar: ' "$LOG_DIR/shim.log" 2>/dev/null | head -n 3 | cut -c1-160
        # What the part inside Audition did (menus, file window, right-click
        # menus, files from Finder). It never writes file names.
        printf '\n=== Inside Audition (last run) ===\n'
        grep -v -E 'autosave: (choosing|the program asked|a copy|the copy)' "$LOG_DIR/shim.log" 2>/dev/null | tail -n 45 | cut -c1-200
        # Autosave says a few lines for every copy; kept apart so they do not
        # push everything else out of the lines above.
        printf '\n=== Autosave and fonts (last run) ===\n'
        printf 'set to: every %s minutes; font: %s%s\n' "$(head -n 1 "$DATA_DIR/.autosave-minutes" 2>/dev/null || echo 0)" \
            "$(head -n 1 "$DATA_DIR/.font-choice" 2>/dev/null)" "$([ -f "$DATA_DIR/.font-bold" ] && echo ', bold')"
        grep -E 'autosave: (ready|not possible|every|switched)|sound watch|fonts:' "$LOG_DIR/shim.log" 2>/dev/null | tail -n 6 | cut -c1-220
        grep -m 1 'the program asked where to save' "$LOG_DIR/shim.log" 2>/dev/null | cut -c1-240
        grep -E 'autosave|save window' "$LOG_DIR/shim.log" 2>/dev/null |
            grep -v -E 'autosave: (ready|not possible|every|switched)|the program asked' | tail -n 14 | cut -c1-220
        # Plugins that were slow, stuck or failed, by name, and how long sound
        # took to go through them: from this run and from the one before,
        # because after a freeze the app has usually been opened again.
        printf '\n=== Plugins: timings and trouble (the run before, then this one) ===\n'
        cat "$LOG_DIR/bridge.1.log" "$LOG_DIR/bridge-audition.1.log" "$LOG_DIR/bridge.log" "$LOG_DIR/bridge-audition.log" 2>/dev/null |
            grep -E 'stuck|slow|cannot|could not|no answer|went away|given up|ended|audio:|sound stopped|closing:|took [0-9.]+ ms|opened' |
            tail -n 50 | cut -c1-230
        # Audition's menus by name, with how many items each holds. Items are
        # named only where the app looks for a command by its name; recent
        # files and plugin names stay out of this summary.
        printf '\n=== Audition'"'"'s menus as read ===\n'
        awk -F'\t' '
            $1 == 0 { if (name != "") printf "  %s (%d)\n", name, count; name = $5; count = 0; next }
            { count++ }
            $1 == 1 && $5 ~ /^(Open\.\.\.|Open As\.\.\.|Open Session\.\.\.|Import\.\.\.|Save|Save As\.\.\.|Save Copy As\.\.\.|Save All|Save Session|Save Session As\.\.\.|Refresh Effects List|Settings\.\.\.|Preferences\.\.\.|Exit|Quit)$/ {
                found = found "      has: " $5 " (in " name ")\n"
            }
            END { if (name != "") printf "  %s (%d)\n", name, count; printf "%s", found }
        ' "$LOG_DIR/menu.log" 2>/dev/null | head -n 60
    } >"$summary"

    (cd "$work" && /usr/bin/zip -qr "$out_dir/$name.zip" "$name")
    cp "$summary" "$out_dir/$name.txt"
    rm -rf "$work"
    log "problem report saved: $out_dir/$name.zip"
    printf '%s\n' "$out_dir/$name.zip"
    if [ "$NONINTERACTIVE" != "1" ]; then
        /usr/bin/open -e "$out_dir/$name.txt"
    fi
}

# Called by the app's native stub once Audition has closed.
after_exit() {
    local status="${1:-0}" unexpected=0 newest answer
    [ "$NONINTERACTIVE" = "1" ] && return 0
    case "$status" in
        '' | *[!0-9]*) status=0 ;;
    esac
    # 128 and above means the program was killed rather than quitting.
    [ "$status" -ge 128 ] && unexpected=1
    newest="$(newest_error_logs | head -n 1)"
    if [ -n "$newest" ] && [ -f "$LOG_DIR/.last-launch" ] && [ "$newest" -nt "$LOG_DIR/.last-launch" ]; then
        unexpected=1
    fi
    if grep -q 'Unhandled exception\|wine: Unhandled' "$LOG_DIR/wine.log" 2>/dev/null; then
        unexpected=1
    fi
    # Audition catches its own faults, shows "Shutting Down" and exits with a
    # normal status. A memory fault close to the end of the log gives it away.
    if tail -n 400 "$LOG_DIR/wine.log" 2>/dev/null | grep -q 'dispatch_exception code=c0000005'; then
        unexpected=1
    fi
    [ "$unexpected" = "1" ] || return 0
    log "Audition closed unexpectedly (status $status)"
    answer="$(ask "Audition closed unexpectedly.

Save a problem report to your Desktop? It gathers the log files and opens a short summary, so the cause can be found." "Save Report" "Not Now")"
    if [ "$answer" = "Save Report" ]; then
        collect_report >/dev/null
    fi
}

# ----------------------------------------------------------------------------
# Look and feel
# ----------------------------------------------------------------------------

# The Mac font used for "modern". Lucida Grande was drawn for small interface
# text, so it stays sturdy at the 8-point size Audition's dialogs ask for.
# (Helvetica Neue was tried first and came out too thin to read.)
MODERN_FONT="Lucida Grande"

# Turns a font choice into a font family: "modern" is the default Mac font,
# "classic" stays "classic", anything else is taken as a font's name.
font_family() {
    case "$1" in
        modern | '') printf '%s' "$MODERN_FONT" ;;
        *) printf '%s' "$1" ;;
    esac
}

# set_font "Font Name" | classic
# Swaps the 2004 dialog and menu fonts for the named, smoothed font, or with
# "classic" puts the original fonts back. Takes effect the next time Audition
# starts.
set_font() {
    local file="$DATA_DIR/font.reg" face="$1"
    {
        printf 'REGEDIT4\r\n\r\n'
        printf '[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontSubstitutes]\r\n'
        if [ "$face" != "classic" ]; then
            printf '"MS Sans Serif"="%s"\r\n' "$face"
            printf '"Microsoft Sans Serif"="%s"\r\n' "$face"
            printf '"Tahoma"="%s"\r\n' "$face"
            printf '"MS Shell Dlg"="%s"\r\n' "$face"
            printf '"MS Shell Dlg 2"="%s"\r\n\r\n' "$face"
            printf '[HKEY_CURRENT_USER\\Control Panel\\Desktop]\r\n'
            printf '"FontSmoothing"="2"\r\n'
            printf '"FontSmoothingType"=dword:00000001\r\n'
            # A lower gamma gives the smoothed letters heavier strokes.
            printf '"FontSmoothingGamma"=dword:000003e8\r\n\r\n'
        else
            printf '"MS Sans Serif"=-\r\n'
            printf '"Microsoft Sans Serif"=-\r\n'
            printf '"Tahoma"=-\r\n'
            printf '"MS Shell Dlg"="Tahoma"\r\n'
            printf '"MS Shell Dlg 2"="Tahoma"\r\n\r\n'
        fi
    } >"$file"
    run_wine regedit /S "$(to_z "$file")"
}

# Sharper Text (AuditionM > Options, `.sharper-text`): on a Retina screen, Wine
# draws at the screen's full resolution and tells Audition the screen has
# twice the dots per inch, so Windows text comes out sharp. Programs of 2004
# draw some things at a fixed size, which then come out smaller, so this is a
# switch to try, off unless chosen. Only a Retina main screen gets it.
SHARPER_SCALE=1
main_screen_scale() {
    # The Mac test's way of having a Retina screen on GitHub's Mac, which has none.
    if [ -n "${AUDITIONM_TEST_SCREEN_SCALE:-}" ]; then
        printf '%s\n' "$AUDITIONM_TEST_SCREEN_SCALE"
        return 0
    fi
    /usr/bin/osascript -l JavaScript -e 'ObjC.import("AppKit"); $.NSScreen.mainScreen.backingScaleFactor' 2>/dev/null |
        cut -d. -f1
}

apply_sharper_text() {
    local wanted="off" scale file="$DATA_DIR/sharper.reg"
    if [ -f "$DATA_DIR/.sharper-text" ]; then
        scale="$(main_screen_scale)"
        if [ "${scale:-1}" -ge 2 ] 2>/dev/null; then
            wanted="on"
        else
            log "sharper text: chosen, but the main screen is not a Retina screen; left off"
        fi
    fi
    [ "$wanted" = "on" ] && SHARPER_SCALE=2
    [ "$(cat "$DATA_DIR/.sharper-applied" 2>/dev/null)" = "$wanted" ] && return 0
    [ -f "$DATA_DIR/.sharper-applied" ] || [ "$wanted" = "on" ] || return 0
    {
        printf 'REGEDIT4\r\n\r\n'
        printf '[HKEY_CURRENT_USER\\Software\\Wine\\Mac Driver]\r\n'
        if [ "$wanted" = "on" ]; then
            printf '"RetinaMode"="y"\r\n\r\n'
            printf '[HKEY_CURRENT_USER\\Control Panel\\Desktop]\r\n"LogPixels"=dword:000000c0\r\n\r\n'
            # Without this Wine would draw the program at the old size and
            # enlarge the picture, which is no sharper than before.
            printf '[HKEY_CURRENT_USER\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AppCompatFlags\\Layers]\r\n'
            printf '@="HIGHDPIAWARE"\r\n\r\n'
        else
            printf '"RetinaMode"=-\r\n\r\n'
            printf '[HKEY_CURRENT_USER\\Control Panel\\Desktop]\r\n"LogPixels"=dword:00000060\r\n\r\n'
            printf '[HKEY_CURRENT_USER\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AppCompatFlags\\Layers]\r\n'
            printf '@=-\r\n\r\n'
        fi
    } >"$file"
    if run_wine regedit /S "$(to_z "$file")"; then
        printf '%s\n' "$wanted" >"$DATA_DIR/.sharper-applied"
        log "sharper text: $wanted"
    fi
}

# Applies the chosen font once per change. The modern font is the default.
apply_font_choice() {
    local wanted
    [ -f "$DATA_DIR/.font-choice" ] || printf 'modern\n' >"$DATA_DIR/.font-choice"
    # Compare by the actual font, so a new default reaches existing setups.
    wanted="$(font_family "$(head -n 1 "$DATA_DIR/.font-choice")")"
    [ "$(cat "$DATA_DIR/.font-applied" 2>/dev/null)" = "$wanted" ] && return 0
    if set_font "$wanted"; then
        printf '%s\n' "$wanted" >"$DATA_DIR/.font-applied"
        log "font: $wanted"
    fi
}

# ----------------------------------------------------------------------------
# Plugin bridge
# ----------------------------------------------------------------------------

bridge_available() {
    [ -x "$BRIDGE_HOST" ] && [ -f "$BRIDGE_DLL" ] && [ -d "$INSTALL_DIR" ]
}

# run_with_timeout SECONDS command...   (returns 124 when it had to be stopped)
run_with_timeout() {
    local limit=$(($1 * 10)) waited=0 pid
    shift
    "$@" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -ge "$limit" ]; then
            kill -9 "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 0.1
        waited=$((waited + 1))
    done
    wait "$pid"
}

# "Acme Audio: Acme Compressor" -> "Acme Compressor"
plugin_display_name() {
    local name="$1"
    case "$name" in
        *": "*) name="${name#*: }" ;;
    esac
    printf '%s' "$name"
}

# A file name Windows and a 2004 program are both happy with.
plugin_file_name() {
    local name
    name="$(plugin_display_name "$1" | LC_ALL=C tr -c 'A-Za-z0-9 ._()+&-' '_' | cut -c1-60)"
    name="$(printf '%s' "$name" | sed -e 's/[ .]*$//' -e 's/^[ .]*//')"
    [ -n "$name" ] || name="Audio Unit"
    printf '%s' "$name"
}

# "Acme Audio: Acme Compressor" -> "Acme Audio"
plugin_maker() {
    case "$1" in
        *": "*) printf '%s' "${1%%: *}" ;;
        *) printf 'Other' ;;
    esac
}

# Is this maker wanted? Everything is, until the user has chosen makers.
maker_selected() {
    [ -s "$MAKERS_FILE" ] || return 0
    grep -Fxq -- "$1" "$MAKERS_FILE"
}

# Prints "count<TAB>maker" for a plugin list file, biggest maker first.
list_makers() {
    awk -F'\t' '{ n = index($4, ": "); m = n ? substr($4, 1, n - 1) : "Other"; c[m]++ }
                END { for (m in c) printf "%d\t%s\n", c[m], m }' "$1" | sort -rn
}

# Lets the user pick which makers' plugins Audition should show.
# $1 = plugin list file. Writes MAKERS_FILE; fails if the user backs out.
choose_makers() {
    local source="$1" items="$DATA_DIR/makers-menu.txt" total picked
    [ "$NONINTERACTIVE" = "1" ] && return 1
    total="$(wc -l <"$source" | tr -d ' ')"
    {
        printf 'Everything (%s plugins)\n' "$total"
        list_makers "$source" | awk -F'\t' '{ printf "%s (%d)\n", $2, $1 }'
    } >"$items"
    if ui_active; then
        picked="$(ui_request makers "$total" "$items")"
    else
        picked="$(/usr/bin/osascript \
        -e 'on run argv' \
        -e 'activate' \
        -e 'set shown to {}' \
        -e 'repeat with entry in paragraphs of (do shell script "cat " & quoted form of (item 2 of argv))' \
        -e 'if (entry as text) is not "" then set end of shown to (entry as text)' \
        -e 'end repeat' \
        -e 'set r to choose from list shown with title (item 1 of argv) with prompt (item 3 of argv) with multiple selections allowed' \
        -e 'if r is false then return "cancelled"' \
        -e 'set AppleScript'"'"'s text item delimiters to linefeed' \
        -e 'return r as text' \
        -e 'end run' \
        "$APP_NAME" "$items" "This Mac has $total effect plugins. Which makers do you want in Audition?

Hold Command to pick more than one. You can change this later from the maintenance menu." 2>/dev/null)"
    fi
    rm -f "$items"
    [ -n "$picked" ] && [ "$picked" != "cancelled" ] || return 1
    if printf '%s\n' "$picked" | grep -q '^Everything ('; then
        : >"$MAKERS_FILE"
    else
        printf '%s\n' "$picked" | tr '\r' '\n' | sed -e 's/ ([0-9]*)$//' -e '/^$/d' >"$MAKERS_FILE"
    fi
    # A choice made here is the user's own and stays (see forget_old_maker_choice).
    : >"$DATA_DIR/.makers-by-hand"
    log "bridge: makers chosen: $(tr '\n' ',' <"$MAKERS_FILE")"
}

# Versions before 1.0 asked at first start which plugin makers to list,
# because a long list did not show whole. The question is gone, and an answer
# given to it must not go on limiting the list. A choice made since, by hand
# from the maintenance menu, is marked as such and kept.
forget_old_maker_choice() {
    [ -s "$MAKERS_FILE" ] || return 0
    [ -f "$DATA_DIR/.makers-by-hand" ] && return 0
    mv "$MAKERS_FILE" "$MAKERS_FILE.before-1.0" 2>/dev/null || return 0
    log "bridge: the choice of plugin makers made for an earlier version no longer limits the list"
}

# Looks at one plugin in its own short-lived process, so one that hangs or
# crashes cannot take the others down. $5 = where to record the result.
describe_one() {
    local info="$5"
    if run_with_timeout 20 "$BRIDGE_HOST" --describe "$1" "$2" "$3" >"$info.tmp" 2>>"$LOG_DIR/bridge.log" &&
        grep -q '^params=' "$info.tmp"; then
        mv "$info.tmp" "$info"
    else
        rm -f "$info.tmp"
        printf 'unusable\n' >"$info"
        log "bridge: skipped $4 (it could not be opened)"
    fi
}

# Was this plugin looked at by the current version of the helper?
info_current() {
    [ -f "$1" ] && grep -Eq '^(layout=|unusable$)' "$1"
}

# Can Audition use this plugin? It asks every effect for stereo in and stereo
# out, and files mono-only ones under "Unsupported". Many makers ship one
# plugin again as a mono Audio Unit and as a mono-to-stereo one; listing those
# copies would only make the list longer. $1 = what is known about the plugin.
usable_layout() {
    [ -f "$DATA_DIR/.all-plugin-variants" ] && return 0
    ! grep -Eq '^layout=(mono|mono-to-stereo|other)$' "$1"
}

# Makes one stand-in VST per usable effect Audio Unit on this Mac, in
# Audition's vstplugins folder. Prints the number of stand-ins.
#   auto    only when the Mac's plugins, the chosen makers or this app changed
#   relist  rebuild the folder from what is already known about each plugin
#   rescan  forget what is known and look at every plugin again
generate_standins() {
    local mode="${1:-auto}" list="$DATA_DIR/au-list.txt" fresh="$DATA_DIR/au-list.new" cache="$DATA_DIR/au-cache"
    local groups="$DATA_DIR/plugin-groups.txt"
    local type subtype manufacturer name info base target shown maker n=0 count=0 total wanted=0 looked=0 skipped=0
    local signature quick pids=""

    forget_old_maker_choice

    # Asking macOS for every plugin takes a second or two on a Mac with a
    # thousand of them, at every start. Whether anything changed can be told
    # much faster from the names and dates in the plugin folders. Plugins that
    # live elsewhere (inside an app) are caught by the full look, which still
    # happens once a day.
    quick="$WRAPPER_VERSION $(/bin/ls -lT "/Library/Audio/Plug-Ins/Components" "$HOME/Library/Audio/Plug-Ins/Components" 2>/dev/null | cksum)"
    [ -f "$MAKERS_FILE" ] && quick="$quick $(cksum <"$MAKERS_FILE")"
    [ -f "$DATA_DIR/.all-plugin-variants" ] && quick="$quick all-variants"
    if [ "$mode" = "auto" ] && [ -d "$VST_DIR" ] && [ "$(cat "$DATA_DIR/.bridge-quick" 2>/dev/null)" = "$quick" ] &&
        [ -n "$(find "$DATA_DIR/.bridge-quick" -mmin -1440 2>/dev/null)" ]; then
        find "$VST_DIR" -name '*.dll' | wc -l | tr -d ' '
        return 0
    fi

    if ! run_with_timeout 120 "$BRIDGE_HOST" --list >"$fresh" 2>>"$LOG_DIR/bridge.log"; then
        log "bridge: could not list the Mac's plugins"
        rm -f "$fresh"
        return 1
    fi
    total="$(wc -l <"$fresh" | tr -d ' ')"

    signature="$WRAPPER_VERSION $(cksum <"$fresh")"
    [ -f "$MAKERS_FILE" ] && signature="$signature $(cksum <"$MAKERS_FILE")"
    [ -f "$DATA_DIR/.all-plugin-variants" ] && signature="$signature all-variants"
    if [ "$mode" = "auto" ] && [ -d "$VST_DIR" ] && [ "$(cat "$DATA_DIR/.bridge-signature" 2>/dev/null)" = "$signature" ]; then
        rm -f "$fresh"
        printf '%s\n' "$quick" >"$DATA_DIR/.bridge-quick"
        find "$VST_DIR" -name '*.dll' | wc -l | tr -d ' '
        return 0
    fi

    [ "$mode" = "rescan" ] && rm -rf "$cache"
    mkdir -p "$cache"

    # How many of the wanted plugins have not been looked at yet?
    while IFS=$'\t' read -r type subtype manufacturer name; do
        [ -n "$type" ] && [ -n "$subtype" ] && [ -n "$manufacturer" ] && [ -n "$name" ] || continue
        maker_selected "$(plugin_maker "$name")" || continue
        info_current "$cache/$type-$subtype-$manufacturer.txt" || wanted=$((wanted + 1))
    done <"$fresh"

    if [ "$wanted" -gt 0 ]; then
        progress_start "Looking at $wanted audio plugins on this Mac.

This happens once per plugin. With several hundred it can take a few minutes."
        progress_update 0 "$wanted"
        # Four at a time. Wait only for these jobs, not for the progress window.
        while IFS=$'\t' read -r type subtype manufacturer name; do
            [ -n "$type" ] && [ -n "$subtype" ] && [ -n "$manufacturer" ] && [ -n "$name" ] || continue
            maker_selected "$(plugin_maker "$name")" || continue
            info="$cache/$type-$subtype-$manufacturer.txt"
            info_current "$info" && continue
            describe_one "$type" "$subtype" "$manufacturer" "$name" "$info" &
            pids="$pids $!"
            n=$((n + 1))
            if [ "$n" -ge 4 ]; then
                # shellcheck disable=SC2086
                wait $pids
                pids=""
                looked=$((looked + n))
                n=0
                progress_update "$looked" "$wanted"
            fi
        done <"$fresh"
        # shellcheck disable=SC2086
        [ -n "$pids" ] && wait $pids
        progress_update "$wanted" "$wanted"
        progress_stop
    fi

    # Until the new set is complete, no record says it is current.
    rm -f "$DATA_DIR/.bridge-quick" "$DATA_DIR/.bridge-signature"
    rm -rf "$VST_DIR"
    mkdir -p "$VST_DIR"
    : >"$groups.new"
    while IFS=$'\t' read -r type subtype manufacturer name; do
        [ -n "$type" ] && [ -n "$subtype" ] && [ -n "$manufacturer" ] && [ -n "$name" ] || continue
        maker="$(plugin_maker "$name")"
        maker_selected "$maker" || continue
        info="$cache/$type-$subtype-$manufacturer.txt"
        [ -f "$info" ] && grep -q '^params=' "$info" || continue
        if ! usable_layout "$info"; then
            skipped=$((skipped + 1))
            continue
        fi

        base="$(plugin_file_name "$name")"
        target="$VST_DIR/$base"
        n=2
        while [ -e "$target.dll" ]; do
            target="$VST_DIR/$base ($n)"
            n=$((n + 1))
        done
        cp "$BRIDGE_DLL" "$target.dll"
        shown="$(plugin_display_name "$name" | LC_ALL=C tr -c '[:print:]' '_' | cut -c1-31)"
        {
            printf 'type=%s\nsubtype=%s\nmanufacturer=%s\n' "$type" "$subtype" "$manufacturer"
            printf 'name=%s\n' "$shown"
            cat "$info"
        } >"$target.aubridge"
        # Which maker each entry belongs to, under both names a host may show
        # it by, so the Mac menu bar can sort the list by maker.
        printf '%s\t%s\n' "$(basename "$target")" "$maker" >>"$groups.new"
        if [ "$shown" != "$(basename "$target")" ]; then
            printf '%s\t%s\n' "$shown" "$maker" >>"$groups.new"
        fi
        count=$((count + 1))
    done <"$fresh"

    mv "$groups.new" "$groups"
    STANDINS_CHANGED=1
    mv "$fresh" "$list"
    printf '%s\n' "$signature" >"$DATA_DIR/.bridge-signature"
    printf '%s\n' "$quick" >"$DATA_DIR/.bridge-quick"
    log "bridge: $count stand-in plugins in $VST_DIR (of $total effect plugins on this Mac; $skipped left out as mono or mono-to-stereo copies)"
    printf '%s\n' "$count"
}

# Tells Audition's VST scanner where the stand-ins are, once.
register_vst_folder() {
    local file="$DATA_DIR/vst-folder.reg" stamp="$DATA_DIR/.vst-folder-set"
    [ -f "$stamp" ] && return 0
    {
        printf 'REGEDIT4\r\n\r\n'
        printf '[HKEY_LOCAL_MACHINE\\Software\\WOW6432Node\\VST]\r\n'
        printf '"VSTPluginsPath"="C:\\\\Program Files (x86)\\\\Adobe\\\\Audition 1.5\\\\vstplugins"\r\n\r\n'
        printf '[HKEY_LOCAL_MACHINE\\Software\\VST]\r\n'
        printf '"VSTPluginsPath"="C:\\\\Program Files (x86)\\\\Adobe\\\\Audition 1.5\\\\vstplugins"\r\n\r\n'
    } >"$file"
    if run_wine regedit /S "$(to_z "$file")"; then
        : >"$stamp"
    fi
}

# Makes the stand-ins and starts the helper that hosts the real plugins.
start_bridge() {
    if ! bridge_available; then
        log "bridge: not part of this build, or Audition is not imported yet"
        return 0
    fi
    local began
    start_log bridge
    start_log bridge-audition
    began="$(date +%s)"
    generate_standins auto >/dev/null || progress_stop
    log "bridge: plugin list looked at in $(($(date +%s) - began)) s"
    register_vst_folder
    export AUBRIDGE_PORT="$BRIDGE_PORT"
    # What the stand-ins inside Audition did and how long it took, to read
    # beside what the helper did (bridge.log). Both carry the time of day.
    export AUBRIDGE_LOG="$(to_z "$LOG_DIR/bridge-audition.log")"
    # By default Audition's own effect dialog is hidden while a plugin's window
    # is up, because that window has its own Preview, Cancel and OK.
    if [ -f "$DATA_DIR/.keep-plugin-dialog" ]; then
        export AUBRIDGE_KEEP_DIALOG=1
    fi
    # The small "Applying ..." notice while an effect is worked into the sound.
    if [ -f "$DATA_DIR/.no-plugin-notice" ]; then
        export AUBRIDGE_NO_NOTICE=1
    fi
    keep_helper_running </dev/null >/dev/null 2>&1 &
    log "bridge: helper started on port $BRIDGE_PORT"
}

# Runs the plugin helper, and starts it again if it ends while the app is
# still open. A plugin can take the helper down with it, and the helper ends
# itself when a plugin holds it for good; either way the other plugins must
# not stay dead for the rest of the session. The helper ends by itself, with
# status 0, when the app's main process ($PPID) has gone.
#
# A plugin's window belongs to the helper. Named like the session (see
# name_session), the menu bar keeps saying AuditionM while such a window is in
# front, instead of the helper's file name.
keep_helper_running() {
    local app="$PPID" began status quick=0
    while :; do
        began="$(date +%s)"
        if [ -x "$SESSION_EXE" ]; then
            CFProcessPath="$SESSION_EXE" "$BRIDGE_HOST" --port "$BRIDGE_PORT" --exit-with "$app" >>"$LOG_DIR/bridge.log" 2>&1
        else
            "$BRIDGE_HOST" --port "$BRIDGE_PORT" --exit-with "$app" >>"$LOG_DIR/bridge.log" 2>&1
        fi
        status=$?
        [ "$status" = "0" ] && return 0
        kill -0 "$app" 2>/dev/null || return 0
        log "bridge: the plugin helper ended (status $status); starting it again"
        printf '%s the helper ended (status %s) and was started again\n' "$(date '+%H:%M:%S')" "$status" >>"$LOG_DIR/bridge.log"
        if [ $(($(date +%s) - began)) -lt 10 ]; then
            quick=$((quick + 1))
        else
            quick=0
        fi
        if [ "$quick" -ge 4 ]; then
            log "bridge: the plugin helper keeps ending at once; it is not started again"
            return 1
        fi
        sleep 1
    done
}

# ----------------------------------------------------------------------------
# Setup steps
# ----------------------------------------------------------------------------

ensure_rosetta() {
    [ "$(uname -m)" = "arm64" ] || return 0
    # A Wine build that already contains Apple silicon code needs nothing extra.
    if /usr/bin/file -b "$WINE" | grep -q 'arm64'; then
        return 0
    fi
    if /usr/bin/arch -x86_64 /usr/bin/true >/dev/null 2>&1; then
        return 0
    fi
    if [ "$NONINTERACTIVE" = "1" ]; then
        printf 'Rosetta is required but not installed.\n' >&2
        return 1
    fi
    local answer
    answer="$(ask "AuditionM needs Apple's Rosetta to run on this Mac.

Install Rosetta now? Installing it means accepting Apple's Rosetta licence terms." "Install Rosetta" "Quit")"
    [ "$answer" = "Install Rosetta" ] || return 1
    progress_start "Installing Rosetta from Apple..."
    /usr/sbin/softwareupdate --install-rosetta --agree-to-license >>"$LOG_DIR/setup.log" 2>&1
    progress_stop
    /usr/bin/arch -x86_64 /usr/bin/true >/dev/null 2>&1
}

init_prefix() {
    [ -f "$WINEPREFIX/system.reg" ] && return 0
    progress_start "Setting up AuditionM for first use.

This takes a minute or two and only happens once."
    mkdir -p "$DATA_DIR"
    # What was done to an earlier prefix has to be done to this one again.
    rm -f "$DATA_DIR/.vst-folder-set" "$DATA_DIR/.font-applied" "$DATA_DIR/.sharper-applied"
    run_wine wineboot --init
    run_with_timeout 300 "$WINESERVER" -w >/dev/null 2>&1
    progress_stop
    [ -f "$WINEPREFIX/system.reg" ]
}

# Prints the chosen path. Fails if the user backs out.
choose_package() {
    if [ "$NONINTERACTIVE" = "1" ]; then
        printf 'No copy of Audition 1.5 has been imported yet. Run with: --import <Audition15-Transfer.zip>\n' >&2
        return 1
    fi
    if ui_active; then
        # The setup window; it answers with the path once Start is pressed.
        local picked
        picked="$(ui_request setup)"
        [ -n "$picked" ] || return 1
        printf '%s\n' "$picked"
        return 0
    fi
    local answer
    answer="$(ask "Welcome to AuditionM.

To finish setting up, choose the Audition15-Transfer.zip that was made on your Windows PC. It holds your own copy of Audition 1.5 and your settings.

If your Mac already unzipped it, choose the folder instead." "Choose Zip..." "Choose Folder..." "Quit")"
    case "$answer" in
        "Choose Zip...")
            /usr/bin/osascript -e 'POSIX path of (choose file with prompt "Choose Audition15-Transfer.zip" of type {"zip", "public.zip-archive"})' 2>/dev/null
            ;;
        "Choose Folder...")
            /usr/bin/osascript -e 'POSIX path of (choose folder with prompt "Choose the unzipped Audition15-Transfer folder")' 2>/dev/null
            ;;
        *)
            return 1
            ;;
    esac
}

# check_package <zip or folder>
# A quick look at what was chosen, without unpacking it, so the setup window
# can say what is wrong straight away. import_package checks again for real.
# Returns: 0 ok, 2 cannot open, 3 not a transfer package, 4 not version 1.5, 6 an installer
check_package() {
    local src="${1%/}" entry listing manifest ext
    [ -e "$src" ] || return 2
    is_installer_source "$src" && return 6
    if [ -d "$src" ]; then
        if [ ! -f "$src/manifest.json" ]; then
            for entry in "$src"/*/; do
                if [ -f "${entry}manifest.json" ]; then
                    src="${entry%/}"
                    break
                fi
            done
        fi
        [ -f "$src/manifest.json" ] && [ -f "$src/app/Audition.exe" ] || return 3
        manifest="$(cat "$src/manifest.json" 2>/dev/null)" || return 2
    else
        ext="$(printf '%s' "${src##*.}" | tr 'A-Z' 'a-z')"
        listing="$(/usr/bin/unzip -Z1 "$src" 2>/dev/null)" || return 2
        entry="$(printf '%s\n' "$listing" | grep -E '^([^/]+/)?manifest\.json$' | head -n 1)"
        [ -n "$entry" ] || return 3
        printf '%s\n' "$listing" | grep -Fxq -- "${entry%manifest.json}app/Audition.exe" || return 3
        manifest="$(/usr/bin/unzip -p "$src" "$entry" 2>/dev/null)" || return 2
    fi
    printf '%s' "$manifest" | grep -Eq '"productVersion"[[:space:]]*:[[:space:]]*"1\.5' || return 4
    return 0
}

# import_package <zip or folder>
# Returns: 0 ok, 2 cannot unzip, 3 not a transfer package, 4 not version 1.5, 5 copy failed
import_package() {
    local src="${1%/}" work="" root="" entry name line target alias users dest_appdata reg

    if [ -d "$src" ]; then
        root="$src"
    else
        work="$(mktemp -d "${TMPDIR:-/tmp}/audition15-import.XXXXXX")" || return 2
        CLEANUP_DIR="$work"
        if ! /usr/bin/ditto -x -k "$src" "$work" >>"$LOG_DIR/setup.log" 2>&1; then
            rm -rf "$work"
            return 2
        fi
        root="$work"
    fi

    # Allow the files to sit one folder down.
    if [ ! -f "$root/manifest.json" ]; then
        for entry in "$root"/*/; do
            if [ -f "${entry}manifest.json" ]; then
                root="${entry%/}"
                break
            fi
        done
    fi
    if [ ! -f "$root/manifest.json" ] || [ ! -f "$root/app/Audition.exe" ]; then
        [ -n "$work" ] && rm -rf "$work"
        return 3
    fi
    if ! grep -Eq '"productVersion"[[:space:]]*:[[:space:]]*"1\.5' "$root/manifest.json"; then
        [ -n "$work" ] && rm -rf "$work"
        return 4
    fi

    # 1. The program folder. Until the end, the setup counts as not done.
    : >"$DATA_DIR/.setup-unfinished"
    mkdir -p "$INSTALL_DIR"
    if ! /usr/bin/ditto "$root/app" "$INSTALL_DIR" >>"$LOG_DIR/setup.log" 2>&1; then
        [ -n "$work" ] && rm -rf "$work"
        return 5
    fi

    # 2. The Visual C++ 2003 runtime it was built against.
    mkdir -p "$SYS32"
    : >"$DATA_DIR/native-dlls.txt"
    for entry in "$root"/runtime/*.dll; do
        [ -f "$entry" ] || continue
        name="$(basename "$entry")"
        rm -f "$SYS32/$name"
        cp "$entry" "$SYS32/$name"
        printf '%s\n' "${name%.*}" | tr 'A-Z' 'a-z' >>"$DATA_DIR/native-dlls.txt"
    done

    # 3. Settings files, in the place Audition looks for them.
    users="$(wine_user_dir)"
    if [ -n "$users" ] && [ -d "$root/appdata" ]; then
        dest_appdata="$users/AppData/Roaming/Adobe/Audition/1.5"
        mkdir -p "$dest_appdata"
        /usr/bin/ditto "$root/appdata" "$dest_appdata" >>"$LOG_DIR/setup.log" 2>&1
        # The saved settings remember that folder under the Windows user name.
        if [ -f "$root/appdata-path.txt" ]; then
            line="$(head -n 1 "$root/appdata-path.txt" | tr -d '\r')"
            if [ -n "$line" ] && alias="$(win_to_unix "$line")" && [ ! -e "$alias" ]; then
                mkdir -p "$(dirname "$alias")"
                ln -s "$dest_appdata" "$alias"
            fi
        fi
    fi

    # 4. Folders the saved settings expect (temp folders and the like).
    if [ -f "$root/dirs.txt" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            line="$(printf '%s' "$line" | tr -d '\r')"
            [ -n "$line" ] || continue
            if target="$(win_to_unix "$line")"; then
                mkdir -p "$target"
            fi
        done <"$root/dirs.txt"
    fi

    # 5. Registry settings (only the two Audition 1.5 files the packager writes).
    for reg in "$root/registry/hklm.reg" "$root/registry/hkcu.reg"; do
        [ -f "$reg" ] || continue
        run_wine regedit /S "$(to_z "$reg")" || log "warning: importing $(basename "$reg") failed"
    done

    cp "$root/manifest.json" "$DATA_DIR/imported-manifest.json"
    apply_mac_defaults
    run_with_timeout 120 "$WINESERVER" -w >/dev/null 2>&1
    [ -n "$work" ] && rm -rf "$work"
    CLEANUP_DIR=""
    rm -f "$DATA_DIR/.setup-unfinished"
    return 0
}

# Mac keyboard behaviour and the runtime files imported above.
apply_mac_defaults() {
    local file="$DATA_DIR/mac-defaults.reg" name
    {
        printf 'REGEDIT4\r\n\r\n'
        printf '[HKEY_CURRENT_USER\\Software\\Wine\\Mac Driver]\r\n'
        printf '"LeftOptionIsAlt"="Y"\r\n'
        printf '"RightOptionIsAlt"="Y"\r\n'
        printf '"LeftCommandIsCtrl"="Y"\r\n'
        printf '"RightCommandIsCtrl"="Y"\r\n\r\n'
        printf '[HKEY_CURRENT_USER\\Software\\Wine\\DllOverrides]\r\n'
        if [ -f "$DATA_DIR/native-dlls.txt" ]; then
            while IFS= read -r name; do
                [ -n "$name" ] && printf '"%s"="native,builtin"\r\n' "$name"
            done <"$DATA_DIR/native-dlls.txt"
        fi
        printf '\r\n'
    } >"$file"
    run_wine regedit /S "$(to_z "$file")" || log "warning: applying Mac defaults failed"
}

# ----------------------------------------------------------------------------
# Setting up from Adobe's own installer
# ----------------------------------------------------------------------------
#
# In place of a transfer package, the person can give the setup window what
# they have from Adobe: the installer itself (Setup.exe or an .msi), a folder
# copied from the disc, a disc image (.iso, .cdr, .dmg), or the disc in a
# drive. Adobe's installer then runs in this app's Windows environment and
# asks for the serial number itself, in its own window: this app never sees
# or keeps the serial number, and changes nothing about how Audition checks it.

# Is this something to install from, rather than a transfer package?
is_installer_source() {
    local src="${1%/}" ext
    if [ -d "$src" ]; then
        [ -f "$src/manifest.json" ] && return 1
        [ -n "$(find_setup "$src")" ]
        return $?
    fi
    ext="$(printf '%s' "${src##*.}" | tr 'A-Z' 'a-z')"
    case "$ext" in
        exe | msi | iso | cdr | dmg | img | toast) return 0 ;;
    esac
    return 1
}

# The installer to start inside a folder (a disc, or a copy of one): what the
# disc's autorun file names, else Setup.exe nearest the top, else an .msi.
find_setup() {
    local dir="${1%/}" target found
    if [ -f "$dir/autorun.inf" ] || [ -f "$dir/AUTORUN.INF" ] || [ -f "$dir/Autorun.inf" ]; then
        target="$(cat "$dir"/[Aa][Uu][Tt][Oo][Rr][Uu][Nn].[Ii][Nn][Ff] 2>/dev/null | tr -d '\r' |
            sed -n 's/^[[:space:]]*[Oo][Pp][Ee][Nn][[:space:]]*=[[:space:]]*//p' | head -n 1 |
            sed 's/^"//; s/\(\.[Ee][Xx][Ee]\).*$/\1/' | tr '\\' '/')"
        if [ -n "$target" ]; then
            found="$(find "$dir" -maxdepth 3 -ipath "$dir/$target" -type f 2>/dev/null | head -n 1)"
            case "$found" in
                *.[Ee][Xx][Ee]) printf '%s\n' "$found"; return 0 ;;
            esac
        fi
    fi
    found="$(find "$dir" -maxdepth 3 -type f -iname 'setup.exe' 2>/dev/null | awk '{ print length($0) "\t" $0 }' | sort -n | head -n 1 | cut -f2-)"
    if [ -z "$found" ]; then
        found="$(find "$dir" -maxdepth 3 -type f -iname '*.msi' 2>/dev/null | head -n 1)"
    fi
    [ -n "$found" ] && printf '%s\n' "$found"
}

# A free drive letter for the disc, from R on.
free_drive_letter() {
    local letter
    for letter in r s t u v w x; do
        if [ ! -e "$WINEPREFIX/dosdevices/$letter:" ]; then
            printf '%s' "$letter"
            return 0
        fi
    done
    return 1
}

# set_cd_drive LETTER [cdrom|-]: tells Windows what kind of drive a letter is.
set_cd_drive() {
    local file="$DATA_DIR/cd-drive.reg"
    {
        printf 'REGEDIT4\r\n\r\n[HKEY_LOCAL_MACHINE\\Software\\Wine\\Drives]\r\n'
        if [ "$2" = "cdrom" ]; then
            printf '"%s:"="cdrom"\r\n\r\n' "$1"
        else
            printf '"%s:"=-\r\n\r\n' "$1"
        fi
    } >"$file"
    run_wine regedit /S "$(to_z "$file")"
}

# install_from_source <installer, folder, disc or disc image>
# Returns: 0 ok, 1 no installer in it, 2 the installer ran but left no
# Audition.exe, 3 the disc image could not be opened
install_from_source() {
    local src="${1%/}" folder="" setup letter rel ext mount_dir found rc=0
    [ -e "$src" ] || return 1
    : >"$DATA_DIR/.setup-unfinished"
    if [ -d "$src" ]; then
        folder="$src"
    else
        ext="$(printf '%s' "${src##*.}" | tr 'A-Z' 'a-z')"
        case "$ext" in
            exe | msi)
                folder="$(dirname "$src")"
                setup="$src"
                ;;
            *)
                mount_dir="$(mktemp -d "${TMPDIR:-/tmp}/auditionm-disc.XXXXXX")" || return 3
                CLEANUP_DIR="$mount_dir"
                if ! run_with_timeout 120 /usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -noverify \
                    -mountpoint "$mount_dir/disc" "$src" >>"$LOG_DIR/setup.log" 2>&1; then
                    log "installer: the disc image could not be opened"
                    rm -rf "$mount_dir"
                    CLEANUP_DIR=""
                    return 3
                fi
                MOUNTED_IMAGE="$mount_dir/disc"
                folder="$mount_dir/disc"
                ;;
        esac
    fi
    [ -n "${setup:-}" ] || setup="$(find_setup "$folder")"
    if [ -z "$setup" ]; then
        log "installer: no Setup.exe or .msi found in what was chosen"
        cleanup_on_exit
        return 1
    fi

    # The disc (or its copy) as a CD drive of its own: installers of the time
    # look for their other files there, and some check for a CD.
    letter="$(free_drive_letter)" || letter=""
    if [ -n "$letter" ]; then
        mkdir -p "$WINEPREFIX/dosdevices"
        ln -s "$folder" "$WINEPREFIX/dosdevices/$letter:"
        set_cd_drive "$letter" cdrom
        # Windows learns the kinds of drives when it starts: let it stop first.
        run_with_timeout 30 "$WINESERVER" -w >/dev/null 2>&1
        rel="${setup#"$folder"/}"
        setup="$letter:\\$(printf '%s' "$rel" | tr '/' '\\')"
    else
        setup="$(to_z "$setup")"
    fi
    log "installer: starting Adobe's installer ($(printf '%s' "${setup##*.}" | tr 'A-Z' 'a-z'), from drive ${letter:-Z})"
    # Through the loader Audition is started with, so the Dock shows AuditionM, not Wine.
    (
        name_session
        cd "$WINEPREFIX/drive_c" || exit 1
        case "$setup" in
            *.[Mm][Ss][Ii]) "$WINE_MAIN" msiexec /i "$setup" >>"$LOG_DIR/setup.log" 2>&1 ;;
            *) "$WINE_MAIN" "$setup" >>"$LOG_DIR/setup.log" 2>&1 ;;
        esac
    )
    # An installer often hands over to helpers of its own and returns early;
    # wait for those too, for as long as a person may take over it.
    run_with_timeout 7200 "$WINESERVER" -w >/dev/null 2>&1

    if [ -n "$letter" ]; then
        set_cd_drive "$letter" -
        rm -f "$WINEPREFIX/dosdevices/$letter:"
    fi
    cleanup_on_exit

    if [ ! -f "$INSTALL_DIR/Audition.exe" ]; then
        # Installed somewhere else on the C: drive: make the usual place lead there.
        found="$(find "$WINEPREFIX/drive_c" -iname 'Audition.exe' -not -path '*/windows/*' 2>/dev/null | head -n 1)"
        if [ -z "$found" ]; then
            log "installer: finished, but no Audition.exe was installed"
            return 2
        fi
        mkdir -p "$(dirname "$INSTALL_DIR")"
        [ -e "$INSTALL_DIR" ] || ln -s "$(dirname "$found")" "$INSTALL_DIR"
    fi
    log "installer: finished; Audition.exe is in place"
    apply_mac_defaults
    rm -f "$DATA_DIR/.setup-unfinished"
    return $rc
}

maintenance_menu() {
    local choice
    # The same ten entries in both places.
    if ui_active; then
        choice="$(ui_request maintenance "Start Audition" "Save a problem report to the Desktop" \
            "Turn detailed audio logging on or off" "Switch between the modern and the classic font" \
            "Show or hide the Audition effect dialog beside plugin windows" \
            "Choose which plugin makers appear in Audition" "Rebuild the list of Mac plugins" \
            "Import a transfer package again" "Start over with a fresh setup (keeps a backup)" "Show log files")"
    else
        choice="$(/usr/bin/osascript \
        -e 'on run argv' \
        -e 'activate' \
        -e 'set r to choose from list {"Start Audition", "Save a problem report to the Desktop", "Turn detailed audio logging on or off", "Switch between the modern and the classic font", "Show or hide the Audition effect dialog beside plugin windows", "Choose which plugin makers appear in Audition", "Rebuild the list of Mac plugins", "Import a transfer package again", "Start over with a fresh setup (keeps a backup)", "Show log files"} with title (item 1 of argv) with prompt "Maintenance" default items {"Start Audition"}' \
        -e 'if r is false then return "cancel"' \
        -e 'return item 1 of r' \
        -e 'end run' \
        "$APP_NAME" 2>/dev/null)"
    fi
    case "$choice" in
        "Start Audition") ;;
        "Save a problem report"*)
            collect_report >/dev/null
            exit 0
            ;;
        "Turn detailed audio logging"*)
            if [ -f "$DATA_DIR/.detailed-logging" ]; then
                rm -f "$DATA_DIR/.detailed-logging"
                alert "Detailed audio logging is now OFF."
            else
                : >"$DATA_DIR/.detailed-logging"
                alert "Detailed audio logging is now ON. Open Audition again, repeat the problem, then save a problem report."
            fi
            exit 0
            ;;
        "Switch between the modern"*)
            if [ "$(cat "$DATA_DIR/.font-choice" 2>/dev/null)" = "classic" ]; then
                printf 'modern\n' >"$DATA_DIR/.font-choice"
                alert "The modern font is now ON. Open Audition again to see it."
            else
                printf 'classic\n' >"$DATA_DIR/.font-choice"
                alert "The classic font is back. Open Audition again to see it."
            fi
            exit 0
            ;;
        "Show or hide the Audition effect dialog"*)
            if [ -f "$DATA_DIR/.keep-plugin-dialog" ]; then
                rm -f "$DATA_DIR/.keep-plugin-dialog"
                alert "Audition's effect dialog will be hidden while a plugin's own window is open. Open Audition again for this to apply."
            else
                : >"$DATA_DIR/.keep-plugin-dialog"
                alert "Audition's effect dialog will stay visible beside plugin windows. Open Audition again for this to apply."
            fi
            exit 0
            ;;
        "Choose which plugin makers"*)
            if bridge_available && run_with_timeout 120 "$BRIDGE_HOST" --list >"$DATA_DIR/au-list.pick" 2>>"$LOG_DIR/bridge.log"; then
                if choose_makers "$DATA_DIR/au-list.pick"; then
                    choice="$(generate_standins relist)"
                    progress_stop
                    alert "Audition will now show ${choice:-0} Mac plugins. In Audition, choose Effects > Refresh Effects List."
                fi
                rm -f "$DATA_DIR/au-list.pick"
            else
                alert "The plugin bridge is not available yet. Import your copy of Audition first."
            fi
            exit 0
            ;;
        "Rebuild the list of Mac plugins")
            if bridge_available; then
                choice="$(generate_standins rescan)"
                alert "Found ${choice:-0} Mac plugins. In Audition, choose Effects > Refresh Effects List to see them."
            else
                alert "The plugin bridge is not available yet. Import your copy of Audition first."
            fi
            exit 0
            ;;
        "Import a transfer package again") FORCE_IMPORT=1 ;;
        "Start over"*)
            "$WINESERVER" -k >/dev/null 2>&1
            if [ -d "$WINEPREFIX" ]; then
                mv "$WINEPREFIX" "$DATA_DIR/prefix.backup-$(date +%Y%m%d-%H%M%S)"
                # The newest two are kept; each holds a whole copy of Audition.
                ls -d "$DATA_DIR"/prefix.backup-* 2>/dev/null | sort -r | tail -n +3 | while IFS= read -r old; do
                    rm -rf "$old"
                done
                rm -f "$DATA_DIR/.vst-folder-set" "$DATA_DIR/.font-applied" "$DATA_DIR/.sharper-applied"
            fi
            ;;
        "Show log files")
            /usr/bin/open "$LOG_DIR"
            exit 0
            ;;
        *) exit 0 ;;
    esac
}

# Gets the in-app shim ready for the program about to start. Fails when this
# build has no shim or it has been switched off, and the program then starts
# the plain way, with its menus in its window.
prepare_shim() {
    [ -f "$SHIM_DLL" ] && [ -f "$SHIM_SO" ] && [ -f "$SHIM_START" ] || return 1
    [ -f "$DATA_DIR/.no-shim" ] && return 1
    [ -d "$WINEPREFIX/drive_c/windows" ] || return 1
    # Windows programs load libraries from the system folder. Wine sees its
    # marker in this copy and loads the one beside its own libraries, Mac half
    # included.
    mkdir -p "$SYS32"
    if ! cmp -s "$SHIM_DLL" "$SYS32/auditionm.dll"; then
        cp "$SHIM_DLL" "$SYS32/auditionm.dll" || return 1
    fi
    start_log shim
    export AUDITIONM_SHIM_LOG="$(to_z "$LOG_DIR/shim.log")"
    # What the shim read from the program's menu bar, for problem reports.
    export AUDITIONM_MENU_DUMP="$(to_z "$LOG_DIR/menu.log")"
    export AUDITIONM_VERSION="$WRAPPER_VERSION"
    # The app's own icon in the Dock, in place of the one inside the Windows program.
    if [ ! -f "$DATA_DIR/.program-icon" ]; then
        export AUDITIONM_OWN_ICON=1
    fi
    # Which maker each Mac plugin belongs to, for sorting the plugin list by maker.
    if [ -s "$DATA_DIR/plugin-groups.txt" ] && [ ! -f "$DATA_DIR/.flat-plugin-list" ]; then
        export AUDITIONM_PLUGIN_GROUPS="$DATA_DIR/plugin-groups.txt"
    fi
    if [ -f "$DATA_DIR/.keep-window-menu" ]; then
        export AUDITIONM_KEEP_WINDOW_MENU=1
    fi
    if [ -f "$DATA_DIR/.no-title-tint" ]; then
        export AUDITIONM_NO_TITLE_TINT=1
    fi
    # The stand-ins changed: have the shim choose Refresh Effects List once Audition is up.
    if [ "$STANDINS_CHANGED" = "1" ]; then
        export AUDITIONM_REFRESH_EFFECTS=1
    fi
    # Open and Insert with the Windows file window instead of the Mac's.
    if [ -f "$DATA_DIR/.classic-open-window" ]; then
        export AUDITIONM_CLASSIC_OPEN=1
    fi
    # Right-click menus drawn the Windows way instead of as Mac menus.
    if [ -f "$DATA_DIR/.classic-popup-menus" ]; then
        export AUDITIONM_CLASSIC_POPUPS=1
    fi
    # A font chosen by name under Options > Font, and Bold. Wine's settings
    # (set_font) only reach names that are no fonts of their own; the fonts a
    # 2004 dialog asks for are, so the shim asks for the chosen font in the
    # program's place. "modern" and "classic" are the two states from before
    # there was a choice of fonts, and stay as they were.
    case "$(head -n 1 "$DATA_DIR/.font-choice" 2>/dev/null)" in
        modern | classic | '') ;;
        *) export AUDITIONM_FONT_FACE="$(head -n 1 "$DATA_DIR/.font-choice")" ;;
    esac
    if [ -f "$DATA_DIR/.font-bold" ]; then
        export AUDITIONM_FONT_BOLD=1
    fi
    # With Sharper Text, Windows positions are in the screen's pixels.
    export AUDITIONM_PIXELS_PER_POINT="$SHARPER_SCALE"
    # Files opened from Finder while Audition runs arrive as requests in this
    # folder. One made in the last two minutes may be for this start (a sound
    # double-clicked while the splash was up); older ones were meant for an
    # earlier run. The shim keeps to the same two minutes.
    mkdir -p "$OPEN_REQUESTS"
    find "$OPEN_REQUESTS" -type f -mmin +2 -delete 2>/dev/null
    export AUDITIONM_OPEN_REQUESTS="$(to_z "$OPEN_REQUESTS")"
    # For the app's own entries in the AuditionM menu (Options, Show Log Files).
    export AUDITIONM_DATA_DIR="$DATA_DIR"
    export AUDITIONM_LOG_DIR="$LOG_DIR"
    return 0
}

# Has the running Audition look at its plugin folders again (its own Effects >
# Refresh Effects List), through the same folder files from Finder go through.
request_refresh() {
    local request
    mkdir -p "$OPEN_REQUESTS" || return 1
    request="$OPEN_REQUESTS/$$-$(date +%s)-$RANDOM"
    printf '!refresh-effects\n' >"$request.tmp" && mv "$request.tmp" "$request.txt"
}

# "Plugins..." in the AuditionM menu, while Audition runs: choose which makers'
# plugins are listed, rebuild the stand-ins, and have Audition take the new
# list at once.
manage_plugins() {
    local count
    if ! bridge_available; then
        alert "Mac plugins are not set up yet. Open AuditionM once with your copy of Audition first."
        return 1
    fi
    if ! run_with_timeout 120 "$BRIDGE_HOST" --list >"$DATA_DIR/au-list.pick" 2>>"$LOG_DIR/bridge.log"; then
        alert "The Mac's plugins could not be listed."
        return 1
    fi
    if choose_makers "$DATA_DIR/au-list.pick"; then
        count="$(generate_standins relist)"
        progress_stop
        request_refresh
        log "bridge: plugin makers changed from the menu; $count plugins listed now"
    fi
    rm -f "$DATA_DIR/au-list.pick"
}

# Leaves a request for the running Audition to open these files. One Windows
# path per line; written under another name first, so the shim never reads
# half a request.
request_open() {
    local file request
    mkdir -p "$OPEN_REQUESTS" || return 1
    request="$OPEN_REQUESTS/$$-$(date +%s)-$RANDOM"
    : >"$request.tmp" || return 1
    for file in "$@"; do
        [ -f "$file" ] || continue
        case "$file" in
            /*) ;;
            *) file="$PWD/$file" ;;
        esac
        printf '%s\n' "$(to_z "$file")" >>"$request.tmp"
    done
    if [ -s "$request.tmp" ]; then
        mv "$request.tmp" "$request.txt"
    else
        rm -f "$request.tmp"
        return 1
    fi
}

launch() {
    local arg
    local args=()
    for arg in "$@"; do
        case "$arg" in
            -psn_*) continue ;;
        esac
        if [ -e "$arg" ]; then
            case "$arg" in
                /*) ;;
                *) arg="$PWD/$arg" ;;
            esac
            args+=("$(to_z "$arg")")
        else
            args+=("$arg")
        fi
    done
    cd "$INSTALL_DIR" || fatal "The Audition 1.5 program folder is missing."
    rotate_logs
    log "starting Audition.exe (wrapper $WRAPPER_VERSION, WINEDEBUG=$WINEDEBUG)"
    # Wine takes over this process. The app's native stub stays alive as its
    # parent, which is what makes macOS ask for the microphone as this app.
    name_session
    apply_sharper_text
    if prepare_shim; then
        log "in-app shim: on"
        exec "$WINE_MAIN" "$SHIM_START" "$INSTALL_WIN\\Audition.exe" "${args[@]}" >"$LOG_DIR/wine.log" 2>&1
    fi
    log "in-app shim: off"
    exec "$WINE_MAIN" "$INSTALL_WIN\\Audition.exe" "${args[@]}" >"$LOG_DIR/wine.log" 2>&1
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------

# Lets a test load the functions above without starting anything.
if [ "${AUDITIONM_SOURCE_ONLY:-}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

mkdir -p "$LOG_DIR" "$DATA_DIR"
trim_log launcher.log
trim_log setup.log
trap cleanup_on_exit EXIT
trap 'exit 143' TERM HUP INT

IMPORT_SRC=""
NO_LAUNCH=0
PASS_ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --version)
            printf '%s wrapper %s\n' "$APP_NAME" "$WRAPPER_VERSION"
            exit 0
            ;;
        --import)
            IMPORT_SRC="${2:-}"
            FORCE_IMPORT=1
            shift
            ;;
        --no-launch) NO_LAUNCH=1 ;;
        --install)
            # Experimental: set up from the user's own Audition 1.5 installer.
            INSTALLER_SRC="${2:-}"
            shift
            ;;
        --after-exit)
            after_exit "${2:-0}"
            exit 0
            ;;
        --report)
            collect_report
            exit $?
            ;;
        --check-package)
            # Used by the setup window: is this a usable transfer package?
            check_package "${2:-}"
            exit $?
            ;;
        --font)
            # --font modern | --font classic | --font "Any Font Name"
            if [ -z "${2:-}" ]; then
                printf 'usage: --font modern | classic | "Font Name"\n' >&2
                exit 1
            fi
            printf '%s\n' "$2" >"$DATA_DIR/.font-choice"
            rm -f "$DATA_DIR/.font-applied"
            apply_font_choice
            printf 'Font set to: %s. Open Audition again to see it.\n' "$(font_family "$2")"
            exit 0
            ;;
        --bridge-setup)
            # Make the stand-in plugins if needed and print how many there are.
            bridge_available || {
                printf 'The plugin bridge is not available (no bridge in this build, or Audition is not imported).\n' >&2
                exit 1
            }
            generate_standins auto
            exit $?
            ;;
        --wine)
            # Run any Wine command in this app's environment, e.g. --wine winecfg
            shift
            ensure_rosetta || exit 1
            exec "$WINE" "$@"
            ;;
        --wine-main)
            # The same, through the loader copy that Audition itself is started with.
            shift
            ensure_rosetta || exit 1
            name_session
            exec "$WINE_MAIN" "$@"
            ;;
        --shim-run)
            # Start any Windows program the way Audition is started, in-app shim
            # included. The tests use it with a stand-in program.
            shift
            ensure_rosetta || exit 1
            mkdir -p "$LOG_DIR"
            apply_sharper_text
            prepare_shim || {
                printf 'The in-app shim is not part of this build, or the Windows environment is not set up yet.\n' >&2
                exit 1
            }
            name_session
            exec "$WINE_MAIN" "$SHIM_START" "$@"
            ;;
        --plugins)
            # "Plugins..." in the AuditionM menu, chosen while Audition runs.
            manage_plugins
            exit $?
            ;;
        --open)
            # Hand files to the Audition that is already running, as the app
            # does for a sound or session opened from Finder meanwhile.
            shift
            if request_open "$@"; then
                exit 0
            fi
            printf 'usage: --open FILE...  (while Audition is running)\n' >&2
            exit 1
            ;;
        *) PASS_ARGS+=("$1") ;;
    esac
    shift
done

log "launcher start (wrapper $WRAPPER_VERSION, macOS $(/usr/bin/sw_vers -productVersion 2>/dev/null), $(uname -m))"

[ -x "$WINE" ] || fatal "Part of this app is missing. Please download the app again."
ensure_rosetta || fatal "AuditionM cannot start without Rosetta."

if option_key_held; then
    maintenance_menu
fi

# --install: the same as giving the setup window Adobe's installer or disc.
if [ -n "${INSTALLER_SRC:-}" ]; then
    IMPORT_SRC="$INSTALLER_SRC"
    FORCE_IMPORT=1
fi

SETUP_SHOWN=0
if ui_active; then
    # Native windows. With Audition already in place the splash goes up at
    # once. Otherwise the setup window asks for the package first, then shows
    # each step; a package that turns out to be wrong brings its form back.
    if [ "$FORCE_IMPORT" != "1" ] && audition_ready; then
        ui_send splash
    fi
    while [ "$FORCE_IMPORT" = "1" ] || ! audition_ready; do
        if [ -z "$IMPORT_SRC" ]; then
            IMPORT_SRC="$(choose_package)" || exit 0
        fi
        SETUP_SHOWN=1
        if [ ! -e "$IMPORT_SRC" ]; then
            ui_send setup-error "That file is not there any more. Choose it again."
            IMPORT_SRC=""
            continue
        fi
        ui_send phase prepare
        init_prefix || fatal "First-time setup did not finish."
        if is_installer_source "$IMPORT_SRC"; then
            ui_send phase installer
            install_from_source "$IMPORT_SRC"
            result=$?
            IMPORT_SRC=""
            case "$result" in
                0) log "setup from Adobe's installer finished"; FORCE_IMPORT=0 ;;
                1) ui_send setup-error "No installer was found in that. Choose Adobe's Setup.exe, the disc, a copy of the disc, or a disc image." ;;
                3) ui_send setup-error "That disc image could not be opened. Make a new copy of the disc, then try again." ;;
                *) ui_send setup-error "Adobe's installer closed before Audition 1.5 was installed. Try again, and go through every step of the installer, including your serial number." ;;
            esac
            continue
        fi
        ui_send phase install
        import_package "$IMPORT_SRC"
        result=$?
        IMPORT_SRC=""
        case "$result" in
            0)
                log "import finished"
                FORCE_IMPORT=0
                ;;
            2) ui_send setup-error "That zip file could not be opened. Copy it from your PC again." ;;
            3) ui_send setup-error "That is not an Audition 1.5 transfer package. Make one on your Windows PC with tools/package-install.ps1." ;;
            4) ui_send setup-error "That package is not Audition 1.5. AuditionM only runs version 1.5." ;;
            *) ui_send setup-error "Copying your Audition 1.5 files did not finish. Check that this Mac has free space, then try again." ;;
        esac
    done
    init_prefix || fatal "First-time setup did not finish."
    # The copy is in place; what is left of the setup is the plugin step.
    if [ "$SETUP_SHOWN" = "1" ]; then
        ui_send phase plugins
    fi
else
    init_prefix || fatal "First-time setup did not finish."

    if [ "$FORCE_IMPORT" = "1" ] || ! audition_ready; then
        if [ -z "$IMPORT_SRC" ]; then
            IMPORT_SRC="$(choose_package)" || exit 0
        fi
        [ -e "$IMPORT_SRC" ] || fatal "Cannot find: $IMPORT_SRC"
    fi
    if [ -n "$IMPORT_SRC" ] && is_installer_source "$IMPORT_SRC"; then
        install_from_source "$IMPORT_SRC"
        case "$?" in
            0) log "setup from Adobe's installer finished" ;;
            1) fatal "No installer was found in: $IMPORT_SRC" ;;
            3) fatal "That disc image could not be opened." ;;
            *) fatal "Adobe's installer closed before Audition 1.5 was installed. The log is setup.log." ;;
        esac
        IMPORT_SRC=""
        FORCE_IMPORT=0
    fi
    if [ "$FORCE_IMPORT" = "1" ] || ! audition_ready; then
        progress_start "Importing your copy of Audition 1.5..."
        import_package "$IMPORT_SRC"
        result=$?
        progress_stop
        case "$result" in
            0) log "import finished" ;;
            2) fatal "That zip file could not be opened." ;;
            3) fatal "That is not an Audition 1.5 transfer package. Make it on your Windows PC with tools/package-install.ps1." ;;
            4) fatal "That package is not Audition 1.5. This app only runs version 1.5." ;;
            *) fatal "Copying your Audition 1.5 files did not finish." ;;
        esac
    fi
fi

[ "$NO_LAUNCH" = "1" ] && exit 0

# macOS is asked for the microphone by the app's native part: on request when
# it draws the windows, otherwise before it started this script.
if ui_active; then
    MIC_REPLY="$(ui_request mic)"
    MIC_STATUS="${MIC_REPLY%% *}"
    INPUT_DEVICE="${MIC_REPLY#* }"
    [ -n "$MIC_STATUS" ] || MIC_STATUS="not checked"
else
    MIC_STATUS="${AUDITION15_MIC_STATUS:-not checked}"
    INPUT_DEVICE="${AUDITION15_INPUT_DEVICE:-}"
fi
printf '%s\n' "$MIC_STATUS" >"$DATA_DIR/.mic-status"
log "microphone permission: $MIC_STATUS"
case "$MIC_STATUS" in
    denied | restricted)
        if [ ! -f "$DATA_DIR/.mic-notice" ]; then
            alert "macOS is not letting AuditionM use audio inputs, so recording will not work. Playback is not affected.

To allow it, open System Settings > Privacy & Security > Microphone and switch on AuditionM (or Terminal, if you started it from Terminal). Then open Audition again."
            : >"$DATA_DIR/.mic-notice"
        fi
        ;;
    authorized) rm -f "$DATA_DIR/.mic-notice" ;;
esac

# Audition 1.5 assumes an input device exists and shuts itself down when it is
# asked to record without one. Say so before it happens.
log "audio input device: ${INPUT_DEVICE:-not checked}"
if [ "$INPUT_DEVICE" = "none" ]; then
    alert "This Mac has no audio input right now: no interface or microphone is connected.

Playback and editing will work. Recording will not. Audition 1.5 shuts itself down if you record with no input.

To record, connect and switch on your interface, then open Audition again."
fi

apply_font_choice
start_bridge

if ui_active; then
    ui_send launching
fi
launch "${PASS_ARGS[@]}"
