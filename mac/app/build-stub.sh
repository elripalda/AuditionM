#!/bin/bash
# Compiles the app's native part (Contents/MacOS/Audition15) and puts the
# pictures it draws with into Contents/Resources/ui.
#
# usage: bash mac/app/build-stub.sh path/to/AuditionM.app
set -euo pipefail

APP="${1:?usage: build-stub.sh path/to/AuditionM.app}"
HERE="$(cd "$(dirname "$0")" && pwd -P)"
ROOT="$(cd "$HERE/../.." && pwd -P)"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/ui"

FLAGS=(-O2 -Wall -Wextra -ferror-limit=0 -fobjc-arc -mmacosx-version-min=11.0)

# Check every file first, so one run shows everything that is wrong.
failed=0
for source in "$HERE"/*.m; do
    cc -fsyntax-only "${FLAGS[@]}" -arch arm64 "$source" || failed=1
done
if [ "$failed" != "0" ]; then
    echo "error: the native part did not compile" >&2
    exit 1
fi

cc "${FLAGS[@]}" -arch arm64 -arch x86_64 \
    -framework Cocoa -framework QuartzCore -framework CoreGraphics -framework CoreImage \
    -framework AVFoundation -framework CoreAudio \
    -o "$APP/Contents/MacOS/Audition15" "$HERE"/*.m

# The waveform and the serif wordmark are pictures; the speaker is the one
# kept with the project's other artwork.
cp "$ROOT"/mac/assets/*.png "$APP/Contents/Resources/ui/"
cp "$ROOT/docs/brand/speaker.png" "$APP/Contents/Resources/ui/speaker.png"
