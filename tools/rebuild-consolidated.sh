#!/bin/bash
# rebuild-consolidated.sh: addon + trust list (tools/mk4.py), image set, Images with take25's recipe, and the phone's
# staging, with the no-loss guard (tools/baseline-check.py, docs/baseline.json) in front of the staging.
# Parity = take25 + the gains proven since. A failed check stages nothing, unless --force REASON.
#
#   tools/rebuild-consolidated.sh --plugin PLUGIN --artifact DIR [--kernel DIR] [--name NAME] [--no-stage]
#                                 [--force REASON] [--waive ID=REASON ...]
#
#   --plugin PLUGIN   the Metal plug-in, named (mk4.py --plugin): an NGPUADD2 addon, or `base` for the base addon's
#   --artifact DIR    the installer's CI artifact, unpacked (DIR/yumi-installer, DIR/helpers, DIR/glprobe)
#   --kernel DIR      a folder with kernel.kc and kernel.kc.hashes (and kernel.kc.build.json) to put in the set;
#                     without it the set's kernel stays
#   --name NAME       the outputs' name (default consolidated): OUT/NAME.gpuaddon, OUT/NAME.owner-trust.json,
#                     OUT/kernel-NAME-{RAM}.img, OUT/set-NAME/24A446, OUT/NAME.rebuild.log
#   --no-stage        stop before the phone is touched (no adb): addon, trust list, set and the check; no Images
#                     (the loader needs the manifest that the staging brings back from the phone)
#   --force REASON    stage and build although the check failed; the reason and the missing items go to the log
#   --waive ID=REASON accept one missing item (the checker's --waive), e.g. while no plug-in has both lineages:
#                     --waive 'metal.gles=no plug-in with take24 and OpenGL ES yet'
#
# This machine's paths are variables (nothing of one machine is written here):
#   ONEIOS_WORK        required: the work folder that holds take25/, take19/, appinst-test/
#   ONEIOS_REPO        the checkout whose built tools and inputs are used (default: this script's tree)
#   ONEIOS_LOADER      xnuloader-crosvm          (default ONEIOS_REPO/runtime/loader/build/host/xnuloader-crosvm)
#   ONEIOS_STAGE_TOOL  the oneios-tool that stages (default ONEIOS_REPO/tools/oneios-tool/target/release/oneios-tool)
#   ONEIOS_BOOT_TOOL   the oneios-tool vm-boot will run with  (default ONEIOS_WORK/appinst-test/oneios-tool-restart3)
#   ONEIOS_BASE_ADDON  mk4's --base              (default ONEIOS_WORK/take25/ALL-metal-apps.gpuaddon)
#   ONEIOS_TRUST_BASE  mk4's --trust-base        (default ONEIOS_WORK/take25/ALL-imageset/owner-trust.json)
#   ONEIOS_BASE_SET    the set copied when OUT/set-NAME is not there (default ONEIOS_WORK/appinst-test/set-yumi/24A446)
#   ONEIOS_OUT         where the outputs go      (default ONEIOS_WORK/appinst-test)
#   ONEIOS_INBOX       --trust-inbox folder      (default ONEIOS_WORK/appinst-test/inbox-boot2; left out when absent)
#   ONEIOS_PRIME       --prime-list file         (default ONEIOS_REPO/out/userland/prime/NativeAdrenoMetal.primelist.min,
#                                                 then this tree's scripts/take22/primelist.min)
#   ONEIOS_IDT         --identity-tree file      (default ONEIOS_REPO/out/kernel-inputs/24A446/devicetree.bin)
#   RAMS               the Images' sizes in MiB  (default "4608 5120 5632")
set -euo pipefail
TREE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
: "${ONEIOS_WORK:?set ONEIOS_WORK to the work folder (the one that holds take25/, take19/, appinst-test/)}"
export ONEIOS_REPO=${ONEIOS_REPO:-$TREE}
PLUGIN=; ARTIFACT=; KDIR=; NAME=consolidated; STAGE=1; FORCE=; WAIVE=()
while [ $# -gt 0 ]; do
  case $1 in
    --plugin) PLUGIN=${2:?}; shift 2 ;;
    --artifact) ARTIFACT=${2:?}; shift 2 ;;
    --kernel) KDIR=${2:?}; shift 2 ;;
    --name) NAME=${2:?}; shift 2 ;;
    --no-stage) STAGE=0; shift ;;
    --force) FORCE=${2:?--force needs its reason in words}; shift 2 ;;
    --waive) WAIVE+=(--waive "${2:?}"); shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "rebuild-consolidated: unknown argument $1 (-h)" >&2; exit 2 ;;
  esac
