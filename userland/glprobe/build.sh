#!/bin/bash
# GL Probe (main.m): why OpenGL ES gets no context in the guest. Built like Yumi Installer's app (arm64e, ad hoc, 4 KiB
# signature pages), with the Bench's entitlements (no sandbox, the GPU's user clients by name).
#   userland/glprobe/build.sh [OUT_DIR]      default out/userland/glprobe
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
TARGET=${ONEIOS_IOS_TARGET:-arm64e-apple-ios27.0}
OUT=${1:-$REPO/out/userland/glprobe}
mkdir -p "$OUT"
. "$REPO/scripts/ios/env.sh"
APP=$OUT/GLProbe.app
ID=com.oneios.glprobe
rm -rf "$APP"; mkdir -p "$APP"
"$IOS_DIR/ios-clang" -target "$TARGET" -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations \
  -DGLES_SILENCE_DEPRECATION "$HERE/main.m" \
  -framework Foundation -framework UIKit -framework Metal -framework OpenGLES -framework GLKit -framework CoreImage -framework QuartzCore -framework IOKit -o "$APP/GLProbe"
sed "s/@SDK_VERSION@/$IOS_SDK_VERSION/g" "$HERE/Info.plist" > "$APP/Info.plist"
printf 'APPL????' > "$APP/PkgInfo"
ENT=$OUT/.ent.plist
sed "s/@BUNDLE_ID@/$ID/g" "$HERE/entitlements.plist" > "$ENT"
"$IOS_DIR/ios-sign.py" --identifier "$ID" --entitlements "$ENT" "$APP/GLProbe" >/dev/null
rm -f "$ENT"
python3 -I "$REPO/userland/tweak" cdhash "$APP/GLProbe" | sed "s#$OUT/##" | tee "$OUT/cdhashes.txt"
grep -q 'arm64e pages=4096' "$OUT/cdhashes.txt" || { echo "glprobe: not arm64e with 4 KiB pages" >&2; exit 1; }
echo "GL Probe in $OUT"
