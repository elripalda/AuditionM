#!/bin/bash
# Checks the in-app shim on a real Mac, with a small stand-in program in place
# of Audition (shim/test/menuapp.c): the program's menus appear in the Mac
# menu bar, choosing an item reaches the program, item states follow the
# program, its own keyboard shortcut still works, the menu strip is gone from
# its window and the title bar takes the window's colour.
#
# It drives the menu bar the way a person's assistive software would, through
# System Events. Screenshots go to build/shim-shots for a human to look at.
set -euo pipefail

APP="${1:?usage: ci-shim-test.sh path/to/the built .app}"
LAUNCH="$APP/Contents/MacOS/Audition15"
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SHOTS="${SHIM_SHOTS_DIR:-$ROOT/build/shim-shots}"
T="$(mktemp -d)"
mkdir -p "$SHOTS"

export AUDITION15_NONINTERACTIVE=1
export AUDITION15_DATA_DIR="$T/data"
export AUDITION15_LOG_DIR="$T/logs"
export WINEDEBUG=-all
PREFIX="$T/data/prefix"
WINESERVER="$APP/Contents/Resources/wine/bin/wineserver"

# /private/var/x -> Z:\private\var\x  (Wine maps Z: to the Mac's root folder)
to_z() {
    printf 'Z:%s' "$(printf '%s' "$1" | tr '/' '\\')"
}

show_logs() {
    echo "==> FAILED. What the pieces wrote:"
    for f in "$T/app.log" "$T/run.log" "$T/logs/shim.log" "$T/logs/menu.log" "$T/logs/launcher.log"; do
        [ -f "$f" ] || continue
        echo "--- ${f#"$T"/}"
        grep -v '^INITPOPUP' "$f" | tail -n 70 | cut -c1-220 || true
    done
    [ -d "$T/autosave folder" ] && ls -la "$T/autosave folder" | sed 's/^/    /'
    true
    screencapture -x "$SHOTS/failure.png" 2>/dev/null || true
    WINEPREFIX="$PREFIX" "$WINESERVER" -k >/dev/null 2>&1 || true
}
trap show_logs ERR

# wait_for PATTERN FILE [SECONDS]
wait_for() {
    local tries=$((${3:-30} * 2))
    while ! grep -q -- "$1" "$2" 2>/dev/null; do
        tries=$((tries - 1))
        [ "$tries" -gt 0 ] || return 1
        sleep 0.5
    done
}

# Runs one System Events instruction against the stand-in program's process.
PROC='(first process whose name is "AuditionM" and background only is false)'
ui() {
    local out status=0
    out="$(perl -e 'alarm 45; exec @ARGV' osascript -e "tell application \"System Events\" to tell $PROC to $1" 2>&1)" || status=$?
    if [ "$status" != 0 ]; then
        echo "    System Events answered ($status): $out" >&2
    fi
    printf '%s\n' "$out"
    return "$status"
}

# The same for several lines of AppleScript, which may loop.
ui_script() {
    perl -e 'alarm 240; exec @ARGV' osascript - <<EOF 2>&1
tell application "System Events" to tell $PROC
$1
end tell
EOF
}

echo "==> Rosetta"
if ! arch -x86_64 /usr/bin/true 2>/dev/null; then
    softwareupdate --install-rosetta --agree-to-license
fi

