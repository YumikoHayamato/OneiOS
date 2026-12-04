#!/bin/bash
# scripts/images-consolidated.sh [parity|new|both]: the crosvm Images of the consolidated kernel (the one series of
# kernel/patches/oneios-hosted/README.md, "One series": take22-25's kernel + the installer's 0093-0095 + 0092, 0096, 0097),
# with take25's loader options and boot arguments written down HERE, so that an Image made by hand cannot drop them again
# (the installer's Images of 2026-12-01..03 were made with the bare loader line and lost every one of them: the screen
# recording, the buttons, the microphone, the prewarm, the jobs lists, the identity groups, the jetsam product).
#
# Two sets from the SAME kernel, one Image a RAM size (PREFIX-RAM.img, what ~/.claude/skills/oneios-boot/boot-next.sh
# and `oneios-tool phone vm-boot --image ... --image-larger ...` take):
#   parity  kernel-consolidated-parity-RAM.img: EXACTLY take25's options and arguments (scripts/take24/images.sh, which
#           take25 used unchanged), plus --trust-inbox, and the new patches switched OFF where they have a switch:
#             oneios-dyld-rw-data-const=0   0092 (dyld's __DATA_CONST copy-on-write)
#             oneios-wired-log=0            0096's oneios-wired: / oneios-pressure-notes: lines
#             oneios-pressure-big=0         0096's order of the pressure notes (XNU's own)
#             oneios-disable-jobs=...       take25's own three labels: a list given replaces 0097's default, so lskdd and
#                                           lskdP7d run as in take25
#           (0096's oneios-gpu-large: line has no switch: it is one more line of the GPU memory report.)
#           oneios-addon-services=1 is take25's too, and this kernel needs it: 0090 routes the addon's services (appreg,
#           yumi-installer, oslog) only with it.
#   new     kernel-consolidated-new-RAM.img: parity with the new patches on: 0092 and 0096 by their defaults (wired lines
#           every 30 s, oneios-pressure-big=512), 0097's two more labels (lskdd, lskdP7d) in the list, and
#           oneios_native_impacts=1 (drivers/haptics: short taps as the motor's own clicks; the host half is vm-boot's
#           --haptic-native, boot-next.sh ONEIOS_HAPTIC_NATIVE=1; without it the guest falls back by itself).
#           Not in it: upstream's realtime audio engines (d2f0b46c), not ported to this tree.
#
# The paths are variables (defaults in brackets; C is the folder everything of this build lives in):
#   C            [out/consolidated]
#   KC           the kernel collection [C/kernel/kernel.kc], with KC.hashes beside it
#   SET          the image set the Images are made from [C/set/24A446]. Made here when it is not there, as a copy of
#   SET_FROM     an existing set (its disk images may be links; never changed), with KC put in as kernel.kc
#   ADDON        ---- PLACEHOLDER: the Metal parity addon (agent/metal2's CI artifact, *.gpuaddon). Given, it becomes
#   OWNER_TRUST       SET/kernel.kc.gpuaddon, and OWNER_TRUST (the owner-trust.json made with THAT addon: its CDHashes)
#                     becomes SET/overlay/userland/owner-trust.json. The two go together: an addon whose CDHashes the
#                     trust list lacks is not run. Not given: the set's own pair is used, whatever SET_FROM had.
#   MANIFEST     the phone's manifest.json after staging (see the end of this script's output) [the set's own]
#   INBOX        --trust-inbox: the folder of Yumi Installer's trust files (one JSON an installed app); "-" for none
#   PRIME        the shader priming list [scripts/take22/primelist.min]
#   IDT          the decoded device tree of the iPhone18,2 [out/kernel-inputs/24A446/devicetree.bin]
#   OUT          [C/images]
#   RAMS         ["4096 4608 5120 5632"]
#   ARGS_EXTRA   more boot arguments for every Image (an A/B test), after the ones above
# Options that make OTHER Images (their names say so; the default ones are not touched), none of them proven on the phone:
#   VM_SCREEN=WxH  the screen the VM scans out [720x1560: half the panel's 1440x3120 in each direction, for the battery]. The
#   VM_SCALE=2|3 display helper fits any size to the panel and the touch is the panel's whole surface, so only the picture's
#                sharpness, the GPU's work and memory change. VM_SCALE is iOS's points-to-pixels factor [3 for any other size,
#                2 for 720x1560]: 1080x2340 at 3 keeps today's 360x780-point layout (every app looks the same, three times
#                the pixels of the default two); 1440x3120 at 3 is the panel's own pixels with a 480x1040-point layout (a
#                larger screen to iOS: more on it, smaller text); the loader takes 2 or 3 only. Names: PREFIX-WxH-RAM.img
#                (kernel-consolidated-new-1080x2340-5120.img). Cost: backboardd's framebuffers and every full-screen layer
#                grow with the pixels (2.25 times at 1080x2340, 4 at 1440x3120), so more GPU memory and work, more heat; a
#                scale other than 2 is outside the baseline's image.args.base (offline-legacy-unit-scale=2): boot-next.sh
#                takes it with ONEIOS_BASELINE_WAIVE="image.args.base=SCREEN WxH scale N, a test".
#   MEDIA=1      the hardware video decoder (xnuloader-crosvm --media: /arm-io/virtio-media-0, crosvm's media_host pool,
#                the codec archive started; MEDIA_MIB=N for the pool [192], out of the VM's RAM). Names: PREFIX-media-RAM.img.
#                Booted with boot-next.sh ONEIOS_VIDEO_DECODER=1 (vm-boot --video-decoder); without it the pool is there
#                and iOS decodes in software, as before.
#   MEDIA_ENCODER=1 (with MEDIA=1) the hardware video encoder too (--media-encoder: /arm-io/virtio-media-1; screen
#                recording, VTCompressionSession, CMPhoto's HEIC tiles on the phone's encoders). Names: PREFIX-mediaenc-RAM.img.
#                Booted with ONEIOS_VIDEO_DECODER=1 ONEIOS_VIDEO_ENCODER=1. REC_HEVC=1 also leaves ReplayKit/recordingHEVC out
#                of oneios-feature-off (HDR stays off: crosvm's encoder takes 8-bit pictures); outside the baseline's
#                image.args.oneios-feature-off: ONEIOS_BASELINE_WAIVE="image.args.oneios-feature-off=HEVC recording test".
# Nothing here talks to the phone. The script ends with the commands that stage the set on it.
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
WHICH=${1:-both}
case $WHICH in parity|new|both) ;; *) echo "usage: $0 [parity|new|both]" >&2; exit 2 ;; esac
# the loader of this checkout, made again when its sources changed since it was built (one left from an older checkout
# lacks the newer options: --media-encoder, 2026-12-04); L=FILE: that binary as it is
if [ -z "${L:-}" ]; then L=$R/runtime/loader/build/host/xnuloader-crosvm; make -s --no-print-directory -C "$R/runtime/loader" build/host/xnuloader-crosvm; fi
[ -x "$L" ] || { echo "images-consolidated: no loader $L" >&2; exit 1; }
C=${C:-$R/out/consolidated}
KC=${KC:-$C/kernel/kernel.kc}
SET=${SET:-$C/set/24A446}
PRIME=${PRIME:-$R/scripts/take22/primelist.min}
IDT=${IDT:-$R/out/kernel-inputs/24A446/devicetree.bin}
OUT=${OUT:-$C/images}
INBOX=${INBOX:-}
die() { echo "images-consolidated: $*" >&2; exit 1; }
# the installer's test folder holds the Images and the set the phone runs today: never written from here
for p in "$C" "$SET" "$OUT"; do case $(realpath -m "$p")/ in */appinst-test/*) die "$p is under appinst-test: choose another folder" ;; esac; done
[ -f "$KC" ] && [ -f "$KC.hashes" ] || die "no kernel collection $KC (and $KC.hashes)"
[ -f "$PRIME" ] || die "no priming list $PRIME"
[ -f "$IDT" ] || die "no device tree $IDT (IDT=...)"
[ -n "$INBOX" ] || die "INBOX=DIR (the trust inbox, --trust-inbox), or INBOX=- for none"
[ "$INBOX" = - ] || [ -d "$INBOX" ] || die "no trust inbox $INBOX"
[ -z "${ADDON:-}" ] || [ -n "${OWNER_TRUST:-}" ] || die "ADDON without OWNER_TRUST: the trust list made with that addon goes with it"
[ -z "${OWNER_TRUST:-}" ] || [ -n "${ADDON:-}" ] || die "OWNER_TRUST without ADDON"

# ---- the image set ----
if [ ! -d "$SET" ]; then
  [ -n "${SET_FROM:-}" ] && [ -f "$SET_FROM/manifest.json" ] || die "no set $SET: SET_FROM=an existing set (with manifest.json) to copy"
  mkdir -p "$(dirname "$SET")"
  cp -a "$SET_FROM" "$SET"
  echo "set: $SET, a copy of $SET_FROM"
fi
put() { cmp -s "$1" "$2" || { rm -f "$2"; cp "$1" "$2"; echo "set: $(basename "$2") <- $1"; }; }
put "$KC" "$SET/kernel.kc"
put "$KC.hashes" "$SET/kernel.kc.hashes"
# ---- PLACEHOLDER STEP: the Metal parity addon and its trust list (ADDON=, OWNER_TRUST=) ----
if [ -n "${ADDON:-}" ]; then
  [ "$(head -c 8 "$ADDON")" = NGPUADD2 ] || die "$ADDON is not a GPU addon (NGPUADD2)"
  put "$ADDON" "$SET/kernel.kc.gpuaddon"
  put "$OWNER_TRUST" "$SET/overlay/userland/owner-trust.json"
fi
[ -z "${MANIFEST:-}" ] || put "$MANIFEST" "$SET/manifest.json"
[ -f "$SET/kernel.kc.gpuaddon" ] && [ -f "$SET/overlay/userland/owner-trust.json" ] || die "$SET has no kernel.kc.gpuaddon or no overlay/userland/owner-trust.json"

# ---- the loader's options and the boot arguments: take25's (scripts/take24/images.sh), word for word ----
T18ARGS="oneios-data-wait=1800 oneios-hid-buttons-builtin=1 oneios-button-haptics=1 oneios-audio-mic=1 oneios-audio-mic-selftest=3 oneios-gpu-stages=1 oneios-hid-queue-kib=256 oneios-feature-off=CoreLocation/CLAutoCohort,ReplayKit/recordingHEVC,ReplayKit/recordingHDR"
JOBS="oneios-enable-jobs=com.apple.analyticsd,com.apple.navd,com.apple.duetexpertd,com.apple.email.maild"
ALL="oneios-prewarm=1 oneios-prewarm-max=2048 oneios-screenrec=1 oneios-addon-services=1"
T23ARGS="oneios-disable-jobs=com.apple.accessibility.axassetsd,com.apple.aonsensed,com.apple.prngseedd"
TAKE25="$T18ARGS $JOBS $ALL $T23ARGS"
# what the two sets add to take25's arguments
PARITY=" oneios-dyld-rw-data-const=0 oneios-wired-log=0 oneios-pressure-big=0"
NEW=",com.apple.lskdd,com.apple.lskdP7d oneios_native_impacts=1"     # the comma: the labels join oneios-disable-jobs
# (VM_SCREEN, not DISPLAY: a desktop session's DISPLAY=:0 is in every terminal's environment)
SCREEN=${VM_SCREEN:-720x1560}
case $SCREEN in [0-9]*x[0-9]*) ;; *) die "VM_SCREEN=WxH (720x1560, 1080x2340, 1440x3120)" ;; esac
if [ "$SCREEN" = 720x1560 ]; then SCREEN_SCALE=${VM_SCALE:-2}; else SCREEN_SCALE=${VM_SCALE:-3}; fi
case $SCREEN_SCALE in 2|3) ;; *) die "VM_SCALE=2 or 3 (the loader takes no other)" ;; esac
VARIANT=""
[ "$SCREEN" = 720x1560 ] || VARIANT="-$SCREEN"
# a scale other than the size's own default is in the name too (720x1560 at 3: PREFIX-720x1560-x3-RAM.img)
if { [ "$SCREEN" = 720x1560 ] && [ "$SCREEN_SCALE" != 2 ]; } || { [ "$SCREEN" != 720x1560 ] && [ "$SCREEN_SCALE" != 3 ]; }; then
  VARIANT="-$SCREEN-x$SCREEN_SCALE"
fi
media=()
if [ "${MEDIA:-}" = 1 ]; then
  media=(--media --media-mib "${MEDIA_MIB:-192}")
  if [ "${MEDIA_ENCODER:-}" = 1 ]; then media+=(--media-encoder); VARIANT="$VARIANT-mediaenc"; else VARIANT="$VARIANT-media"; fi
elif [ -n "${MEDIA_ENCODER:-}${MEDIA_MIB:-}" ]; then die "MEDIA_ENCODER and MEDIA_MIB go with MEDIA=1"
fi
if [ "${REC_HEVC:-}" = 1 ]; then
  [ "${MEDIA_ENCODER:-}" = 1 ] || die "REC_HEVC=1 goes with MEDIA=1 MEDIA_ENCODER=1 (HEVC recording on the CPU is what it was turned off for)"
  TAKE25=${TAKE25/,ReplayKit\/recordingHEVC/}
  VARIANT="$VARIANT-hevc"
fi
base=(--jetsam-product V54 --swiotlb 32 --cpus 6 --display "$SCREEN" --scale "$SCREEN_SCALE" --hz 120 --shared-ram --gpu-scanout
      --audio --wifi --bridge --prime-list "$PRIME" ${media[@]+"${media[@]}"})
IDENT=(--identity-tree "$IDT" --identity-groups artwork,memclass --identity-omit graphics-featureset-class,graphics-featureset-fallbacks --display-gamut sRGB)
inbox=(); [ "$INBOX" = - ] || inbox=(--trust-inbox "$INBOX")
mkdir -p "$OUT"
make_img() { local name=$1 ram=$2 args=$3
  rm -f "$OUT/$name" "$OUT/$name.adt" "$OUT/$name.disks"
  "$L" "$SET/kernel.kc" "$OUT/$name" --ram-mib "$ram" --image "$SET" --gpu-addon "$SET/kernel.kc.gpuaddon" ${inbox[@]+"${inbox[@]}"} \
      "${base[@]}" "${IDENT[@]}" --args-add "$TAKE25$args${ARGS_EXTRA:+ $ARGS_EXTRA}" > "$OUT/$name.log" 2>&1 \
    || { tail -5 "$OUT/$name.log" >&2; die "$name: the loader failed ($OUT/$name.log)"; }
  local line; line=$(grep -a -m1 "boot args: " "$OUT/$name.log" | sed "s/^.*boot args: *//")
  # XNU's boot line holds 1024 bytes with its end: a longer one would be cut without a word
  [ ${#line} -lt 1023 ] || die "$name: the boot arguments are ${#line} bytes, 1023 or more"
  echo "$name: boot args (${#line} bytes): $line"
  grep -a -i -m1 "trust caches" "$OUT/$name.log" | sed "s/^ */$name: /" || true
}
for set in parity new; do
  [ "$WHICH" = both ] || [ "$WHICH" = "$set" ] || continue
  case $set in parity) add=$PARITY ;; new) add=$NEW ;; esac
  for ram in ${RAMS:-4096 4608 5120 5632}; do make_img "kernel-consolidated-$set$VARIANT-$ram.img" "$ram" "$add"; done
