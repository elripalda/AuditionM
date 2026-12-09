#!/bin/bash
# Builds "AuditionM.app": this project's launcher plus a pinned Wine build.
# The result contains no Adobe software. Run on macOS: bash mac/build.sh
set -euo pipefail

VERSION="${VERSION:-0.1.0}"
BUILD="${BUILD:-1}"

# Wine for macOS, prebuilt by the Gcenx/macOS_Wine_builds project (LGPL).
# This is the Intel build: it runs through Rosetta on Apple silicon and
# handles 32-bit Windows programs. Change these two lines to swap the engine.
WINE_URL="https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.0_1/wine-stable-11.0_1-macos-x64.tar.xz"
WINE_SHA256="b50dc50ec7f41d58b115a6b685d4d1315ba3c797bd3aa0f49213f2703cb82388"

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SRC="$ROOT/mac"
WORK="$ROOT/build"
OUT="$ROOT/dist"
APP="$OUT/AuditionM.app"
RES="$APP/Contents/Resources"
ZIP="$OUT/AuditionM-mac-$VERSION.zip"

rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT" "$APP/Contents/MacOS" "$RES"

echo "==> Downloading Wine"
curl -fL --retry 3 --silent --show-error -o "$WORK/wine.tar.xz" "$WINE_URL"
echo "$WINE_SHA256  $WORK/wine.tar.xz" | shasum -a 256 -c -

echo "==> Unpacking Wine"
mkdir "$WORK/wine-src"
tar -xf "$WORK/wine.tar.xz" -C "$WORK/wine-src"
WINE_BIN="$(find "$WORK/wine-src" -type f -name wine -path '*/bin/*' -print -quit)"
if [ -z "$WINE_BIN" ]; then
    echo "error: no bin/wine in the Wine archive. Layout:"
    find "$WORK/wine-src" -maxdepth 5 | head -n 80 || true
    exit 1
fi
WINE_ROOT="$(dirname "$(dirname "$WINE_BIN")")"
echo "    wine root: ${WINE_ROOT#"$WORK"/}"
echo "    contents : $(ls "$WINE_ROOT" | tr '\n' ' ')"
echo "    bin      : $(ls "$WINE_ROOT/bin" | tr '\n' ' ')"
echo "    type     : $(file -b "$WINE_BIN")"

# For reference when tuning the launcher: how the upstream bundle starts Wine.
while IFS= read -r upstream; do
    if file -b "$upstream" | grep -qi 'text'; then
        echo "--- upstream launcher script: ${upstream#"$WORK"/wine-src/}"
        head -c 4000 "$upstream" || true
        echo
        echo "---"
    fi
done < <(find "$WORK/wine-src" -type f -path '*/Contents/MacOS/*' -maxdepth 5)

ditto "$WINE_ROOT" "$RES/wine"
rm -rf "$RES/wine/include" "$RES/wine/share/man"
printf '%s\n%s\n' "$WINE_URL" "sha256:$WINE_SHA256" >"$RES/wine-source.txt"

