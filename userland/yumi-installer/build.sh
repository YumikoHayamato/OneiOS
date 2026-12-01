#!/bin/bash
# Build Yumi Installer, OneiOS's on-device .ipa installer, for the iOS 27 guest (arm64e), signed ad hoc with 4 KiB
# signature pages like userland/helpers and userland/apps. See README.md.
#
#   userland/yumi-installer/build.sh [OUT_DIR]        default out/userland/yumi-installer (git-ignored)
#
# Output in OUT_DIR:
#   YumiInstaller.app     the app on the Home Screen (app/): picks the .ipa, talks to the engine
#   yumi-installerd       the engine (install / finalize / daemon); it serves only the app's CDHash, built in here
#   services.d/           its oneios-init services (yumi-installer: the daemon, yumi-installer-finalize: at boot)
#   cdhashes.txt          one line per Mach-O: <cdhash> <arch> pages=4096 <identifier> <file>
# The app is signed first: its CDHash is the engine's YI_CLIENT_CDHASH, so a rebuilt app needs the engine rebuilt too
# (this script always builds both).
#
# Toolchain: scripts/ios (docs/building.md section 9): ios-clang, then ios-sign.py. arm64e because iOS 27 kills arm64
# platform binaries at exec.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
TARGET=${ONEIOS_IOS_TARGET:-arm64e-apple-ios27.0}
WARN=(-O2 -Wall -Wextra -Wno-unused-parameter)
OUT=${1:-$REPO/out/userland/yumi-installer}
mkdir -p "$OUT"

. "$REPO/scripts/ios/env.sh"
cc_c()  { "$IOS_DIR/ios-clang" -target "$TARGET" -std=c11 "${WARN[@]}" "$@"; }
cc_m()  { "$IOS_DIR/ios-clang" -target "$TARGET" -fobjc-arc "${WARN[@]}" "$@"; }
echo "yumi-installer: SDK $IOS_SDK_VERSION ($IOS_SDK); stubs $([ -f "$IOS_TBD/usr/lib/libSystem.B.tbd" ] && echo "$IOS_TBD" || echo "the SDK's own"); $("$IOS_CLANG" --version | head -1)"

# ---- the app --------------------------------------------------------------------------------------------------------
icon() {  # icon OUT.png SIZE: a pink tile with a white down arrow over a tray (a plain PNG, no asset catalog)
  python3 -I - "$@" <<'PY'
import struct, sys, zlib
out, size = sys.argv[1], int(sys.argv[2])
top, bottom = (236, 92, 158), (150, 70, 210)
rows = []
for y in range(size):
    row = bytearray([0])
    t = y / (size - 1)
    for x in range(size):
        c = [int(top[i] + (bottom[i] - top[i]) * t) for i in range(3)]
        u, v = x / size, y / size
        shaft = 0.44 < u < 0.56 and 0.20 < v < 0.58
        head = 0.58 <= v < 0.76 and abs(u - 0.5) < (0.76 - v) * 1.15
        tray = 0.80 < v < 0.86 and 0.24 < u < 0.76
        if shaft or head or tray:
            c = [255, 255, 255]
        row += bytes(c)
    rows.append(bytes(row))
def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', size, size, 8, 2, 0, 0, 0)) + \
      chunk(b'IDAT', zlib.compress(b''.join(rows), 9)) + chunk(b'IEND', b'')
open(out, 'wb').write(png)
PY
}