done
[ -n "$PLUGIN" ] && [ -n "$ARTIFACT" ] || { echo "rebuild-consolidated: --plugin and --artifact are required (-h)" >&2; exit 2; }
[ -z "$FORCE" ] || [ ${#FORCE} -ge 8 ] || { echo "rebuild-consolidated: --force needs its reason in words" >&2; exit 2; }

CHECK=${ONEIOS_BASELINE_CHECK:-$TREE/tools/baseline-check.py}
L=${ONEIOS_LOADER:-$ONEIOS_REPO/runtime/loader/build/host/xnuloader-crosvm}
T=${ONEIOS_STAGE_TOOL:-$ONEIOS_REPO/tools/oneios-tool/target/release/oneios-tool}
BT=${ONEIOS_BOOT_TOOL:-$ONEIOS_WORK/appinst-test/oneios-tool-restart3}
BASE_ADDON=${ONEIOS_BASE_ADDON:-$ONEIOS_WORK/take25/ALL-metal-apps.gpuaddon}
TRUST_BASE=${ONEIOS_TRUST_BASE:-$ONEIOS_WORK/take25/ALL-imageset/owner-trust.json}
BASE_SET=${ONEIOS_BASE_SET:-$ONEIOS_WORK/appinst-test/set-yumi/24A446}
OUT=${ONEIOS_OUT:-$ONEIOS_WORK/appinst-test}
INBOX=${ONEIOS_INBOX:-$ONEIOS_WORK/appinst-test/inbox-boot2}
PRIME=${ONEIOS_PRIME:-$ONEIOS_REPO/out/userland/prime/NativeAdrenoMetal.primelist.min}
[ -f "$PRIME" ] || PRIME=$TREE/scripts/take22/primelist.min
IDT=${ONEIOS_IDT:-$ONEIOS_REPO/out/kernel-inputs/24A446/devicetree.bin}
RAMS=${RAMS:-4608 5120 5632}
S=$OUT/set-$NAME/24A446; ADDON=$OUT/$NAME.gpuaddon; TRUST=$OUT/$NAME.owner-trust.json; LOG=$OUT/$NAME.rebuild.log
mkdir -p "$OUT"
log() { echo "$*" | tee -a "$LOG"; }
die() { log "rebuild-consolidated: $*"; exit 1; }
log "=== rebuild-consolidated $(date '+%F %T'): plug-in $PLUGIN, artifact $ARTIFACT, kernel ${KDIR:-as in the set}, stage $STAGE${FORCE:+, FORCED: $FORCE}"
# the guard never skips: no checker is a failure
[ -f "$CHECK" ] && [ -f "$(dirname "$CHECK")/../docs/baseline.json" ] || die "no $CHECK with its docs/baseline.json: nothing is staged without the check"
for f in "$L" "$BT" "$BASE_ADDON" "$TRUST_BASE"; do [ -f "$f" ] || die "$f is not there"; done
[ "$STAGE" = 0 ] || [ -x "$T" ] || die "$T is not there (the tool that stages)"

# gate WHAT CHECK-ARGUMENTS...: runs the checker; a failure stops here unless --force
gate() {
  local what=$1 rc=0; shift
  python3 -I "$CHECK" "$@" ${WAIVE[@]+"${WAIVE[@]}"} --json "$OUT/$NAME.baseline.json" 2>&1 | tee -a "$LOG" || rc=$?
  [ $rc = 0 ] && return 0
  if [ -n "$FORCE" ]; then
    log "BASELINE FAILED ($what) AND WAS FORCED: $FORCE"
    log "  missing: $(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(" ".join(d["missing"] + d["unchecked_required"]))' "$OUT/$NAME.baseline.json" 2>/dev/null)"
    return 0
  fi
  die "the baseline check failed ($what): NOTHING IS STAGED. Restore what is missing, waive an item with its reason (--waive ID=REASON), or --force REASON"
}

# --- 1. the addon and its trust list (the plug-in is named; nothing leaves the trust list) ---
python3 -I "$TREE/tools/mk4.py" --base "$BASE_ADDON" --plugin "$PLUGIN" --trust-base "$TRUST_BASE" --artifact "$ARTIFACT" \
  --out-addon "$ADDON" --out-trust "$TRUST" --log "$LOG" --no-check

# --- 2. the set ---
if [ ! -d "$S" ]; then [ -d "$BASE_SET" ] || die "$BASE_SET is not there (ONEIOS_BASE_SET)"; mkdir -p "$(dirname "$S")"; cp -a "$BASE_SET" "$S"; fi
if [ -n "$KDIR" ]; then
  [ -f "$KDIR/kernel.kc" ] && [ -f "$KDIR/kernel.kc.hashes" ] || die "$KDIR has no kernel.kc and kernel.kc.hashes"
  rm -f "$S/kernel.kc" "$S/kernel.kc.hashes" "$S/kernel.kc.build.json"; cp "$KDIR/kernel.kc" "$KDIR/kernel.kc.hashes" "$S/"
  [ ! -f "$KDIR/kernel.kc.build.json" ] || cp "$KDIR/kernel.kc.build.json" "$S/"
fi
rm -f "$S/kernel.kc.gpuaddon" "$S/overlay/userland/owner-trust.json"
cp "$ADDON" "$S/kernel.kc.gpuaddon"; cp "$TRUST" "$S/overlay/userland/owner-trust.json"

# --- 3. the Images' recipe: take25's (take25/images.sh), kept in this one place ---
T18ARGS="oneios-data-wait=1800 oneios-hid-buttons-builtin=1 oneios-button-haptics=1 oneios-audio-mic=1 oneios-audio-mic-selftest=3 oneios-gpu-stages=1 oneios-hid-queue-kib=256 oneios-feature-off=CoreLocation/CLAutoCohort,ReplayKit/recordingHEVC,ReplayKit/recordingHDR"
JOBS="oneios-enable-jobs=com.apple.analyticsd,com.apple.navd,com.apple.duetexpertd,com.apple.email.maild"
ALL="oneios-prewarm=1 oneios-prewarm-max=2048 oneios-screenrec=1 oneios-addon-services=1"
T23ARGS="oneios-disable-jobs=com.apple.accessibility.axassetsd,com.apple.aonsensed,com.apple.prngseedd"
ARGS="$T18ARGS $JOBS $ALL $T23ARGS${ONEIOS_ARGS_MORE:+ $ONEIOS_ARGS_MORE}"
opts=(--swiotlb 32 --cpus 6 --display 720x1560 --scale 2 --hz 120 --shared-ram --gpu-scanout --audio --wifi --bridge)
# loader_has ITEM: the loader passes this one item of the baseline (each option group is asked by itself: the repo's
# loader of 2026-12-03 has --trust-inbox and not take25's options, take23's the other way round)
loader_has() {
  python3 -I "$CHECK" --loader "$L" --json "$OUT/$NAME.loader.json" >/dev/null 2>&1 || true
  python3 -I -c 'import json,sys; sys.exit(0 if sys.argv[2] in json.load(open(sys.argv[1]))["passed"] else 1)' "$OUT/$NAME.loader.json" "$1"
}
if loader_has loader.take-options; then
  [ -f "$PRIME" ] || die "$PRIME is not there (ONEIOS_PRIME: the shader priming list)"
  [ -f "$IDT" ] || die "$IDT is not there (ONEIOS_IDT: the device tree the identity is read from)"
  opts+=(--jetsam-product V54 --gpu-addon "$ADDON" --prime-list "$PRIME" --identity-tree "$IDT" --identity-groups artwork,memclass
         --identity-omit graphics-featureset-class,graphics-featureset-fallbacks --display-gamut sRGB)
else
  log "LOADER: $L has not take25's options (--jetsam-product, --identity-*, --prime-list, --gpu-addon): the Images will lack V54, the identity and the priming list"
fi
if ! loader_has loader.trust-inbox; then log "LOADER: $L has no --trust-inbox: apps installed on the phone will not be trusted by these Images"
elif [ -d "$INBOX" ]; then opts+=(--trust-inbox "$INBOX"); log "loader: --trust-inbox $INBOX"
else log "loader: no --trust-inbox: $INBOX is not there (ONEIOS_INBOX)"; fi
image() {   # image OUT RAM
  "$L" "$S/kernel.kc" "$1" --ram-mib "$2" --image "$S" "${opts[@]}" --args-add "$ARGS" > "$1.log" 2>&1 || { tail -5 "$1.log" | tee -a "$LOG"; die "the loader failed for $1"; }
  grep -i 'trust caches' "$1.log" | tee -a "$LOG" || true
}

# --- 4. the check BEFORE the phone is touched: kernel, addon, trust list, the two tools ---
# (No Image can be made yet: the loader wants the set's files to be the ones manifest.json lists, and the manifest comes
# back from the phone's staging. The Images' arguments and device tree are this script's recipe above and the loader's
# options, which the loader item covers; the Images themselves are checked in step 6.)
gate "before staging" --set "$S" --tool "$BT" --loader "$L" --require kernel,metal,turnip,addon,tool,loader

# --- 5. staging (the only part that talks to the phone) ---
if [ "$STAGE" = 0 ]; then
  log "stage: --no-stage: the phone is not touched and no Image is made (the loader needs the manifest the staging brings back)"
  log "done so far: $ADDON, $TRUST, $S"
  exit 0
fi
D=$OUT/stage-tmp; rm -rf "$D"; mkdir -p "$D/overlay/userland"
cp "$S/kernel.kc" "$S/kernel.kc.hashes" "$S/kernel.kc.gpuaddon" "$D/"
cp "$S/overlay/userland/owner-trust.json" "$S/overlay/userland/xnuhost.conf" "$D/overlay/userland/"
(cd "$ONEIOS_REPO" && nice -n 10 "$T" phone manifest "$D" --stage 2>&1 | grep -iE '^staged|error' || true
 nice -n 10 "$T" phone image-check 2>&1 | tail -1) | tee -a "$LOG"
rm -f "$S/manifest.json"; adb exec-out 'su -c "cat /data/local/tmp/oneios/image/manifest.json"' > "$S/manifest.json"

# --- 6. the Images, checked again as they will boot ---
imgs=()
for ram in $RAMS; do image "$OUT/kernel-$NAME-$ram.img" "$ram"; imgs+=(--image "$OUT/kernel-$NAME-$ram.img"); done
gate "the Images: staged, but DO NOT BOOT them" "${imgs[@]}" --trust "$TRUST" --require image,kernel,metal,turnip,addon
ls -l "$OUT"/kernel-"$NAME"-*.img | awk '{print $5, $9}' | tee -a "$LOG"
log "done: boot with the skill's boot-next.sh, PREFIX $OUT/kernel-$NAME (ONEIOS_PIN=1 ONEIOS_LOGS=1)"