echo "==> Stand-in program, with an icon of its own as Audition has"
python3 - "$T/standin.ico" <<'EOF'
import struct, sys
size = 32
pixels = b"".join(struct.pack("<BBBB", 0x20, 0x80, 0xf0, 0xff) for _ in range(size * size))  # orange, opaque
mask = b"\x00" * (size * size // 8)
header = struct.pack("<IiiHHIIiiII", 40, size, size * 2, 1, 32, 0, len(pixels) + len(mask), 0, 0, 0, 0)
image = header + pixels + mask
with open(sys.argv[1], "wb") as out:
    out.write(struct.pack("<HHH", 0, 1, 1))
    out.write(struct.pack("<BBBBHHII", size, size, 0, 0, 1, 32, len(image), 6 + 16))
    out.write(image)
EOF
printf '1 ICON "standin.ico"\n' >"$T/standin.rc"
(cd "$T" && i686-w64-mingw32-windres standin.rc -O coff -o standin-res.o)
i686-w64-mingw32-gcc -O2 -Wall -Wextra -mwindows -static-libgcc \
    -o "$T/menuapp.exe" "$ROOT/shim/test/menuapp.c" "$T/standin-res.o" -luser32 -lgdi32 -lcomdlg32 -lshell32 -lwinmm

echo "==> Windows environment"
"$LAUNCH" --no-launch
test -f "$PREFIX/system.reg"
# As on a real setup: the Command key sends Ctrl to the program.
"$LAUNCH" --wine reg add 'HKCU\Software\Wine\Mac Driver' /v LeftCommandIsCtrl /d Y /f >/dev/null
"$LAUNCH" --wine reg add 'HKCU\Software\Wine\Mac Driver' /v RightCommandIsCtrl /d Y /f >/dev/null
WINEPREFIX="$PREFIX" "$WINESERVER" -w >/dev/null 2>&1 || true

echo "==> Keep the app in the Dock, as its user will (for the pictures)"
# So the screenshots show what the Dock does with a kept app while it runs:
# one tile, or the kept one and a second for the running program.
APP_FULL="$(cd "$APP" && pwd -P)"
if defaults write com.apple.dock persistent-apps -array-add \
    "<dict><key>tile-data</key><dict><key>file-data</key><dict><key>_CFURLString</key><string>$APP_FULL</string><key>_CFURLStringType</key><integer>0</integer></dict></dict></dict>" 2>/dev/null; then
    killall Dock 2>/dev/null || true
    sleep 4
fi

echo "==> Start the stand-in program with the shim"
: >"$T/app.log"
MENUAPP_LOG="$(to_z "$T/app.log")" MENUAPP_SECONDS=150 MENUAPP_PLUGINS=1200 MENUAPP_RECENT_FILES=1 \
    "$LAUNCH" --shim-run "$(to_z "$T/menuapp.exe")" >"$T/run.log" 2>&1 &
RUN_PID=$!
wait_for '^START' "$T/app.log" 60
wait_for '^LAYOUT' "$T/app.log" 30
grep -h 'auditionm-s' "$T/run.log" "$T/logs/shim.log" 2>/dev/null | sort -u | cut -c1-200 | sed 's/^/    /' || true

echo "==> The shim is inside the program and reached its Mac half"
grep -q 'shim loaded' "$T/run.log"
grep -q 'Mac half version 1' "$T/logs/shim.log"
grep -q 'main window .* attached' "$T/logs/shim.log"

echo "==> The window no longer keeps room for a menu strip"
LAYOUT="$(grep '^LAYOUT' "$T/app.log" | tail -n 1 | tr -d '\r')"
echo "    $LAYOUT"
CONTENT_TOP="$(sed -n 's/.*content_top=\([0-9-]*\).*/\1/p' <<<"$LAYOUT")"
WITHOUT_MENU="$(sed -n 's/.*without_menu=\([0-9-]*\).*/\1/p' <<<"$LAYOUT")"
[ -n "$CONTENT_TOP" ] && [ "$CONTENT_TOP" = "$WITHOUT_MENU" ]
grep -q 'has_menu=1' <<<"$LAYOUT"

echo "==> The program's menus are in the Mac menu bar"
ui 'set frontmost to true' >/dev/null || true
sleep 2
BAR="$(ui 'get name of every menu bar item of menu bar 1')"
echo "    $BAR"
for name in File Edit Effects Options Window Help; do
    grep -q "$name" <<<"$BAR"
done
screencapture -x "$SHOTS/1-menu-bar.png" || true

echo "==> The Dock shows the app's icon, not the program's own"
grep -h 'Dock icon:' "$T/run.log" "$T/logs/shim.log" 2>/dev/null | sort -u | cut -c1-200 | sed 's/^/    /'
grep -qE 'Dock icon: the program.s own icon was (taken away|showing and was replaced)' "$T/run.log" "$T/logs/shim.log"
# The picture: one AuditionM speaker, and no orange square, in the Dock.
screencapture -x "$SHOTS/1b-dock-icon.png" || true

echo "==> One Window menu: the program's, with the Mac's Minimize and Zoom added"
[ "$(grep -o 'Window' <<<"$BAR" | wc -l | tr -d ' ')" = "1" ]
WINDOW_MENU="$(ui 'get name of every menu item of menu "Window" of menu bar item "Window" of menu bar 1')"
echo "    Window menu: $WINDOW_MENU"
grep -q 'Organizer Window' <<<"$WINDOW_MENU"
grep -q 'Minimize' <<<"$WINDOW_MENU"

echo "==> Mac habits: no second Exit in the first menu, Settings in the application menu"
FIRST_MENU="$(ui 'get name of every menu item of menu "File" of menu bar item "File" of menu bar 1')"
echo "    File menu: $FIRST_MENU"
grep -q 'Recent Files' <<<"$FIRST_MENU"
if grep -q 'Exit' <<<"$FIRST_MENU"; then
    echo "error: the program's Exit is still shown beside the application menu's Quit"
    exit 1
fi
ui 'click menu item "Settings…" of menu 1 of menu bar item 2 of menu bar 1' >/dev/null
wait_for 'COMMAND id=401 source=0' "$T/app.log" 15
echo "    Settings in the application menu sent the program its own Settings command"

echo "==> The Dock menu offers the program's recent files, and never logs their names"
wait_for 'Dock menu: 3 recent files' "$T/run.log" 20
grep 'Dock menu:' "$T/run.log" | sort -u | cut -c1-160 | sed 's/^/    /'
if grep -qE 'take one|Takes|mix two' "$T/logs/menu.log" "$T/logs/shim.log" "$T/run.log"; then
    echo "error: a recent file's name or folder reached a log"
    exit 1
fi
grep -q 'numbered entry, not logged' "$T/logs/menu.log"
# A right click on the running program's tile, as a person would (for information: the
# Dock's own interface is not always reachable this way).
DOCK_SAID="$(perl -e 'alarm 40; exec @ARGV' osascript -e 'tell application "System Events" to tell process "Dock"
    set found to "no tile with the recent files"
    repeat with tile in (every UI element of list 1 whose name is "AuditionM")
        try
            perform action "AXShowMenu" of tile
            delay 1
            if exists menu item "take one.wav" of menu 1 of tile then
                set found to name of every menu item of menu 1 of tile
                do shell script "screencapture -x " & quoted form of "'"$SHOTS/10-dock-menu.png"'"
                click menu item "take one.wav" of menu 1 of tile
                exit repeat
            end if
            key code 53
        end try
    end repeat
    return found
end tell' 2>&1)" || true
echo "    Dock menu, right-clicked: $(printf '%s' "$DOCK_SAID" | cut -c1-200)"
if wait_for 'COMMAND id=251 source=0' "$T/app.log" 10; then
    echo "    choosing take one.wav in the Dock menu sent the program that item's own command"
else
    echo "    (the Dock menu could not be driven from here; the log line above is the check)"
fi

echo "==> The app's own Options in the AuditionM menu"
# A tick here is an empty file in the data folder, which the launcher reads at the next start.
OPTIONS='menu "Options" of menu item "Options" of menu 1 of menu bar item 2 of menu bar 1'
echo "    $(ui "get name of every menu item of $OPTIONS" | cut -c1-200)"
ui "click menu item \"Mac Right-Click Menus\" of $OPTIONS" >/dev/null
sleep 1
test -f "$T/data/.classic-popup-menus"
ui "click menu item \"Mac Right-Click Menus\" of $OPTIONS" >/dev/null
sleep 1
test ! -e "$T/data/.classic-popup-menus"
echo "    switching an option off and on again made and removed its file"

echo "==> Font choices, and Bold as a switch of its own"
FONTS="menu \"Font in Dialogs and Lists\" of menu item \"Font in Dialogs and Lists\" of $OPTIONS"
echo "    $(ui "get name of every menu item of $FONTS" | cut -c1-260)"
ui "click menu item \"Lucida Grande\" of $FONTS" >/dev/null
sleep 1
[ "$(cat "$T/data/.font-choice")" = "Lucida Grande" ]
ui "click menu item \"Verdana (Wider)\" of $FONTS" >/dev/null
sleep 1
[ "$(cat "$T/data/.font-choice")" = "Verdana" ]
ui "click menu item \"Bold\" of $FONTS" >/dev/null
sleep 1
test -f "$T/data/.font-bold"
echo "    a font choice wrote its name, and Bold made its file (both stay for the next start, further down)"
# This start was without either: a dialog font comes out as the program asked for it.
grep -q '^FONT weight=400 width=122 ' "$T/app.log"
echo "    $(grep '^FONT' "$T/app.log" | tail -n 1 | tr -d '\r')"

echo "==> Item states come from the program"
STATE="$(ui 'get enabled of menu item "Undo" of menu "Edit" of menu bar item "Edit" of menu bar 1')"
echo "    Undo enabled before New: $STATE"
[ "$STATE" = "false" ]

echo "==> Choosing a Mac menu item reaches the program"
ui 'click menu item "New" of menu "File" of menu bar item "File" of menu bar 1' >/dev/null
wait_for 'COMMAND id=101 source=0' "$T/app.log" 15
sleep 1
STATE="$(ui 'get enabled of menu item "Undo" of menu "Edit" of menu bar item "Edit" of menu bar 1')"
echo "    Undo enabled after New: $STATE"
[ "$STATE" = "true" ]

ui 'click menu item "Loop Mode" of menu "Edit" of menu bar item "Edit" of menu bar 1' >/dev/null
wait_for 'COMMAND id=303 source=0' "$T/app.log" 15
sleep 1
MARK="$(ui 'get value of attribute "AXMenuItemMarkChar" of menu item "Loop Mode" of menu "Edit" of menu bar item "Edit" of menu bar 1')"
echo "    Loop Mode tick after choosing it: '$MARK'"
[ -n "$MARK" ] && [ "$MARK" != "missing value" ]

echo "==> A menu the program fills in only when it opens"
RECENT="$(ui 'get name of every menu item of menu "Recent Files" of menu item "Recent Files" of menu "File" of menu bar item "File" of menu bar 1')"
echo "    Recent Files: $RECENT"
grep -q 'one.wav' <<<"$RECENT"

echo "==> A long plugin list arrives whole"
COUNT="$(ui 'get count of menu items of menu "VST" of menu item "VST" of menu "Effects" of menu bar item "Effects" of menu bar 1')"
echo "    items in Effects > VST: $COUNT"
[ "$COUNT" = "1200" ]
LAST="$(ui 'get name of menu item 1200 of menu "VST" of menu item "VST" of menu "Effects" of menu bar item "Effects" of menu bar 1')"
echo "    last one: $LAST"
[ "$LAST" = "Plugin 1200" ]
AMP="$(ui 'get name of menu item 2 of menu "Effects" of menu bar item "Effects" of menu bar 1')"
echo "    ampersand kept: $AMP"
[ "$AMP" = "Rock & Roll Filter" ]

echo "==> Shortcuts are shown beside the items while a menu is open"
ui 'click menu bar item "File" of menu bar 1' >/dev/null
sleep 1
KEY="$(ui 'get value of attribute "AXMenuItemCmdChar" of menu item "New" of menu "File" of menu bar item "File" of menu bar 1')"
echo "    New shows: Command-$KEY"
screencapture -x "$SHOTS/2-file-menu-open.png" || true
perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1 || true
sleep 1
[ "$KEY" = "N" ]

echo "==> The program's own keyboard shortcut still reaches the program, once"
ui 'set frontmost to true' >/dev/null || true
sleep 1
BEFORE="$(grep -c 'COMMAND id=101' "$T/app.log" || true)"
perl -e 'alarm 30; exec @ARGV' osascript -e 'tell application "System Events" to keystroke "n" using command down' >/dev/null 2>&1 || true
wait_for 'COMMAND id=101 source=1' "$T/app.log" 15
sleep 1
AFTER="$(grep -c 'COMMAND id=101' "$T/app.log" || true)"
echo "    New commands before: $BEFORE, after the key press: $AFTER"
[ "$AFTER" = "$((BEFORE + 1))" ]

echo "==> The title bar takes the window's colour"
wait_for 'title bar colour 466074' "$T/run.log" 20
grep 'title bar colour' "$T/run.log" | tail -n 2 | sed 's/^/    /'

echo "==> Pictures for a person to check"
ui 'click menu bar item 2 of menu bar 1' >/dev/null || true
sleep 1
screencapture -x "$SHOTS/3-app-menu-open.png" || true
perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1 || true
sleep 1

echo "==> What macOS has registered for the program (for information)"
lsappinfo list 2>/dev/null | grep -A3 '"AuditionM"' | cut -c1-170 | sed 's/^/    /' || true

echo "==> Quit from the application menu closes the program in its own way"
ui 'click menu item "Quit AuditionM" of menu 1 of menu bar item 2 of menu bar 1' >/dev/null
wait_for '^CLOSE' "$T/app.log" 15
wait_for '^EXIT' "$T/app.log" 15
wait "$RUN_PID" || true

echo "--- what the stand-in program saw ---"
grep -v '^INITPOPUP' "$T/app.log" | tr -d '\r' | sed 's/^/    /'
echo "    (menus announced to it: $(grep -c '^INITPOPUP' "$T/app.log" || true))"
echo "--- Mac half ---"
grep 'auditionm-shim(mac)' "$T/run.log" | grep -v 'menu bar shows' | tail -n 12 | cut -c1-200 | sed 's/^/    /' || true

echo "==> A long plugin list sorted by maker"
# What the launcher writes for real plugins: name <TAB> maker. The stand-in
# lists them the way Audition does: dots after each name, and names that start
# with the same word under a submenu named after that word.
awk 'BEGIN { for (i = 1; i <= 1200; i++) {
        name = (i <= 500) ? sprintf("Tone %04d", i) : (i <= 800) ? sprintf("Wide Mix %04d", i) : sprintf("Single%04d", i)
        printf "%s\t%s\n", name, (i <= 600 ? "Alpha Audio" : "Beta Sound") } }' \
    >"$T/data/plugin-groups.txt"
