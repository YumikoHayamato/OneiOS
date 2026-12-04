# Guest helpers

Small programs of ours that run inside the iOS guest. Source only; built by `build.sh` with the toolchain of
`scripts/ios` (docs/building.md section 9): Xcode's clang, ld and iPhoneOS SDK on macOS, the cross toolchain on
Linux, linked against the guest's iOS 27 stubs and signed by `scripts/ios/ios-sign.py`. Built on the Mac
(Xcode 27.2) on 2026-11-12; not built on Linux since the theos branch went.

| File | What | Host test |
|---|---|---|
| `oneios-init.c` | Starts and supervises our services outside launchd (the role of Droid-VM/ownervisor): `services.d/NAME.conf`, `enabled/NAME`, logs, a status file. Waits for launchd's bootstrap port when the kernel started it | `tests/test_helpers.py` (cc build) |
| `oneios-bootstat.c` | Prints `ONEIOS-GUEST stage=...` on the console as backboardd and SpringBoard come up, then lock and screen changes | the same |
| `oneios-seed.c` | First start: unpacks the image set's `data.seed` (pax tar) into the new, empty Data volume as root: owners, modes, links, extended attributes; marks the volume with the seed's SHA-256. Refuses paths that leave the volume | the same |
| `oneios-mg.c` | Asks MobileGestalt for the identity and checks it against `identity.expect` (iPhone, 1440x3120, the image's scale) | none: needs CoreFoundation |
| `oneios-oslog.c` | iOS's unified log, live (diagnosticd's stream), filtered by `oslog.conf` into `log/syslog.log` (rotated at 20 MB to `.1`) and a few lines on the console: errors and faults of every process, launchd, runningboardd, amfid, FrontBoard, dyld, and every line that names an app Yumi Installer installed. Below | `tests/oslog-host.sh` (cc build, entries from stdin) |

`roottweak apply --helpers DIR` installs every signed Mach-O of DIR in `/private/var/oneios/bin` and lists its
CDHash in `owner-trust.json`. The guest runs a binary only if the kernel's owner trust cache has that hash.

## The live log: `oneios-oslog` (service `oslog`)

Why: an app that dies at launch may leave no crash report and nothing on the console (Discord, 2026-12-02/03: the
kernel never even exec'd it). What launchd, runningboardd and FrontBoard said about it is in iOS's unified log, which
the persisted store keeps only in part and the PC reads only after the session (`oneios-tool ioslog`).

What: a root service that asks diagnosticd for the live stream of every process (LoggingSupport's
`os_activity_stream_for_pid(-1, ...)`, the SPI LLDB's debugserver used; entitlement
`com.apple.private.logging.stream`, which 24A446's diagnosticd checks) and writes the lines its filter keeps:

```
2026-12-03 14:13:05.123 E * runningboardd[32] (RunningBoard) [com.apple.runningboard:job] the message
```
(time it came, level N/I/D/E/F or `?`, `*` = an app or `match=` named it, process[pid], (library), [subsystem:category]).

- **Filter** `oslog.conf` (shipped beside the helper; the guest reads `/private/var/ngpu/etc/oslog.conf`, read again
  when it changes; without it the same rules are built in): `level=error` for every process; every line of launchd,
  runningboardd, amfid, ReportCrash, the kernel and SpringBoard, of FrontBoard and dyld in any process; `apps=1`: the
  bundle id, name and executable of every app in Yumi Installer's records (`/private/var/oneios/yumi-installer/installed`,
  read again when it changes) and every line of the app's own process; `match=discord` (2026-12-03's case, also when
  the bundle id is `<private>`); who asks for a vibration and who serves it (`com.apple.corehaptics`, UIKit's
  `Feedback*` categories, `com.apple.ToneLibrary`; all of audiomxd, which holds the haptic server on 24A446:
  `com.apple.coreaudio` categories `h*`, and `sss` for system sounds; backboardd's `com.apple.BackBoard:Common`;
  `subsystem=NAME:CAT` is a subsystem with the start of a category);
  `match=`, `drop=`, `info=1`/`debug=1`, `console=`. The head of `oneios-oslog.c` lists every key.
