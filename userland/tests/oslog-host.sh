#!/bin/sh
# Host test of oneios-oslog (userland/helpers/oneios-oslog.c): the filter's file, the app names from Yumi Installer's
# records, the line format, drop=, the console's rate, the cut, the rotation. Built with cc -DONEIOS_HOST_TEST: the
# entries come from stdin (LEVEL PID PROC SENDER SUBSYSTEM CATEGORY MESSAGE, tab-separated); the guest's stream
# (LoggingSupport, diagnosticd) is not run here. Linux or macOS.
#
#   sh userland/tests/oslog-host.sh
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$HERE/../helpers/oneios-oslog.c
T=$(mktemp -d)
trap '[ -n "${KEEP:-}" ] || rm -rf "$T"' EXIT
FLAGS="-std=c99 -D_DEFAULT_SOURCE -D_POSIX_C_SOURCE=200809L -DONEIOS_HOST_TEST -O1 -Wall -Wextra -Werror"
[ "$(uname -s)" = Darwin ] && FLAGS="$FLAGS -D_DARWIN_C_SOURCE"
# shellcheck disable=SC2086
${CC:-cc} $FLAGS "$SRC" -o "$T/oslog"

fails=0
check() {  # check WHAT FILE PATTERN: the file has a line matching the fixed string
  if grep -F -q -- "$3" "$2"; then echo "ok   $1"; else echo "FAIL $1: no '$3' in $2"; sed 's/^/     | /' "$2"; fails=$((fails + 1)); fi
}
absent() {
  if grep -F -q -- "$3" "$2"; then echo "FAIL $1: '$3' in $2"; fails=$((fails + 1)); else echo "ok   $1"; fi
}

mkdir -p "$T/apps"
cat > "$T/apps/com.hammerandchisel.discord.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>app_path</key>
	<string>/private/var/ngpu/apps/Discord.app</string>
	<key>bundle_id</key>
	<string>com.hammerandchisel.discord</string>
	<key>name</key>
	<string>Discord</string>
	<key>version</key>
	<string>329.0</string>
</dict>
</plist>
P
cat > "$T/oslog.conf" <<'C'
# test filter
level=error
proc=runningboardd
sender=FrontBoard
subsystem=com.apple.runningboard
subsystem=com.apple.coreaudio:h
subsystem=com.apple.UIKit:Feedback
match=zebra
drop=noisy
console=match
console_rate=2
max_line=80
apps=1
scan=1
bogus line
C
chmod 644 "$T/oslog.conf"
TAB=$(printf '\t')
{
  echo "default${TAB}10${TAB}SpringBoard${TAB}UIKitCore${TAB}-${TAB}-${TAB}a plain line nobody wants"
  echo "error${TAB}11${TAB}locationd${TAB}-${TAB}-${TAB}-${TAB}locationd failed hard"
  echo "default${TAB}32${TAB}runningboardd${TAB}RunningBoard${TAB}com.apple.runningboard${TAB}job${TAB}runningboard default line"
  echo "default${TAB}32${TAB}runningboardd${TAB}RunningBoard${TAB}com.apple.runningboard${TAB}job${TAB}a noisy runningboard line"
  echo "default${TAB}33${TAB}SpringBoard${TAB}FrontBoard${TAB}com.apple.FrontBoard${TAB}Process${TAB}[app<com.hammerandchisel.discord>] Bootstrap failed"
  echo "default${TAB}33${TAB}SpringBoard${TAB}FrontBoard${TAB}com.apple.FrontBoard${TAB}Process${TAB}frontboard about Discordant things, noisy"
  echo "default${TAB}40${TAB}mediaserverd${TAB}-${TAB}com.apple.media${TAB}x${TAB}Discordant is not the app"
  echo "default${TAB}1${TAB}launchd${TAB}-${TAB}com.apple.xpc.launchd${TAB}x${TAB}spawn of /Applications/Discord.app/Discord failed: Permission denied, noisy"
  echo "info${TAB}700${TAB}Discord${TAB}hermes${TAB}-${TAB}-${TAB}hermes says hi"
  echo "default${TAB}41${TAB}cfprefsd${TAB}-${TAB}-${TAB}-${TAB}a ZEBRA crossing"
  echo "fault${TAB}42${TAB}backboardd${TAB}-${TAB}-${TAB}-${TAB}line one\\nline two"
  echo "?${TAB}43${TAB}kernel${TAB}-${TAB}-${TAB}-${TAB}level not known, kept by nothing"
  echo "error${TAB}44${TAB}SpringBoard${TAB}-${TAB}-${TAB}-${TAB}$(printf 'x%.0s' $(seq 1 200))"
  echo "default${TAB}106${TAB}audiomxd${TAB}-${TAB}com.apple.coreaudio${TAB}hsrv${TAB}haptic server start"
  echo "default${TAB}106${TAB}audiomxd${TAB}-${TAB}com.apple.coreaudio${TAB}aqme${TAB}audio queue chatter"
  echo "default${TAB}106${TAB}audiomxd${TAB}-${TAB}com.apple.coreaudio.other${TAB}hsrv${TAB}another subsystem with that start"
  echo "default${TAB}33${TAB}SpringBoard${TAB}UIKitCore${TAB}com.apple.UIKit${TAB}FeedbackActivation${TAB}activate generator"
  echo "default${TAB}33${TAB}SpringBoard${TAB}UIKitCore${TAB}com.apple.UIKit${TAB}-${TAB}uikit without a category"
  echo "default${TAB}34${TAB}Preferences${TAB}CoreHaptics${TAB}com.apple.corehaptics${TAB}hcln${TAB}client finishing"
} > "$T/in.txt"
: > "$T/console"
"$T/oslog" -c "$T/oslog.conf" -o "$T/syslog.log" -a "$T/apps" -C "$T/console" < "$T/in.txt" > "$T/status.txt"
L=$T/syslog.log
check "start line in the log" "$L" "--- oneios-oslog start"
check "the status names the app keys" "$T/status.txt" "com.hammerandchisel.discord, Discord, proc Discord"
check "a bad filter line is said" "$T/status.txt" "oslog.conf:15: not a rule"
absent "a default line of nobody's is not kept" "$L" "a plain line nobody wants"
check "level=error keeps any process's error" "$L" " E - locationd[11] locationd failed hard"
check "proc= keeps its default lines" "$L" " N - runningboardd[32] (RunningBoard) [com.apple.runningboard:job] runningboard default line"
absent "drop= drops a rule-only line" "$L" "a noisy runningboard line"
check "the bundle id hits (any case), marked *" "$L" " N * SpringBoard[33] (FrontBoard) [com.apple.FrontBoard:Process] [app<com.hammerandchisel.discord>] Bootstrap failed"
absent "the app's name is a whole word: Discordant is not it, and drop= applies" "$L" "frontboard about Discordant"
absent "Discordant alone keeps nothing" "$L" "Discordant is not the app"
check "an app hit is kept although drop= matches" "$L" "launchd[1] [com.apple.xpc.launchd:x] spawn of /Applications/Discord.app/Discord failed"
check "every line of the app's own process" "$L" " I * Discord[700] (hermes) hermes says hi"
check "subsystem=NAME:CAT keeps the categories that start with CAT" "$L" "[com.apple.coreaudio:hsrv] haptic server start"
absent "subsystem=NAME:CAT: not the other categories" "$L" "audio queue chatter"
absent "subsystem=NAME:CAT: NAME is the whole subsystem" "$L" "another subsystem with that start"
check "subsystem=NAME:CAT: a longer category" "$L" "[com.apple.UIKit:FeedbackActivation] activate generator"
absent "subsystem=NAME:CAT: not a line without a category" "$L" "uikit without a category"
check "match= hits any case" "$L" " N * cfprefsd[41] a ZEBRA crossing"
check "newlines become \\n" "$L" " F - backboardd[42] line one\\nline two"
absent "a line of unknown level is kept by no level rule" "$L" "level not known"
check "a long message is cut at max_line" "$L" "... [200 bytes]"
check "the console takes the first app lines" "$T/console" "oslog: "
check "the console says what it could not take" "$T/console" "lines not mirrored here (console_rate=2)"
n=$(grep -c '^oslog: 20' "$T/console" || true)
[ "$n" = 2 ] && echo "ok   console_rate=2 lets 2 lines through" || { echo "FAIL console lines: $n, not 2"; fails=$((fails + 1)); }
absent "error lines are not on the console with console=match" "$T/console" "locationd failed hard"