WINEPREFIX="$PREFIX" "$WINESERVER" -w >/dev/null 2>&1 || true
: >"$T/app.log"
: >"$T/open-reply.txt"
: >"$T/popup-reply.txt"
# Audition lives in "Program Files (x86)" and may be handed a file to open:
# start the stand-in from a path with spaces and brackets, with such an argument.
SPACED="$T/Program Files (x86)/Stand In 1.5"
mkdir -p "$SPACED"
# Two favourites, as a person would have chosen them, one of them in other letters.
printf 'Tone 0002\nwide mix 0700\nNo Such Plugin\n' >"$T/data/plugin-favorites.txt"
rm -f "$T/data/plugin-recent.txt"
cp "$T/menuapp.exe" "$SPACED/menuapp.exe"
MENUAPP_LOG="$(to_z "$T/app.log")" MENUAPP_SECONDS=300 MENUAPP_PLUGINS=1200 MENUAPP_AUDITION_STYLE=1 \
    AUDITIONM_TEST_OPEN_REPLY_FILE="$T/open-reply.txt" AUDITIONM_TEST_POPUP_REPLY_FILE="$T/popup-reply.txt" \
    AUDITIONM_REFRESH_EFFECTS=1 \
    "$LAUNCH" --shim-run "$(to_z "$SPACED/menuapp.exe")" "$(to_z "$T/a file to open.wav")" >"$T/run.log" 2>&1 &