- **Output** `/private/var/oneios/log/syslog.log`, written once a second (an app line at once), fsync every 5 s,
  rotated to `syslog.log.1` at 20 MB (40 MB at most). App lines also go to the console (`oslog: ...`, at most 20 a
  second; the rest is counted). Status (start, the stream's events, the self-test, counts every 10 minutes) in
  `log/oslog.log`; `ONEIOS-OSLOG ...` lines on the console at start and on failures.
- **Layout and self-test:** the stream hands the block a `os_activity_stream_entry_s` whose head is packed to 4
  bytes on 24A446 (uid at +0x10, the process's uuid and path pointers at +0x14 and +0x1c, the per-type part at +0x34,
  236 bytes for a log message); the level is the type byte of the trace id. Until 2026-12-04 the helper read the head
  unpacked, 4 bytes off: 300,000 entries seen, none kept. At start the self-test says in `log/oslog.log` how many of
  the first 200 log lines carry a process path and whether the first 20 texts format (a wrong layout is said at once,
  and nothing is kept), then whether a default and an error line of its own came back with their text, subsystem
  and category, and where the level reads 0x00/0x10: `self-test ok: the entry layout works`; or `layout ok, our own
  lines not back` (lines are kept, the level is not checked); or `self-test FAILED: <what>`. The last two are
  followed by `raw entry N +0x..: <hex>` lines (up to five entries, 236 bytes each) and,
  for each, every pointer in it that points at text (`+0x1c="/usr/libexec/..."`): the layout of another iOS can be
  read off that. `level_byte=N` forces one of the four places the status prints for the level.
- **Cost:** no info/debug lines unless asked; the filter takes well under a microsecond an entry on the PC
  (200,000 entries in 0.13 s with the writing); diagnosticd does the decoding work for every process while the
  stream is open, so the service is for debugging sessions (`enable=0` in the filter stops the stream).
- **Deploy (now):** through the addon, `appinst-test/mk3-syslog.py`: `bin/oneios-oslog`, `etc/oslog.conf`,
  `oneios/services.d/oslog.conf` (`arg=/private/var/ngpu/bin/oneios-oslog`, `-c /private/var/ngpu/etc/oslog.conf`,
  keepalive, throttle 30, bootstrap) and `oneios/enabled/oslog`. The service must not be named `syslog`: oneios-init
  would open `log/syslog.log` for its stdout. Read it after a session with the `oneios-boot` skill's
  `read-data.sh DEST /oneios/log`.
- **Checked:** the host test (`sh userland/tests/oslog-host.sh`: filter, `subsystem=NAME:CAT`, app names, format,
  drop, console rate, cut, rotation, refused filter files, and the entry's offsets as `_Static_assert`s). The
  offsets were read from 24A446's LoggingSupport: the function that fills the entry from diagnosticd's reply, its
  event class (text, subsystem, category, level) and the stream block's type encoding; the haptic subsystems and
  categories from a session's persisted log. The guest part was syntax-checked on the PC against stand-in headers,
  not built with the iOS SDK.
  **Not checked:** a run in the guest with this layout (the first is the next session: look for `ONEIOS-OSLOG up` and
  `ONEIOS-OSLOG self-test ok` on the console, or `self-test FAILED` and the raw entries in `log/oslog.log`).

## A debug shell

Not built here. Two sources that fit, both signed for the same trust path:

- [Droid-VM/ownervisor](https://github.com/Droid-VM/ownervisor) `build.py` with
  `DROIDVM_IOS_TARGET=arm64e-apple-ios27.0` (macOS): dropbear 2022.83, zsh, applebox, debugserver.
- iOSPlus10 `userland/ssh/build.sh` (Linux or macOS): dropbear 2026.94, dash, toybox; change its target to arm64e.

Copy `dropbear` (and the shell it logs into) into the helpers output directory before `roottweak apply`:
`services.d/dropbear.conf` starts it on port 2222 (`-R`: host keys made at first use) when the binary is there.
Keys go in `/private/var/root/.ssh/authorized_keys`, which the image build may add to the Data tree.
