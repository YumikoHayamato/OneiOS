#!/bin/bash
# baseline-test.sh: the no-loss guard against this machine's real files (they are not in git: Apple-derived).
#   ONEIOS_WORK=/path/to/work tools/baseline-test.sh
# ONEIOS_WORK holds take25/ (the last validated build: must PASS at --profile take25), take19/, take24/ and
# appinst-test/ (the build of 2026-11-30..12-03: must FAIL with exactly the list below, the audit's R/L/K/M/H rows of
# analysis/lineage-audit-2026-12-03.md). A case whose files are not there is skipped, and said so.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); C=(python3 -I "$HERE/baseline-check.py")
: "${ONEIOS_WORK:?set ONEIOS_WORK to the work folder (take25/, take19/, take24/, appinst-test/)}"
T=$ONEIOS_WORK; A=$T/appinst-test; fail=0; ran=0
run() {   # run NAME FILE-THAT-MUST-EXIST CHECK-ARGUMENTS...
  local name=$1 need=$2; shift 2
  [ -e "$need" ] || { echo "SKIP $name: $need is not there"; return; }
  ran=$((ran + 1))
  if out=$("${C[@]}" "$@" 2>&1); then echo "ok   $name: $(echo "$out" | tail -1)"; else fail=1; echo "FAIL $name"; echo "$out" | tail -4 | sed 's/^/     /'; fi
}
HOSTFILES="--bridgectl $T/take25/bridgectl --wifictl $T/take19/wifictl --virgl $T/take19/libvirglrenderer.so"
VB25="--image a --image-larger b --host-keep-mib 600 --pagecensus $T/take25/pagecensus --seconds 7200 --thp --takeover --pin --pin-first 2 --thermal-log --perf-log --touch-boost --bridge $T/take19/displayctl $HOSTFILES"
VBNOW="--image a --image-larger b --host-keep-mib 600 --seconds 7200 --thp --takeover --touch-boost --bridge $T/take25/bridge-wait600/displayctl $HOSTFILES"
I25=$T/take25/images/kernel-take25-ALL-5632-v54.img
T25=(--image "$I25" --addon "$T/take25/ALL-metal-apps.gpuaddon" --trust "$T/take25/ALL-imageset/owner-trust.json"
     --kernel "$T/take24/kernel-native-take24.kc" --tool "$T/take25/oneios-tool" --vmboot-args "$VB25"
     --require image,kernel,metal,turnip,addon,tool,vmboot,host)

# 1. take25, the last validated build, has everything of its own profile
run "take25 passes --profile take25" "$I25" --profile take25 "${T25[@]}" --expect-missing ''
if [ -e "$I25" ]; then   # the same without --expect-missing: the real exit status, --require included
  ran=$((ran + 1)); "${C[@]}" --profile take25 "${T25[@]}" > /dev/null 2>&1; rc=$?
  if [ $rc = 0 ]; then echo "ok   take25 passes --profile take25 (exit 0, every required component checked)"; else fail=1; echo "FAIL take25 --profile take25: exit $rc, not 0"; fi
fi
# 2. take25 at parity misses exactly the gains proven after it (GL Probe is advisory)
GAINS=kernel.arm64-nonplatform,kernel.owner-trust-runtime,kernel.psci-restart-off,metal.gles,addon.yumi-installer,addon.oslog,tool.psci-restart-loop
run "take25 at parity misses the 7 gains" "$I25" "${T25[@]}" --expect-missing "$GAINS"
# 3. the build of 2026-11-30..12-03: the audit's list (R1-R12, L1-L2, K1-K6, M1-M4, H1-H3; oslog was not in this addon)
R=image.args.oneios-screenrec,image.args.oneios-feature-off,image.args.oneios-prewarm,image.args.oneios-prewarm-max,image.adt.prime-list
R+=,image.args.oneios-hid-buttons-builtin,image.args.oneios-button-haptics,image.args.oneios-hid-queue-kib,image.args.oneios-audio-mic
R+=,image.args.oneios-audio-mic-selftest,image.args.oneios-data-wait,image.args.oneios-enable-jobs,image.args.oneios-disable-jobs
R+=,image.args.oneios-gpu-stages,image.args.oneios-addon-services
L=image.adt.jetsam-v54,image.adt.identity-artwork,image.adt.identity-memclass,loader.take-options
K=kernel.audio-zero-step,kernel.gpu-frame-stages,kernel.gpu-watch,kernel.gpu-reports,kernel.gpu-read-wait-stale,kernel.audio-mic-selftest
K+=,kernel.display-pace,kernel.display-vsync-lock,kernel.display-trim-layers,kernel.codec-archive,kernel.memory-report,kernel.pressure-level
K+=,kernel.granule-probe,kernel.prune-jobs,kernel.gpu-role-client,kernel.take19-reports,kernel.addon-services-gate
M=metal.translator,metal.prewarm,metal.prewarm-source-names,metal.archive-prewarm,metal.prime-key,metal.screenrec,metal.queue-priority
M+=,metal.client-cache,metal.display-links,metal.device-answers,metal.drawable-release,metal.idle-trim,metal.base-switches,metal.res-log
M+=,turnip.idle-bo-cache-trim
H=vmboot.pin,vmboot.logs,vmboot.pagecensus
NOW=(--set "$A/set-yumi" --image "$A/kernel-yumi-5632.img" --tool "$A/oneios-tool-restart3" --vmboot-args "$VBNOW")
LOADER=${ONEIOS_LOADER_OLD:-${ONEIOS_REPO:-}/runtime/loader/build/host/xnuloader-crosvm}
if [ -f "$LOADER" ]; then NOW+=(--loader "$LOADER"); else L=${L%,loader.take-options}; echo "note: no old loader (ONEIOS_LOADER_OLD or ONEIOS_REPO): loader.take-options is not part of case 3"; fi
run "the 2026-12-03 build misses the audit's list" "$A/kernel-yumi-5632.img" "${NOW[@]}" --expect-missing "$R,$L,$K,$M,$H,addon.oslog"
# 4. and the plain run fails (exit status 1), as the staging and boot scripts need
if [ -e "$A/kernel-yumi-5632.img" ]; then
  ran=$((ran + 1)); "${C[@]}" "${NOW[@]}" > /dev/null 2>&1; rc=$?
  if [ $rc = 1 ]; then echo "ok   the 2026-12-03 build fails the check (exit 1)"; else fail=1; echo "FAIL the 2026-12-03 build: exit $rc, not 1"; fi
fi
# 5. a required component with no input is a failure, not a pass
ran=$((ran + 1)); "${C[@]}" --tool "$HERE/baseline-test.sh" --require image > /dev/null 2>&1; rc=$?
if [ $rc = 1 ]; then echo "ok   a required component that could not be checked fails"; else fail=1; echo "FAIL --require of an unchecked component: exit $rc"; fi
echo "$ran cases, $([ $fail = 0 ] && echo all as expected || echo FAILURES)"; exit $fail