RUN_PID=$!
wait_for '^ARGUMENTS' "$T/app.log" 60
grep '^ARGUMENTS' "$T/app.log" | tr -d '\r' | sed 's/^/    /'
grep -q '^ARGUMENTS .*a file to open\.wav' "$T/app.log"
wait_for '^LAYOUT' "$T/app.log" 60
# Verdana and Bold were chosen above: the font of dialogs is now asked for as Verdana in bold,
# so the same words come out wider than in either weight of the program's own font (122 and 146);
# a font the program uses for something else is left alone.
grep 'fonts:' "$T/logs/shim.log" | tail -n 2 | cut -c1-200 | sed 's/^/    /'
grep -q 'in the chosen font, in bold (6 of 6 font functions watched)' "$T/logs/shim.log"
echo "    $(grep '^FONT' "$T/app.log" | tail -n 1 | tr -d '\r')"
grep -q '^FONT weight=700 .* other_weight=400' "$T/app.log"
if grep -q '^FONT weight=700 width=1[24][26] ' "$T/app.log"; then
    echo "error: the dialog font is still the program's own"
    exit 1
fi
printf 'modern\n' >"$T/data/.font-choice"
rm -f "$T/data/.font-bold"
# Told that the plugin list changed, the shim chooses the program's refresh command by itself.
wait_for 'COMMAND id=951 source=0' "$T/app.log" 20
echo "    Refresh Effects List was chosen for the program after its plugin list changed"
ui 'set frontmost to true' >/dev/null || true
sleep 2
VST='menu "VST" of menu item "VST" of menu "Effects" of menu bar item "Effects" of menu bar 1'
MAKERS="$(ui "get name of every menu item of $VST")"
echo "    Effects > VST now holds: $MAKERS"
# The two makers, then a line, then the one entry that is not a Mac plugin.
[ "$MAKERS" = "Alpha Audio, Beta Sound, missing value, Other Plugin..." ]
# 600 plugins of one maker would be a menu far taller than the screen, which macOS scrolls in
# leaps. They come as parts that fit, each named after the first and the last name in it.
# On a small screen there are more parts than fit a menu, and the parts come in parts themselves.
ALPHA="menu \"Alpha Audio\" of menu item \"Alpha Audio\" of $VST"
BETA="menu \"Beta Sound\" of menu item \"Beta Sound\" of $VST"
ROWS="$(sed -n 's/.*in parts of at most \([0-9]*\).*/\1/p' "$T/run.log" | tail -n 1)"
echo "    rows that fit a menu on this screen: $ROWS"
echo "    under Beta Sound: $(ui "get name of every menu item of $BETA" | cut -c1-330)"
# Every plugin of a maker, and the longest menu anywhere below the maker. A maker's menu holds
# plugins, or parts that hold plugins, or parts of parts. Every menu is named in full each time:
# a menu kept in a variable is remembered as belonging to "the process called AuditionM", and
# there are two of those (the app's native part has no menu bar). And plain words such as
# "plugins" mean something to System Events, hence the odd names.
MEASURED="$(ui_script "set leafTotal to 0
set topTotal to count of menu items of $BETA
set longestMenu to topTotal
repeat with i from 1 to topTotal
    if exists menu 1 of menu item i of $BETA then
        set midTotal to count of menu items of menu 1 of menu item i of $BETA
        if midTotal > longestMenu then set longestMenu to midTotal
        if exists menu 1 of menu item 1 of menu 1 of menu item i of $BETA then
            repeat with j from 1 to midTotal
                set lowTotal to count of menu items of menu 1 of menu item j of menu 1 of menu item i of $BETA
                if lowTotal > longestMenu then set longestMenu to lowTotal
                set leafTotal to leafTotal + lowTotal
            end repeat
        else
            set leafTotal to leafTotal + midTotal
        end if
    else
        set leafTotal to leafTotal + 1
    end if
end repeat
return (leafTotal as text) & \" plugins, longest menu \" & (longestMenu as text)")" || {
    echo "    System Events said: $MEASURED"
    exit 1
}
echo "    Beta Sound: $MEASURED"
[ "${MEASURED%%,*}" = "600 plugins" ]
[ "${MEASURED##* }" -le "$ROWS" ]
# A plugin, wherever below a maker it is: chosen through the Mac menu, as a person would.
choose_plugin() {
    local said
    said="$(ui_script "if exists menu item \"$1\" of $2 then
    click menu item \"$1\" of $2
    return \"chosen\"
end if
repeat with i from 1 to (count of menu items of $2)
    if exists menu 1 of menu item i of $2 then
        if exists menu item \"$1\" of menu 1 of menu item i of $2 then
            click menu item \"$1\" of menu 1 of menu item i of $2
            return \"chosen\"
        end if
        if exists menu 1 of menu item 1 of menu 1 of menu item i of $2 then
            repeat with j from 1 to (count of menu items of menu 1 of menu item i of $2)
                if exists menu item \"$1\" of menu 1 of menu item j of menu 1 of menu item i of $2 then
                    click menu item \"$1\" of menu 1 of menu item j of menu 1 of menu item i of $2
                    return \"chosen\"
                end if
            end repeat
        end if
    end if
end repeat
return \"not found\"")" || true
    [ "$said" = "chosen" ] || echo "    System Events said: $said" >&2
    printf '%s\n' "$said"
}
# A plugin is listed under its full name, put together again from Audition's submenus.
[ "$(choose_plugin 'Tone 0001...' "$ALPHA")" = "chosen" ]
wait_for 'COMMAND id=1000 source=0' "$T/app.log" 15
echo "    Tone 0001 is under Alpha Audio by its full name"
# "Wide" > "Mix" held plugins of both makers; each went to its own.
[ "$(choose_plugin 'Wide Mix 0700...' "$BETA")" = "chosen" ]
wait_for 'COMMAND id=1699 source=0' "$T/app.log" 15
echo "    choosing Wide Mix 0700 under its maker sent the program its own command"
[ "$(choose_plugin 'Wide Mix 0600...' "$ALPHA")" = "chosen" ]
wait_for 'COMMAND id=1599 source=0' "$T/app.log" 15
# A picture of the parts open, for a person to look at.
ui 'click menu bar item "Effects" of menu bar 1' >/dev/null || true
ui 'click menu item "VST" of menu "Effects" of menu bar item "Effects" of menu bar 1' >/dev/null || true
ui "click menu item \"Beta Sound\" of $VST" >/dev/null || true
ui "click menu item 1 of $BETA" >/dev/null || true
ui "click menu item 2 of menu 1 of menu item 1 of $BETA" >/dev/null 2>&1 || true
sleep 1
screencapture -x "$SHOTS/3b-plugin-list-in-parts.png" || true
for _ in 1 2 3 4; do
    perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1 || true