echo "==> Session app (what the Mac shows while Audition is running)"
# The running Audition is a Wine process, and macOS would call it "wine".
# Three things work against that; CI asks macOS for the name to check them.
#
# 1. A small bundle named like the app, holding a copy of the real loader
#    (bin/wine is only a starter), with a link to ntdll.so beside it. Audition
#    is started through it. On its own this is not enough: Wine starts itself
#    again from lib/wine/x86_64-unix, the real place of ntdll.so, so the
#    program that ends up running is the loader there.
# 2. The launcher sets CFProcessPath to this bundle's executable. macOS's
#    CoreFoundation takes that as the program's own path, so this bundle and
#    its Info.plist count as the running program's.
# 3. A copy of the Info.plist beside the real loader, which CoreFoundation
#    reads for a program that is not inside an app bundle.
#
# The native stub still stays alive as the parent, so microphone requests are
# made for this app and use the text in this app's Info.plist.
SESSION="$RES/AuditionM.app"
SESSION_EXE="$SESSION/Contents/MacOS/AuditionM"
UNIXLIB="$RES/wine/lib/wine/x86_64-unix"
test -f "$UNIXLIB/wine"
test -f "$UNIXLIB/ntdll.so"
mkdir -p "$SESSION/Contents/MacOS" "$SESSION/Contents/Resources"
cp "$UNIXLIB/wine" "$SESSION_EXE"
ln -s ../../../wine/lib/wine/x86_64-unix/ntdll.so "$SESSION/Contents/MacOS/ntdll.so"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@BUILD@/$BUILD/g" -e "s/@EXECUTABLE@/AuditionM/g"     "$SRC/SessionInfo.plist" >"$SESSION/Contents/Info.plist"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@BUILD@/$BUILD/g" -e "s/@EXECUTABLE@/wine/g"     "$SRC/SessionInfo.plist" >"$UNIXLIB/Info.plist"
plutil -lint "$SESSION/Contents/Info.plist"
plutil -lint "$UNIXLIB/Info.plist"
printf 'APPL????' >"$SESSION/Contents/PkgInfo"
test -f "$SESSION/Contents/MacOS/ntdll.so"
echo "    real loader: $(file -b "$SESSION_EXE" | head -n 1)"
{
    otool -P "$RES/wine/bin/wine" || true
} >"$WORK/loader-info.txt" 2>/dev/null
echo "    embedded settings in the loader: $(grep -c '<key>' "$WORK/loader-info.txt" || true) keys"
grep '<key>' "$WORK/loader-info.txt" | sed 's/^[[:space:]]*/      /' || true

echo "==> Assembling the app"
sed "s/@VERSION@/$VERSION/g" "$SRC/launcher.sh" >"$RES/launcher.sh"
chmod 755 "$RES/launcher.sh"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@BUILD@/$BUILD/g" "$SRC/Info.plist" >"$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"
printf 'APPL????' >"$APP/Contents/PkgInfo"
cc -O2 -Wall -Wextra -fobjc-arc -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
    -framework Foundation -framework AVFoundation -framework CoreAudio \
    -o "$APP/Contents/MacOS/Audition15" "$SRC/stub.m"
bash -n "$RES/launcher.sh"

echo "==> Plugin bridge"
# The stand-in is a 32-bit Windows DLL of our own, so it needs a Windows compiler.
if ! command -v i686-w64-mingw32-gcc >/dev/null 2>&1; then
    if command -v brew >/dev/null 2>&1; then
        brew install mingw-w64
    else
        echo "error: i686-w64-mingw32-gcc is needed to build the plugin bridge (brew install mingw-w64)"
        exit 1
    fi
fi
mkdir -p "$RES/bridge"
clang -O2 -Wall -Wextra -fobjc-arc -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
    -framework Foundation -framework Cocoa -framework AudioToolbox -framework AudioUnit -framework CoreAudio -framework CoreAudioKit \
    -o "$RES/bridge/aubridge-host" "$ROOT/bridge/mac/aubridge_host.m"
i686-w64-mingw32-gcc -O2 -Wall -Wextra -shared -static-libgcc \
    -o "$RES/bridge/aubridge.dll" "$ROOT/bridge/win/bridge_stub.c" "$ROOT/bridge/win/bridge_stub.def" -lws2_32 -lgdi32
echo "    helper   : $(file -b "$RES/bridge/aubridge-host" | head -n 1)"
echo "    stand-in : $(file -b "$RES/bridge/aubridge.dll")"

echo "==> In-app shim (menus in the Mac menu bar, title bar colour)"
# Three small programs of our own:
#   auditionm.dll        32-bit Windows library that runs inside Audition
#   auditionm.so         its Mac half, placed beside Wine's own libraries
#   auditionm-start.exe  starts Audition and has it load the library
PE_LIB="$RES/wine/lib/wine/i386-windows"
test -d "$PE_LIB"
mkdir -p "$RES/shim"
i686-w64-mingw32-gcc -O2 -Wall -Wextra -shared -static-libgcc \
    -o "$WORK/auditionm.dll" "$ROOT/shim/win/shim.c" "$ROOT/shim/win/menutext.c" "$ROOT/shim/win/redirect.c" \
    "$ROOT/shim/win/openfile.c" "$ROOT/shim/win/popup.c" "$ROOT/shim/win/arrivals.c" -luser32 -lgdi32
i686-w64-mingw32-gcc -O2 -Wall -Wextra -municode -mwindows -static-libgcc \
    -o "$RES/shim/auditionm-start.exe" "$ROOT/shim/win/start.c"