# the built-in rules when the filter is missing; rotation
: > "$T/in2.txt"
i=0
while [ $i -lt 60 ]; do
  echo "error${TAB}50${TAB}SpringBoard${TAB}-${TAB}-${TAB}-${TAB}rotation line $i with some padding to make it longer" >> "$T/in2.txt"
  i=$((i + 1))
done
printf 'max_kb=2\n' > "$T/small.conf"
chmod 644 "$T/small.conf"
"$T/oslog" -c "$T/small.conf" -o "$T/rot.log" -a "$T/none" -C - < "$T/in2.txt" > "$T/status2.txt"
check "rotation happened" "$T/status2.txt" "rotations"
[ -f "$T/rot.log.1" ] && echo "ok   rot.log.1 exists" || { echo "FAIL no rot.log.1"; fails=$((fails + 1)); }
size=$(wc -c < "$T/rot.log")
[ "$size" -le 2200 ] && echo "ok   rot.log is $size bytes (max_kb=2)" || { echo "FAIL rot.log is $size bytes"; fails=$((fails + 1)); }
check "the newest line is in the new file" "$T/rot.log" "rotation line 59 "
"$T/oslog" -c "$T/missing.conf" -o "$T/b.log" -a "$T/apps" -C - < "$T/in.txt" > "$T/status3.txt"
check "a missing filter: the built-in rules" "$T/status3.txt" "missing: built-in rules"
check "built-in: runningboardd's default lines" "$T/b.log" "runningboard default line"
check "built-in: the haptic server's lines" "$T/b.log" "haptic server start"
check "built-in: CoreHaptics' client lines" "$T/b.log" "[com.apple.corehaptics:hcln] client finishing"
absent "built-in: not the rest of audiomxd" "$T/b.log" "audio queue chatter"
check "built-in: FrontBoard's lines" "$T/b.log" "frontboard about Discordant"

# a filter others can write is not used
printf 'level=none\n' > "$T/open.conf"
chmod 666 "$T/open.conf"
"$T/oslog" -c "$T/open.conf" -o "$T/c.log" -a "$T/apps" -C - < "$T/in.txt" > "$T/status4.txt"
check "a filter others can write is refused" "$T/status4.txt" "others can write it: built-in rules"
check "and the built-in level=error applies" "$T/c.log" "locationd failed hard"

if [ "$fails" -ne 0 ]; then echo "oslog-host: $fails failed"; exit 1; fi
echo "oslog-host: all passed"