done
sleep 1
ui "click menu item \"Other Plugin...\" of $VST" >/dev/null
wait_for 'COMMAND id=990 source=0' "$T/app.log" 15
echo "    so did one from the same submenu under the other maker, and the entry that is no Mac plugin"
grep 'sorted into' "$T/run.log" | tail -n 1 | cut -c1-160 | sed 's/^/    /' || true

echo "==> Favourite and recent plugins at the top of the menu that holds the plugins"
sleep 2
EFFECTS_TOP="$(ui 'get name of menu items 1 thru 3 of menu "Effects" of menu bar item "Effects" of menu bar 1')"
echo "    Effects begins: $EFFECTS_TOP"
[ "$EFFECTS_TOP" = "Favourite Plugins, Recent Plugins, missing value" ]
FAVS='menu "Favourite Plugins" of menu item "Favourite Plugins" of menu "Effects" of menu bar item "Effects" of menu bar 1'
RECENTS='menu "Recent Plugins" of menu item "Recent Plugins" of menu "Effects" of menu bar item "Effects" of menu bar 1'
FAV_NAMES="$(ui "get name of every menu item of $FAVS")"
echo "    Favourite Plugins: $FAV_NAMES"
grep -q '^Tone 0002\.\.\., Wide Mix 0700\.\.\., missing value, Hold Option' <<<"$FAV_NAMES"
# The plugins chosen above, newest first; "Other Plugin..." is no Mac plugin.
printf '    plugin-recent.txt: %s\n' "$(tr '\n' ',' <"$T/data/plugin-recent.txt")"
[ "$(tr '\n' ',' <"$T/data/plugin-recent.txt")" = "Wide Mix 0600,Wide Mix 0700,Tone 0001," ]
RECENT_NAMES="$(ui "get name of every menu item of $RECENTS")"
echo "    Recent Plugins: $RECENT_NAMES"
[ "$RECENT_NAMES" = "Wide Mix 0600..., Wide Mix 0700..., Tone 0001..." ]
ui "click menu item \"Tone 0002...\" of $FAVS" >/dev/null
wait_for 'COMMAND id=1001 source=0' "$T/app.log" 15
echo "    a favourite sends the plugin's own command"
sleep 2
[ "$(head -n 1 "$T/data/plugin-recent.txt")" = "Tone 0002" ]
[ "$(ui "get name of menu item 1 of $RECENTS")" = "Tone 0002..." ]
echo "    and moves to the top of Recent Plugins"
ui 'click menu bar item "Effects" of menu bar 1' >/dev/null || true
ui "click menu item \"Favourite Plugins\" of menu \"Effects\" of menu bar item \"Effects\" of menu bar 1" >/dev/null || true
sleep 1
screencapture -x "$SHOTS/3c-favourite-plugins.png" || true
for _ in 1 2 3; do
    perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1 || true
done
# Option held while choosing a plugin adds it to the favourites (for information: whether
# System Events can hold a key down for a menu click is not certain).
COMMANDS_BEFORE="$(grep -c '^COMMAND' "$T/app.log" || true)"
perl -e 'alarm 60; exec @ARGV' osascript -e "tell application \"System Events\"
    key down option
    try
        tell $PROC to click menu item \"Tone 0001...\" of $RECENTS
    end try
    key up option
end tell" >/dev/null 2>&1 || true
sleep 2
if grep -q 'favourite plugins: one added, 3 now' "$T/run.log"; then
    grep -q '^Tone 0001$' "$T/data/plugin-favorites.txt"
    [ "$(grep -c '^COMMAND' "$T/app.log" || true)" = "$COMMANDS_BEFORE" ]
    echo "    Option-choosing Tone 0001 added it to the favourites, without opening the plugin"
else
    echo "    (System Events could not hold Option for the click; not checked here)"
fi

echo "==> Right-click menus are Mac menus"
grep 'right-click menus are' "$T/logs/shim.log" | tail -n 1 | sed 's/^/    /'
# The Mac half chooses the item named in this file by itself after three seconds.
printf 'Copy\n' >"$T/popup-reply.txt"
ui 'click menu item "Popup Menu (returns)" of menu "Edit" of menu bar item "Edit" of menu bar 1' >/dev/null
sleep 2
screencapture -x "$SHOTS/7-right-click-menu.png" || true
wait_for '^POPUP result=602' "$T/app.log" 20
echo "    $(grep '^POPUP ' "$T/app.log" | tail -n 1 | tr -d '\r') (the program got the chosen item as the function's answer)"
# The other way a program can ask: the chosen item arrives as a command, here from a menu inside the menu.
printf 'Deep Item\n' >"$T/popup-reply.txt"
ui 'click menu item "Popup Menu (posts)" of menu "Edit" of menu bar item "Edit" of menu bar 1' >/dev/null
wait_for 'COMMAND id=603 source=0' "$T/app.log" 20
echo "    an item inside a submenu arrived as the program's own command"
grep 'right-click menu' "$T/run.log" | tail -n 4 | cut -c1-160 | sed 's/^/    /' || true
: >"$T/popup-reply.txt"
sleep 1

echo "==> Open shows the Mac file window and hands the program what was chosen"
grep 'Open and Insert use' "$T/logs/shim.log" | tail -n 1 | sed 's/^/    /'
mkdir -p "$T/sounds"
printf 'RIFF' >"$T/sounds/one test.wav"
printf 'RIFF' >"$T/sounds/two.wav"
# The Mac half answers by itself after seven seconds with the files named here.
printf '%s\n' "$T/sounds/one test.wav" >"$T/open-reply.txt"
ui 'click menu item "Open..." of menu "File" of menu bar item "File" of menu bar 1' >/dev/null
sleep 3
screencapture -x "$SHOTS/4-open-window.png" || true
# As during any dialog, the program's menus must not work meanwhile.
STATE="$(ui 'get enabled of menu item "New" of menu "File" of menu bar item "File" of menu bar 1')"
echo "    New enabled while the file window is up: $STATE"
[ "$STATE" = "false" ]
sleep 1
screencapture -x "$SHOTS/4b-open-window-later.png" || true
wait_for '^OPEN ' "$T/app.log" 25
grep 'before the test answers' "$T/run.log" | tail -n 1 | cut -c1-160 | sed 's/^/    /' || true
sleep 1
STATE="$(ui 'get enabled of menu item "New" of menu "File" of menu bar item "File" of menu bar 1')"
echo "    New enabled again afterwards: $STATE"
[ "$STATE" = "true" ]
OPENED="$(grep '^OPEN ' "$T/app.log" | tail -n 1 | tr -d '\r')"
echo "    $OPENED"
grep -q 'sounds\\one test\.wav name_at=[0-9]* ext_at=[0-9]* type=1$' <<<"$OPENED"
# The offsets must point at the name and at the extension.
FILE="$(sed -n 's/^OPEN file=\(.*\) name_at=.*/\1/p' <<<"$OPENED")"
NAME_AT="$(sed -n 's/.* name_at=\([0-9]*\) .*/\1/p' <<<"$OPENED")"
EXT_AT="$(sed -n 's/.* ext_at=\([0-9]*\) .*/\1/p' <<<"$OPENED")"
[ "${FILE:$NAME_AT}" = "one test.wav" ]
[ "${FILE:$EXT_AT}" = "wav" ]