clang -O2 -Wall -Wextra -fobjc-arc -arch x86_64 -mmacosx-version-min=10.15 -dynamiclib \
    -framework Cocoa -o "$UNIXLIB/auditionm.so" "$ROOT/shim/mac/shim_unix.m"
# Wine lets a Windows library call into a Mac half only if the library carries
# Wine's own marker: this text, straight after the 64-byte header every Windows
# program begins with. Check there is room for it before writing.
PE_OFFSET="$(od -An -t u4 -j 60 -N 4 "$WORK/auditionm.dll" | tr -d ' ')"
if [ "${PE_OFFSET:-0}" -lt 96 ]; then
    echo "error: no room for Wine's marker in auditionm.dll (program header at ${PE_OFFSET:-?})"
    exit 1
fi
printf 'Wine builtin DLL' | dd of="$WORK/auditionm.dll" bs=1 seek=64 conv=notrunc 2>/dev/null
dd if=/dev/zero of="$WORK/auditionm.dll" bs=1 seek=80 count=16 conv=notrunc 2>/dev/null
cp "$WORK/auditionm.dll" "$PE_LIB/auditionm.dll"
echo "    library  : $(file -b "$PE_LIB/auditionm.dll")"
echo "    marker   : $(dd if="$PE_LIB/auditionm.dll" bs=1 skip=64 count=16 2>/dev/null)"
echo "    Mac half : $(file -b "$UNIXLIB/auditionm.so" | head -n 1)"
echo "    starter  : $(file -b "$RES/shim/auditionm-start.exe")"
nm -gU "$UNIXLIB/auditionm.so" | grep -c '__wine_unix_call' | sed 's/^/    entry tables exported: /'

echo "==> Icon"
# Two forms of the same icon, the speaker on a plain tile:
#
#  - mac/AppIcon.icon, the layered form macOS 26 understands. The system draws
#    it itself, so it follows light and dark mode and the clear and tinted
#    looks. It is compiled into Assets.car by Xcode's actool, which also
#    writes a plain AppIcon.icns from it.
#  - mac/AppIcon-1024.png, one finished picture (light look), for systems
#    before macOS 26 and for when actool cannot compile the layered form.
#
# actool can report success without having made anything, so what counts is
# whether Assets.car exists afterwards.
ICON_OUT="$WORK/icon-out"
mkdir -p "$ICON_OUT"
DYNAMIC_ICON=0
if [ -d "$SRC/AppIcon.icon" ] && xcrun --find actool >/dev/null 2>&1; then
    echo "    Xcode    : $(xcodebuild -version 2>/dev/null | tr '\n' ' ')"
    xcrun actool "$SRC/AppIcon.icon" --compile "$ICON_OUT" --app-icon AppIcon \
        --platform macosx --target-device mac --minimum-deployment-target 11.0 \
        --output-partial-info-plist "$ICON_OUT/partial.plist" \
        --output-format human-readable-text --notices --warnings --errors 2>&1 | sed 's/^/    actool: /' || true
    if [ -f "$ICON_OUT/Assets.car" ]; then
        DYNAMIC_ICON=1
        echo "    layered icon compiled: $(ls "$ICON_OUT" | tr '\n' ' ')"
        # Which looks ended up in it (light, dark, tinted).
        xcrun assetutil --info "$ICON_OUT/Assets.car" 2>/dev/null |
            grep -E '"(Appearance|Name|RenditionName)"' | sort | uniq -c | sed 's/^/    /' | head -n 24 || true
    else
        echo "    warning: actool made no Assets.car; using the single-picture icon only"
    fi
else
    echo "    no layered icon source or no actool; using the single-picture icon only"
fi
# A release must carry the layered icon. Building one on a machine whose Xcode
# cannot make it (before Xcode 26) would quietly ship the plain picture.
if [ "${REQUIRE_LAYERED_ICON:-0}" = "1" ] && [ "$DYNAMIC_ICON" != "1" ]; then
    echo "error: this build must carry the layered icon, and this machine's Xcode could not make it" >&2
    exit 1
fi

