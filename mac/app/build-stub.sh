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

cc -O2 -Wall -Wextra -ferror-limit=0 -fobjc-arc -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
    -framework Cocoa -framework QuartzCore -framework CoreGraphics \
    -framework AVFoundation -framework CoreAudio \
    -o "$APP/Contents/MacOS/Audition15" "$HERE"/*.m

# The waveform and the serif wordmark are pictures; the speaker is the one
# kept with the project's other artwork.
cp "$ROOT"/mac/assets/*.png "$APP/Contents/Resources/ui/"
cp "$ROOT/docs/brand/speaker.png" "$APP/Contents/Resources/ui/speaker.png"