printf '%s\n%s\n' "$T/sounds/one test.wav" "$T/sounds/two.wav" >"$T/open-reply.txt"
ui 'click menu item "Open Several..." of menu "File" of menu bar item "File" of menu bar 1' >/dev/null
wait_for '^OPENSEVERAL ' "$T/app.log" 25
OPENED="$(grep '^OPENSEVERAL ' "$T/app.log" | tail -n 1 | tr -d '\r')"
echo "    $OPENED"
grep -q 'sounds|one test\.wav|two\.wav name_at=' <<<"$OPENED"
grep 'file window' "$T/run.log" | tail -n 4 | cut -c1-160 | sed 's/^/    /' || true
sleep 1

echo "==> A file opened from Finder reaches the program that is already running"
# What the app does when a sound is double-clicked in Finder while the program
# runs: the launcher leaves a request, and the shim inside the program acts on it.
grep 'files from outside' "$T/logs/shim.log" | tail -n 1 | sed 's/^/    /'
printf 'data' >"$T/sounds/mix.ses"
: >"$T/open-reply.txt"
bash "$APP/Contents/Resources/launcher.sh" --open "$T/sounds/two.wav"
# A sound goes through the program's own Open command, and no file window shows.
wait_for 'OPEN file=.*sounds\\two\.wav' "$T/app.log" 25
echo "    $(grep '^OPEN ' "$T/app.log" | tail -n 1 | tr -d '\r')"
# The stand-in has no Open Session command, so a session reaches it as a dropped file.
bash "$APP/Contents/Resources/launcher.sh" --open "$T/sounds/mix.ses"
wait_for '^DROP count=1 first=.*sounds\\mix\.ses' "$T/app.log" 25
echo "    $(grep '^DROP ' "$T/app.log" | tail -n 1 | tr -d '\r')"
grep -E 'from outside|handed over' "$T/logs/shim.log" | tail -n 6 | cut -c1-200 | sed 's/^/    /' || true
test -z "$(ls "$T/data/open-requests" 2>/dev/null)"
sleep 1

echo "==> More pictures: the Help menu, and the Dock icon in dark mode"
ui 'click menu bar item "Help" of menu bar 1' >/dev/null || true
sleep 1
screencapture -x "$SHOTS/5-help-menu.png" || true
perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1 || true
perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true' >/dev/null 2>&1 || true
sleep 4
screencapture -x "$SHOTS/6-dark-mode.png" || true
perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false' >/dev/null 2>&1 || true
sleep 2

ui 'click menu item "Quit AuditionM" of menu 1 of menu bar item 2 of menu bar 1' >/dev/null
wait_for '^EXIT' "$T/app.log" 15
wait "$RUN_PID" || true

echo "==> Autosave: the program's own Save Copy As, chosen for it while it is idle"
# The stand-in has a sound "open" this time. What it writes on Save Copy As says how often the
# sound was changed, so the copies can be told apart. A copy is due every 4 seconds here.
AUTOSAVE="$T/autosave folder"
mkdir -p "$AUTOSAVE"
printf '%s\n' "$AUTOSAVE" >"$T/data/.autosave-folder"
printf '2\n' >"$T/data/.autosave-keep"
rm -f "$T/data/.autosave-minutes"
WINEPREFIX="$PREFIX" "$WINESERVER" -w >/dev/null 2>&1 || true
: >"$T/app.log"
MENUAPP_LOG="$(to_z "$T/app.log")" MENUAPP_SECONDS=420 MENUAPP_PLUGINS=20 MENUAPP_DOCUMENT=1 \
    MENUAPP_WORK_SECONDS=10 MENUAPP_PLAY_SECONDS=8 AUDITIONM_TEST_AUTOSAVE_SECONDS=4 \
    "$LAUNCH" --shim-run "$(to_z "$T/menuapp.exe")" >"$T/run.log" 2>&1 &
RUN_PID=$!
wait_for '^LAYOUT' "$T/app.log" 60
ui 'set frontmost to true' >/dev/null || true
sleep 2
copies() {
    find "$AUTOSAVE" -type f | wc -l | tr -d ' '
}
saved_line() {
    grep -n "^SAVED id=106 changes=$1 " "$T/app.log" | head -n 1 | cut -d: -f1
}
EDIT='menu "Edit" of menu bar item "Edit" of menu bar 1'
SAVES='menu "Autosave" of menu item "Autosave" of menu 1 of menu bar item 2 of menu bar 1'
echo "    $(ui "get name of every menu item of $SAVES" | cut -c1-330)"
# Switched on from the menu while the program runs; nothing has to be started again.
ui "click menu item \"Every 5 Minutes\" of $SAVES" >/dev/null
sleep 1
[ "$(cat "$T/data/.autosave-minutes")" = "5" ]
wait_for 'autosave: every 5 minutes' "$T/logs/shim.log" 20
grep -E 'autosave: (ready|not possible)|sound watch' "$T/logs/shim.log" | cut -c1-200 | sed 's/^/    /'
grep -q 'autosave: ready' "$T/logs/shim.log"

# Nothing was changed yet: no copy.
wait_for 'nothing was changed since the last one' "$T/logs/shim.log" 45
[ "$(copies)" = "0" ]
echo "    nothing changed: no copy"

# A change: one copy, in the folder, with no save window and without the sound itself being touched.
ui "click menu item \"Change Something\" of $EDIT" >/dev/null
wait_for '^SAVED id=106 changes=1 ' "$T/app.log" 40
sleep 3
ls "$AUTOSAVE" | sed 's/^/    in the folder: /'
[ "$(copies)" = "1" ]
ls "$AUTOSAVE" | grep -q '^demo take (autosave 20[0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]\.[0-9][0-9]\.[0-9][0-9])\.wav$'
[ "$(cat "$AUTOSAVE"/*.wav | tr -d '\r\n')" = "demo take, changed 1 times" ]
if grep -q '^SAVEHOOK' "$T/app.log"; then
    echo "error: the program's save window was started"
    exit 1
fi
TITLE="$(ui 'get name of window 1')"
echo "    the sound is still marked as changed: $TITLE"
grep -q 'demo take\.wav\*' <<<"$TITLE"
grep 'the program asked where to save' "$T/logs/shim.log" | tail -n 1 | cut -c1-220 | sed 's/^/    /'