done
(cd "$OUT" && sha256sum kernel-consolidated-*.img > SHA256SUMS)
(cd "$SET" && sha256sum kernel.kc kernel.kc.hashes kernel.kc.gpuaddon overlay/userland/owner-trust.json manifest.json > "$C/SET-SHA256SUMS")
echo "sha256: $OUT/SHA256SUMS (the Images), $C/SET-SHA256SUMS (the set's kernel, addon, trust list, manifest)"

# ---- the files to stage, gathered (on this PC only) ----
STAGE=$C/stage
rm -rf "${STAGE:?}"; mkdir -p "$STAGE/overlay/userland"
cp "$SET/kernel.kc" "$SET/kernel.kc.hashes" "$SET/kernel.kc.gpuaddon" "$STAGE/"
cp "$SET/overlay/userland/owner-trust.json" "$SET/overlay/userland/xnuhost.conf" "$STAGE/overlay/userland/"
cat <<EOF

NEXT, by hand, with the phone connected and rooted (this script ran nothing on it). TOOL = an oneios-tool:
  1. the set's changed files onto the phone, and the phone's manifest made again:
       TOOL phone manifest $STAGE --stage
       TOOL phone image-check        # must say: manifest.json and the 23 files it lists agree
  2. the phone's manifest back into the set, and the Images again (they are made against the set's manifest.json):
       adb exec-out 'su -c "cat /data/local/tmp/oneios/image/manifest.json"' > $C/manifest-phone.json
       MANIFEST=$C/manifest-phone.json $0 $WHICH      # with the same variables as this run
  3. boot: PREFIX = $OUT/kernel-consolidated-parity$VARIANT or $OUT/kernel-consolidated-new$VARIANT
  With another addon (the Metal parity build): ADDON=FILE.gpuaddon OWNER_TRUST=ITS-owner-trust.json $0, then 1 to 3.
EOF
