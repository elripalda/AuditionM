#!/bin/bash
# Checks a freshly built "AuditionM.app" as far as is possible without any
# Adobe software: Wine starts, a 32-bit Windows program runs, and the first-run
# import works end to end on a stand-in transfer package.
#
# It cannot check that Audition itself runs, or anything about audio hardware.
set -euo pipefail

APP="${1:?usage: ci-smoke-test.sh path/to/the built .app}"
LAUNCH="$APP/Contents/MacOS/Audition15"
T="$(mktemp -d)"

export AUDITION15_NONINTERACTIVE=1
export AUDITION15_DATA_DIR="$T/data"
export AUDITION15_LOG_DIR="$T/logs"
export WINEDEBUG=-all
PREFIX="$T/data/prefix"

show_logs() {
    echo "==> FAILED. Logs:"
    for f in "$T"/logs/*.log; do
        [ -f "$f" ] || continue
        echo "--- $f"
        tail -n 80 "$f" || true
    done
}
trap show_logs ERR

echo "==> Rosetta"
if ! arch -x86_64 /usr/bin/true 2>/dev/null; then
    softwareupdate --install-rosetta --agree-to-license
fi

echo "==> Launcher and Wine versions"
"$LAUNCH" --version
"$LAUNCH" --wine --version

echo "==> Stand-in transfer package (placeholder files only)"
P="$T/pkg"
mkdir -p "$P/app/en_us" "$P/runtime" "$P/appdata" "$P/registry"
printf 'MZ placeholder, not a real program' >"$P/app/Audition.exe"
echo "placeholder" >"$P/app/en_us/readme.txt"
printf '[Placeholder]\r\n' >"$P/appdata/AUDITION.INI"
cat >"$P/manifest.json" <<'EOF'
{ "format": 1, "product": "Adobe Audition", "productVersion": "1.5", "fileVersion": "1.5.0.0" }
EOF
printf 'C:\\Users\\TestUser\\AppData\\Local\\Temp\nE:\\Temp\n' >"$P/dirs.txt"
printf 'C:\\Users\\TestUser\\Application Data\\Adobe\\Audition\\1.5\n' >"$P/appdata-path.txt"
python3 - "$P/registry/hklm.reg" <<'EOF'
import sys
text = (
    "Windows Registry Editor Version 5.00\r\n\r\n"
    "[HKEY_LOCAL_MACHINE\\SOFTWARE\\WOW6432Node\\Adobe\\Audition\\1.5]\r\n"
    "\"LoadSessionOnce\"=\"\"\r\n\r\n"
    "[HKEY_LOCAL_MACHINE\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{00000000-1111-2222-3333-444444444444}]\r\n"
    "\"Serial\"=\"placeholder\"\r\n\r\n"
)
with open(sys.argv[1], "wb") as handle:
    handle.write(b"\xff\xfe" + text.encode("utf-16-le"))
EOF
(cd "$P" && zip -qr "$T/Audition15-Transfer.zip" .)

echo "==> First run: create the Windows environment and import"
"$LAUNCH" --import "$T/Audition15-Transfer.zip" --no-launch

echo "==> A package that is not version 1.5 must be refused"
mkdir -p "$T/wrong/app"
printf 'MZ other version' >"$T/wrong/app/Audition.exe"
echo '{ "format": 1, "productVersion": "3.0" }' >"$T/wrong/manifest.json"
if "$LAUNCH" --import "$T/wrong" --no-launch 2>"$T/wrong.err"; then
    echo "error: a non-1.5 package was accepted"
    exit 1
fi
grep -q 'not Audition 1.5' "$T/wrong.err"
grep -q 'MZ placeholder' "$PREFIX/drive_c/Program Files (x86)/Adobe/Audition 1.5/Audition.exe"

echo "==> Imported files and folders"
test -f "$PREFIX/drive_c/Program Files (x86)/Adobe/Audition 1.5/Audition.exe"
test -f "$PREFIX/drive_c/Program Files (x86)/Adobe/Audition 1.5/en_us/readme.txt"
test -d "$PREFIX/drive_c/users/TestUser/AppData/Local/Temp"
test -d "$T/data/drives/e/Temp"
test -L "$PREFIX/dosdevices/e:"
test -L "$PREFIX/drive_c/users/TestUser/Application Data/Adobe/Audition/1.5"
test -f "$PREFIX/drive_c/users/TestUser/Application Data/Adobe/Audition/1.5/AUDITION.INI"

echo "==> Imported registry settings"
"$LAUNCH" --wine reg query 'HKLM\Software\WOW6432Node\Adobe\Audition\1.5' /v LoadSessionOnce
"$LAUNCH" --wine reg query 'HKCU\Software\Wine\Mac Driver' /v LeftCommandIsCtrl

echo "==> Font switch"
"$LAUNCH" --font modern
FONTS="$("$LAUNCH" --wine reg query 'HKLM\Software\Microsoft\Windows NT\CurrentVersion\FontSubstitutes' /v 'MS Sans Serif' | tr -d '\r')"
grep 'MS Sans Serif' <<<"$FONTS" | sed 's/^ */    /'
grep -q 'Lucida Grande' <<<"$FONTS"
"$LAUNCH" --font "Verdana"
FONTS="$("$LAUNCH" --wine reg query 'HKLM\Software\Microsoft\Windows NT\CurrentVersion\FontSubstitutes' /v 'Tahoma' | tr -d '\r')"
grep 'Tahoma' <<<"$FONTS" | sed 's/^ */    /'
grep -q 'Verdana' <<<"$FONTS"
"$LAUNCH" --wine reg query 'HKCU\Control Panel\Desktop' /v FontSmoothing
"$LAUNCH" --font classic
if "$LAUNCH" --wine reg query 'HKLM\Software\Microsoft\Windows NT\CurrentVersion\FontSubstitutes' /v 'MS Sans Serif' >/dev/null 2>&1; then
    echo "error: switching back to the classic font left the substitute behind"
    exit 1
fi
echo "    classic restored"

echo "==> A 32-bit program finds the install record at the path Audition reads"
"$LAUNCH" --wine 'C:\windows\syswow64\reg.exe' query 'HKLM\Software\Microsoft\Windows\CurrentVersion\Uninstall\{00000000-1111-2222-3333-444444444444}' /v Serial

echo "==> A 32-bit Windows program runs"
OUTPUT="$("$LAUNCH" --wine 'C:\windows\syswow64\cmd.exe' /c echo WOW64_OK | tr -d '\r')"
echo "    $OUTPUT"
[ "$OUTPUT" = "WOW64_OK" ]

echo "==> The session app's loader works as well"
SESSION_LOADER=""
for candidate in "$APP"/Contents/Resources/*.app/Contents/MacOS/AuditionM; do
    SESSION_LOADER="$candidate"
done
echo "    ${SESSION_LOADER#"$APP"/}"
test -x "$SESSION_LOADER"
OUTPUT="$("$LAUNCH" --wine-main 'C:\windows\syswow64\cmd.exe' /c echo MAIN_LOADER_OK | tr -d '\r')"
echo "    $OUTPUT"
[ "$OUTPUT" = "MAIN_LOADER_OK" ]

echo "==> Problem report"
REPORT_ZIP="$(AUDITION15_REPORT_DIR="$T/reports" "$LAUNCH" --report)"
echo "    $REPORT_ZIP"
test -f "$REPORT_ZIP"
LISTING="$(unzip -l "$REPORT_ZIP")"
grep -q 'launcher.log' <<<"$LISTING"
grep -q 'summary.txt' <<<"$LISTING"
echo "--- summary.txt ---"
cat "${REPORT_ZIP%.zip}.txt"
echo "-------------------"
"$LAUNCH" --after-exit 0

echo "==> What macOS calls the running program (for information only)"
# Starts a small windowed Windows program and asks macOS what it registered.
# It should be named after the app, not "wine". The bold name in the menu bar
# is the title of the second menu bar item (the first is the Apple menu).
show_names() {
    lsappinfo list 2>/dev/null | grep -i -E 'audition|wine' | cut -c1-160 | sed 's/^/    /' || true
    perl -e 'alarm 25; exec @ARGV' osascript -e 'tell application "System Events"
        set out to ""
        repeat with p in (every process whose background only is false)
            try
                set out to out & (name of p) & " => " & (name of menu bar item 2 of menu bar 1 of p) & "; "
            end try
        end repeat
        return out
    end tell' 2>&1 | cut -c1-400 | sed 's/^/    menu bar titles: /' || true
}
stop_wine() {
    WINEPREFIX="$PREFIX" "$APP/Contents/Resources/wine/bin/wineserver" -k >/dev/null 2>&1 || true
    sleep 2
}
echo "    Started the way the app starts Audition:"
"$LAUNCH" --wine-main notepad >/dev/null 2>&1 &
sleep 10
show_names
stop_wine
echo "    Started through the plain starter, without the program path hint:"
"$LAUNCH" --wine notepad >/dev/null 2>&1 &
sleep 10
show_names
stop_wine

echo "==> Second run does not ask to import again"
"$LAUNCH" --no-launch

echo "==> Setting up from an installer on a disc image (a stand-in installer)"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
D="$T/disc"
mkdir -p "$D"
i686-w64-mingw32-gcc -O2 -o "$D/SETUP.EXE" "$SRC_DIR/test/standin-setup.c"
printf 'from the disc\r\n' >"$D/PAYLOAD.TXT"
printf '[autorun]\r\nopen=SETUP.EXE\r\n' >"$D/AUTORUN.INF"
hdiutil makehybrid -quiet -iso -joliet -default-volume-name STANDIN -o "$T/standin.iso" "$D"
# What the setup window's quick check says: 6 is "an installer", 0 a transfer package.
# (These answer with a code on purpose: no failure report for them.)
trap - ERR
set +e
"$LAUNCH" --check-package "$T/standin.iso"; ISO_CODE=$?
"$LAUNCH" --check-package "$D"; DISC_CODE=$?
"$LAUNCH" --check-package "$T/Audition15-Transfer.zip"; ZIP_CODE=$?
set -e
trap show_logs ERR
echo "    check: disc image $ISO_CODE, disc folder $DISC_CODE, transfer package $ZIP_CODE"
[ "$ISO_CODE" = 6 ] && [ "$DISC_CODE" = 6 ] && [ "$ZIP_CODE" = 0 ]
LETTERS_BEFORE="$(ls "$PREFIX/dosdevices" | tr '\n' ' ')"
"$LAUNCH" --install "$T/standin.iso" --no-launch
INSTALLED="$PREFIX/drive_c/Program Files (x86)/Adobe/Audition 1.5"
grep -q 'MZ stand-in installed' "$INSTALLED/Audition.exe"
sed 's/^/    /' "$INSTALLED/install-check.txt"
grep -q 'cdrom=yes' "$INSTALLED/install-check.txt"
grep -q 'payload=from the disc' "$INSTALLED/install-check.txt"
# Written by a 32-bit program, so in the 32-bit view, where Audition reads too.
"$LAUNCH" --wine 'C:\windows\syswow64\reg.exe' query 'HKLM\Software\Adobe\Audition\1.5' /v InstalledBy | tr -d '\r' | grep -q standin-setup
test ! -f "$T/data/.setup-unfinished"
LETTERS_AFTER="$(ls "$PREFIX/dosdevices" | tr '\n' ' ')"
echo "    drive letters before: $LETTERS_BEFORE"
echo "    drive letters after : $LETTERS_AFTER"
[ "$LETTERS_BEFORE" = "$LETTERS_AFTER" ]
if hdiutil info | grep -q 'standin.iso'; then
    echo "error: the disc image was left mounted"
    exit 1
fi
grep 'installer:' "$T/logs/launcher.log" | sed 's/^/    /'

WINEPREFIX="$PREFIX" "$APP/Contents/Resources/wine/bin/wineserver" -k >/dev/null 2>&1 || true
echo "Smoke test passed."