# Nothing more is changed: no second copy.
sleep 12
[ "$(copies)" = "1" ]
echo "    twelve seconds without a change: still one copy"

# While the program is in the middle of a command of its own, as when it works an effect in, a copy waits.
ui "click menu item \"Change Something\" of $EDIT" >/dev/null
ui "click menu item \"Work for a While\" of $EDIT" >/dev/null
wait_for '^WORK ends' "$T/app.log" 40
wait_for '^SAVED id=106 changes=2 ' "$T/app.log" 30
grep 'in the middle of something' "$T/logs/shim.log" | tail -n 1 | cut -c1-220 | sed 's/^/    /'
grep -q 'in the middle of something' "$T/logs/shim.log"
[ "$(grep -n '^WORK ends' "$T/app.log" | tail -n 1 | cut -d: -f1)" -lt "$(saved_line 2)" ]
echo "    the copy came after the work, not in the middle of it"

# The same while sound is played or recorded.
ui "click menu item \"Change Something\" of $EDIT" >/dev/null
ui "click menu item \"Play for a While\" of $EDIT" >/dev/null
wait_for '^PLAY ends' "$T/app.log" 40
wait_for '^SAVED id=106 changes=3 ' "$T/app.log" 30
echo "    $(grep '^PLAY begins' "$T/app.log" | tail -n 1 | tr -d '\r')"
# Wine's own sound functions still ran, and turned the blocks down as they do without a device.
grep -q '^PLAY begins: Windows answered 5 to a block to play and 5 to a block to record into' "$T/app.log"
grep -q 'waiting because sound is' "$T/logs/shim.log"
[ "$(grep -n '^PLAY ends' "$T/app.log" | tail -n 1 | cut -d: -f1)" -lt "$(saved_line 3)" ]
echo "    the copy came after the sound had stopped"

# Of one sound the newest copies are kept: two here.
sleep 3
[ "$(copies)" = "2" ]
[ "$(cat "$AUTOSAVE"/*.wav | tr -d '\r' | sort | tr '\n' '|')" = "demo take, changed 2 times|demo take, changed 3 times|" ]
echo "    three copies were made, the newest two are kept"

# Somebody does something that changes nothing: the copy made then is the same as the last, and is dropped.
ui "click menu item \"Loop Mode\" of $EDIT" >/dev/null
wait_for 'the same as the one before it and was not kept' "$T/logs/shim.log" 40
[ "$(copies)" = "2" ]
echo "    a copy that is the same as the one before it was not kept"

# The menu says where it stands.
STATUS="$(ui "get name of every menu item of $SAVES")"
echo "    $(cut -c1-330 <<<"$STATUS")"
grep -q 'Last copy at' <<<"$STATUS"
ui 'click menu bar item 2 of menu bar 1' >/dev/null || true
ui 'click menu item "Autosave" of menu 1 of menu bar item 2 of menu bar 1' >/dev/null || true
sleep 1
screencapture -x "$SHOTS/3c-autosave-menu.png" || true
for _ in 1 2 3; do
    perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1 || true
done
sleep 1

# Switched off from the menu: at once, and for good.
ui "click menu item \"Off\" of $SAVES" >/dev/null
sleep 1
test ! -e "$T/data/.autosave-minutes"
wait_for 'autosave: switched off' "$T/logs/shim.log" 20
ui "click menu item \"Change Something\" of $EDIT" >/dev/null
sleep 12
[ "$(copies)" = "2" ]
echo "    switched off: a change is no longer copied"

# The program now remembers the autosave folder as where it last saved. Its own save window
# must not open there: it opens where it would have opened before.
ui 'set frontmost to true' >/dev/null || true
ui 'click menu item "Save As..." of menu "File" of menu bar item "File" of menu bar 1' >/dev/null
wait_for 'it opens where it would have before instead' "$T/logs/shim.log" 20
sleep 2
screencapture -x "$SHOTS/3d-save-window-by-hand.png" || true
echo "--- autosave, as the shim wrote it down ---"
grep -E 'autosave|save window' "$T/logs/shim.log" | cut -c1-200 | sed 's/^/    /'
# Escape closes the save window. Whether the key reaches it is a matter of this test Mac, not of
# the app, so it is tried a few times and the program is ended the hard way if need be.
CLOSED=no
for _ in 1 2 3; do
    perl -e 'alarm 20; exec @ARGV' osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1 || true
    if wait_for '^SAVE cancelled id=107' "$T/app.log" 6; then
        CLOSED=yes
        break
    fi
    ui 'set frontmost to true' >/dev/null || true
done
if [ "$CLOSED" = yes ]; then
    echo "    the program's own save window opened as before, and was closed again"
    ui 'click menu item "Quit AuditionM" of menu 1 of menu bar item 2 of menu bar 1' >/dev/null
    wait_for '^EXIT' "$T/app.log" 15
else
    echo "    (the save window did not take the Escape key; ending the program the hard way)"
    WINEPREFIX="$PREFIX" "$WINESERVER" -k >/dev/null 2>&1 || true
fi
wait "$RUN_PID" || true
rm -f "$T/data/.autosave-folder" "$T/data/.autosave-keep"

echo "==> Sharper Text: settings written at the start, and taken back when it is switched off"
# GitHub's Mac has no Retina screen; the test says it has one.
reg_value() {
    "$LAUNCH" --wine reg query "$1" /v "$2" 2>/dev/null | tr -d '\r' | awk -v name="$2" '$1 == name { print $NF }'
}
: >"$T/data/.sharper-text"
WINEPREFIX="$PREFIX" "$WINESERVER" -w >/dev/null 2>&1 || true
: >"$T/app.log"
AUDITIONM_TEST_SCREEN_SCALE=2 MENUAPP_LOG="$(to_z "$T/app.log")" MENUAPP_SECONDS=12 MENUAPP_PLUGINS=20 MENUAPP_SHOW_DIALOG=1 \
    "$LAUNCH" --shim-run "$(to_z "$T/menuapp.exe")" >"$T/run-sharp.log" 2>&1 &