APP=$OUT/YumiInstaller.app
APP_ID=com.oneios.yumi-installer
rm -rf "$APP"
mkdir -p "$APP"
cc_m "$HERE/app/main.m" -framework Foundation -framework UIKit -framework QuartzCore -framework UniformTypeIdentifiers -o "$APP/YumiInstaller"
sed "s/@SDK_VERSION@/$IOS_SDK_VERSION/g" "$HERE/app/Info.plist" > "$APP/Info.plist"
printf 'APPL????' > "$APP/PkgInfo"
icon "$APP/AppIcon60x60@2x.png" 120
icon "$APP/AppIcon60x60@3x.png" 180
ENT=$OUT/.ent-app.plist
sed "s/@BUNDLE_ID@/$APP_ID/g" "$HERE/app/entitlements.plist" > "$ENT"
"$IOS_DIR/ios-sign.py" --identifier "$APP_ID" --entitlements "$ENT" "$APP/YumiInstaller" >/dev/null
rm -f "$ENT"
CLIENT=$(python3 -I "$REPO/userland/tweak" cdhash "$APP/YumiInstaller" | awk '{print $1}')
[[ $CLIENT =~ ^[0-9a-f]{40}$ ]] || { echo "build.sh: no CDHash for the app ($CLIENT)" >&2; exit 1; }
echo "yumi-installer: the app's CDHash $CLIENT (the only client the engine serves)"

# ---- the engine -----------------------------------------------------------------------------------------------------
OBJ="$OUT/obj"
mkdir -p "$OBJ"
cc_c -c "$HERE/macho.c"  -o "$OBJ/macho.o"
cc_c -c "$HERE/sign.c"   -o "$OBJ/sign.o"
cc_c -c "$HERE/unzip.c"  -o "$OBJ/unzip.o"
cc_c -c "$HERE/vm.c"     -o "$OBJ/vm.o"
cc_m -c "$HERE/engine.m"   -o "$OBJ/engine.o"
cc_m -c "$HERE/register.m" -o "$OBJ/register.o"
cc_m -c "$HERE/manage.m"   -o "$OBJ/manage.o"
cc_m -DYI_CLIENT_CDHASH="\"$CLIENT\"" -c "$HERE/daemon.m" -o "$OBJ/daemon.o"
# CommonCrypto (CC_SHA256) and LaunchServices (via the ObjC runtime) are in libSystem / resolved at runtime;
# only Foundation and zlib need naming.
"$IOS_DIR/ios-clang" -target "$TARGET" -fobjc-arc \
  "$OBJ"/macho.o "$OBJ"/sign.o "$OBJ"/unzip.o "$OBJ"/vm.o "$OBJ"/engine.o "$OBJ"/register.o "$OBJ"/manage.o "$OBJ"/daemon.o \
  -framework Foundation -lz -o "$OUT/yumi-installerd"
"$IOS_DIR/ios-sign.py" --identifier com.oneios.yumi-installerd --entitlements "$HERE/entitlements.plist" "$OUT/yumi-installerd" >/dev/null

rm -rf "$OUT/services.d"
cp -R "$HERE/services.d" "$OUT/services.d"

# Same reader the image build uses: fails on an unsigned file, and prints arch + page size.
python3 -I "$REPO/userland/tweak" cdhash "$APP/YumiInstaller" "$OUT/yumi-installerd" | sed "s#$OUT/##" | tee "$OUT/cdhashes.txt"
if grep -v -q 'arm64e pages=4096' "$OUT/cdhashes.txt" || [ "$(wc -l < "$OUT/cdhashes.txt")" -ne 2 ]; then
  echo "build.sh: a binary is not arm64e with 4 KiB signature pages (lines above)" >&2; exit 1
fi
# Every library and symbol they use exists in the guest's own iOS 27 (its stubs), when the stubs are there.
if [ -f "$IOS_TBD/usr/lib/libSystem.B.tbd" ]; then
  "$IOS_DIR/macho-check.py" "$APP/YumiInstaller" "$OUT/yumi-installerd" | tee "$OUT/macho-check.txt" || {
    echo "build.sh: macho-check against the guest stubs failed (above); checking against the SDK's stubs" >&2
    "$IOS_DIR/macho-check.py" --sdk "$APP/YumiInstaller" "$OUT/yumi-installerd" | tee "$OUT/macho-check-sdk.txt" \
      || { echo "build.sh: macho-check failed against the SDK too" >&2; exit 1; }
  }
fi
echo "Yumi Installer in $OUT"