# Pictures of every look, drawn by Apple's own icon tool, for a person to
# check: what the Dock will show in light, dark, clear and tinted. The tool has
# been asked in two ways over its versions; try both. Never a reason to fail.
ICTOOL="$(dirname "$(xcode-select -p 2>/dev/null || echo /nowhere/Developer)")/Applications/Icon Composer.app/Contents/Executables/ictool"
PREVIEWS="$WORK/icon-previews"
rm -rf "$PREVIEWS"
if [ -d "$SRC/AppIcon.icon" ] && [ -x "$ICTOOL" ]; then
    mkdir -p "$PREVIEWS"
    : >"$WORK/ictool.log"
    for look in Default Dark ClearLight ClearDark TintedLight TintedDark; do
        old_name="$look"
        [ "$look" = "Default" ] && old_name="Light"
        perl -e 'alarm 40; exec @ARGV' "$ICTOOL" "$SRC/AppIcon.icon" --export-image --output-file "$PREVIEWS/$look.png" \
            --platform macOS --rendition "$look" --width 256 --height 256 --scale 2 >>"$WORK/ictool.log" 2>&1 ||
            perl -e 'alarm 40; exec @ARGV' "$ICTOOL" "$SRC/AppIcon.icon" --export-preview macOS "$old_name" 256 256 2 \
                "$PREVIEWS/$look.png" >>"$WORK/ictool.log" 2>&1 || true
    done
    echo "    looks drawn by Apple's icon tool: $(ls "$PREVIEWS" 2>/dev/null | tr '\n' ' ')"
    if [ -z "$(ls "$PREVIEWS" 2>/dev/null)" ]; then
        echo "    the icon tool drew nothing; what it said:"
        head -n 12 "$WORK/ictool.log" | sed 's/^/      /'
        perl -e 'alarm 20; exec @ARGV' "$ICTOOL" --help 2>&1 | head -n 40 | sed 's/^/      help: /' || true
    fi
else
    echo "    (this Xcode has no icon tool; no pictures of the looks)"
fi

if [ -f "$ICON_OUT/AppIcon.icns" ]; then
    cp "$ICON_OUT/AppIcon.icns" "$RES/AppIcon.icns"
else
    if [ -f "$SRC/AppIcon-1024.png" ]; then
        cp "$SRC/AppIcon-1024.png" "$WORK/icon-1024.png"
    else
        python3 "$SRC/make_icon.py" "$WORK/icon-1024.png" || true
    fi
    if [ -f "$WORK/icon-1024.png" ]; then
        ICONSET="$WORK/AppIcon.iconset"
        mkdir -p "$ICONSET"
        for size in 16 32 128 256 512; do
            double=$((size * 2))
            sips -z "$size" "$size" "$WORK/icon-1024.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
            sips -z "$double" "$double" "$WORK/icon-1024.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
        done
        iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
    else
        echo "warning: icon was not generated; the app will use the generic icon"
    fi
fi
if [ -f "$RES/AppIcon.icns" ]; then
    cp "$RES/AppIcon.icns" "$SESSION/Contents/Resources/AppIcon.icns"
fi
if [ "$DYNAMIC_ICON" = "1" ]; then
    # The running Audition belongs to the session app, so both carry the icon.
    cp "$ICON_OUT/Assets.car" "$RES/Assets.car"
    cp "$ICON_OUT/Assets.car" "$SESSION/Contents/Resources/Assets.car"
    for plist in "$APP/Contents/Info.plist" "$SESSION/Contents/Info.plist"; do
        plutil -insert CFBundleIconName -string AppIcon "$plist"
        plutil -lint "$plist" >/dev/null
    done
fi

echo "==> Signing (ad hoc, for this Mac's own use; not notarized)"
xattr -cr "$APP"
# The session app is sealed as part of this app's resources. It is not signed
# as a bundle of its own, because its link to the shared Wine libraries points
# outside it, which a bundle signature does not allow.
if codesign --force --sign - "$APP" 2>"$WORK/codesign.log"; then
    codesign --verify --verbose=2 "$APP" 2>&1 | sed 's/^/    /' || true
else
    echo "warning: the bundle could not be sealed; it still runs once quarantine is cleared"
    sed 's/^/    /' "$WORK/codesign.log" || true
fi

echo "==> Packaging"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
echo "    app size : $(du -sh "$APP" | cut -f1)"
echo "    zip size : $(du -sh "$ZIP" | cut -f1)"
echo "    sha256   : $(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
echo "Done: $ZIP"