SHARP_PID=$!
wait_for '^DIALOG rect=' "$T/app.log" 60
sleep 2
screencapture -x "$SHOTS/11-sharper-text.png" || true
wait "$SHARP_PID" || true
WINEPREFIX="$PREFIX" "$WINESERVER" -w >/dev/null 2>&1 || true
grep 'sharper text' "$T/logs/launcher.log" | tail -n 1 | sed 's/^/    /'
[ "$(reg_value 'HKCU\Control Panel\Desktop' LogPixels)" = "0xc0" ]
[ "$(reg_value 'HKCU\Software\Wine\Mac Driver' RetinaMode)" = "y" ]
"$LAUNCH" --wine reg query 'HKCU\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers' /ve | tr -d '\r' | grep -q HIGHDPIAWARE
echo "    on: RetinaMode, 192 pixels to the inch, and the program told it may draw at that size"
rm -f "$T/data/.sharper-text"
"$LAUNCH" --shim-run "$(to_z "$T/menuapp.exe")" >/dev/null 2>&1 &
SHARP_PID=$!
sleep 8
WINEPREFIX="$PREFIX" "$WINESERVER" -k >/dev/null 2>&1 || true
wait "$SHARP_PID" || true
[ "$(reg_value 'HKCU\Control Panel\Desktop' LogPixels)" = "0x60" ]
[ -z "$(reg_value 'HKCU\Software\Wine\Mac Driver' RetinaMode)" ]
[ "$(cat "$T/data/.sharper-applied")" = "off" ]
echo "    off: all three taken back"

echo "==> For information: a picture of a dialog in each font choice"
# Nothing from here on can fail the test; the pictures are for a person to judge.
trap - ERR
set +e
FONT_NUMBER=0
for choice in "modern" "modern+bold" "Lucida Grande" "Lucida Grande+bold" "Verdana" "Verdana+bold" "Geneva" "Geneva+bold" \
    "Trebuchet MS" "Trebuchet MS+bold" "Helvetica Neue" "Helvetica Neue+bold" "DIN Alternate" "Arial Rounded MT Bold"; do
    FONT_NUMBER=$((FONT_NUMBER + 1))
    font="${choice%+bold}"
    rm -f "$T/data/.font-bold"
    [ "$choice" != "$font" ] && : >"$T/data/.font-bold"
    WINEPREFIX="$PREFIX" "$WINESERVER" -w >/dev/null 2>&1
    "$LAUNCH" --font "$font" >/dev/null 2>&1
    : >"$T/app.log"
    MENUAPP_LOG="$(to_z "$T/app.log")" MENUAPP_SECONDS=7 MENUAPP_PLUGINS=20 MENUAPP_SHOW_DIALOG=1 \
        "$LAUNCH" --shim-run "$(to_z "$T/menuapp.exe")" >"$T/run-font.log" 2>&1 &
    FONT_PID=$!
    if wait_for '^DIALOG rect=' "$T/app.log" 40; then
        sleep 1.5
        IFS=, read -r left top right bottom <<<"$(sed -n 's/^DIALOG rect=\([0-9,-]*\).*/\1/p' "$T/app.log" | tr -d '\r' | tail -n 1)"
        name="$(printf 'font-%02d-%s' "$FONT_NUMBER" "$(printf '%s' "$choice" | tr ' +' '--' | tr 'A-Z' 'a-z')")"
        screencapture -x -R "$((left - 12)),$((top - 12)),$((right - left + 24)),$((bottom - top + 24))" "$SHOTS/$name.png"
        echo "    $choice: $(grep '^FONT' "$T/app.log" | tr -d '\r' | tail -n 1)"
    else
        echo "    $choice: the dialog did not show"
        tail -n 3 "$T/run-font.log" | cut -c1-160 | sed 's/^/        /'
    fi
    wait "$FONT_PID" 2>/dev/null
done
rm -f "$T/data/.font-bold"
"$LAUNCH" --font modern >/dev/null 2>&1

echo "==> For information: the program's icon set before the shim could stop it is replaced"
WINEPREFIX="$PREFIX" "$WINESERVER" -w >/dev/null 2>&1
: >"$T/app.log"
AUDITIONM_TEST_ICON_LATE=1 MENUAPP_LOG="$(to_z "$T/app.log")" MENUAPP_SECONDS=20 MENUAPP_PLUGINS=20 \
    "$LAUNCH" --shim-run "$(to_z "$T/menuapp.exe")" >"$T/run-late.log" 2>&1 &
LATE_PID=$!
if wait_for '^LAYOUT' "$T/app.log" 60; then
    sleep 4
    screencapture -x "$SHOTS/1c-dock-icon-late.png"
    grep 'Dock icon:' "$T/run-late.log" | sort -u | cut -c1-200 | sed 's/^/    /'
    grep -q 'showing and was replaced' "$T/run-late.log" || echo "    (not seen replaced: look at the picture)"
fi
wait "$LATE_PID" 2>/dev/null

echo "==> For information: the running program counted as the app itself (one Dock tile?)"
# Being tried, see name_session in the launcher. The picture and the lines
# below are for a person to judge.
WINEPREFIX="$PREFIX" "$WINESERVER" -w >/dev/null 2>&1
: >"$T/app.log"
AUDITIONM_IDENTITY=app MENUAPP_LOG="$(to_z "$T/app.log")" MENUAPP_SECONDS=60 MENUAPP_PLUGINS=20 \
    "$LAUNCH" --shim-run "$(to_z "$T/menuapp.exe")" >"$T/run3.log" 2>&1 &
RUN3_PID=$!
if wait_for '^LAYOUT' "$T/app.log" 60; then
    ui 'set frontmost to true' >/dev/null 2>&1
    sleep 3
    screencapture -x "$SHOTS/8-as-the-app-itself.png"
    echo "    menu bar: $(ui 'get name of every menu bar item of menu bar 1' 2>&1 | cut -c1-120)"
    lsappinfo list 2>/dev/null | grep -A3 '"AuditionM"' | grep -E 'ASN|bundle path' | cut -c1-170 | sed 's/^/    /'
    # The Dock with macOS 26's dark icon style, to see the icon's dark look
    # where it is used. On an older system the setting does nothing and the
    # picture shows the usual icons.
    defaults write -g AppleIconAppearanceTheme -string RegularDark 2>/dev/null
    killall Dock 2>/dev/null
    sleep 6
    screencapture -x "$SHOTS/9-dark-icon-style.png"
    echo "    icon style settings now: $(defaults read -g 2>/dev/null | grep -i 'IconAppearance' | tr -s ' ' | tr '\n' ';')"
    defaults delete -g AppleIconAppearanceTheme 2>/dev/null
    killall Dock 2>/dev/null
    sleep 4
    ui 'click menu item "Quit AuditionM" of menu 1 of menu bar item 2 of menu bar 1' >/dev/null 2>&1
    wait_for '^EXIT' "$T/app.log" 15 || echo "    (it did not quit from the menu)"
else
    echo "    the program did not come up this way"
    tail -n 5 "$T/run3.log" | cut -c1-200 | sed 's/^/    /'
fi
WINEPREFIX="$PREFIX" "$WINESERVER" -k >/dev/null 2>&1
wait "$RUN3_PID" 2>/dev/null

echo "In-app shim test passed."
