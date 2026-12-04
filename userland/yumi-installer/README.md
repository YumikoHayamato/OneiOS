# Yumi Installer — on-device .ipa installer for the OneiOS guest

Install a **decrypted** `.ipa` on the phone, with no PC: open **Yumi Installer** on the Home Screen, tap
**Scegli un file .ipa**, pick it in Files (Safari's downloads land there), tap **Installa**. The app appears on the
Home Screen after the next guest restart (a runtime trust patch can remove the restart later).

> **Decrypted input only.** Yumi Installer never strips FairPlay/DRM. A Mach-O slice that is still encrypted
> (`cryptid=1`) is refused with a clear message. Use it for apps you may run: your own builds, open-source apps.

## Parts

| | what | runs as |
|---|---|---|
| `app/` → `YumiInstaller.app` | the screen: document picker, log, status | mobile, no sandbox (like OneiOS's own apps) |
| `yumi-installerd` | the engine: unzip, thin, refuse encrypted, re-sign ad hoc at 4 KiB (`sign.c`), trust inbox, place the bundle | root, oneios-init service |

The app hands the chosen file to the engine over a UNIX socket (`/private/var/oneios/yumi-installer/engine.sock`).
The engine serves **only the app**: the kernel gives the peer's CDHash (`LOCAL_PEERTOKEN` + `csops_audittoken`) and it
must equal the app's, which `build.sh` builds into the engine. There is no network listener (the old `serve.m` page on
127.0.0.1:8088 let any web page post an `.ipa`; it is gone).

## How an install becomes an app

1. `yumi-installerd install FILE.ipa`: sets the bundle's modes (folders and Mach-Os 0755, every other file 0644:
   the zip's own modes are not kept, since a zip made without Unix modes left the app's executable at 0644, which
   posix_spawn refuses with no crash report; the log says `modes of the .ipa: ...` when it changed any), re-signs
   every Mach-O, writes its CDHashes to `/private/var/oneios/trust-inbox/<bundle>.json`, places the bundle in
   `/private/var/ngpu/apps/<Name>.app`.
2. On a kernel with patch 0094 the engine loads those CDHashes into the running kernel and runs oneios-appreg at
   once: the app is on the Home Screen with no restart. That trust ends when the guest stops. Without 0094 the app
   runs from the next boot, and only if the boot Image was made with the inbox (`xnuloader-crosvm --trust-inbox DIR`,
   DIR a copy of the guest's `/private/var/oneios/trust-inbox`). oneios-appreg copies the bundle into the view the
   kernel mounts over `/Applications` (hosted 0091) and registers it. An arm64 (not arm64e) app runs as a
   non-platform process (kernel patch 0093).
3. `yumi-installerd finalize` (each boot) first **trusts the installed apps again**: the CDHashes of every app's
   record (`yumi-installer/installed/<bundle>.plist`) and inbox file go into the running kernel as one owner module
   (0094), with one line in `log/yumi-installer-finalize.log`: `trust at boot: N CDHash(es) of M installed app(s)
   loaded into the running kernel`. The lists live on the Data volume, so a restart, a new image set or a new
   `owner-trust.json` does not drop an installed app (before 2026-12-04 nothing did this: the Images were made with an
   inbox copy of 2026-12-01, and after a restart every app installed since was refused at exec, `AMFI: ... is adhoc
   signed` and `load code signature error 4` on the console, until it was installed again). A list file is read only
   if it is root's and nobody else can write it; a refused one is named in the log. Then it sets the same modes on the bundles of the apps already installed (ours and
   oneios-appreg's two copies), with one line each in `log/yumi-installer-finalize.log`
   (`modes of PATH: executable NAME was 755; set now: ...`), and reports whether each pending app is visible yet.

Not `/var/containers/Bundle/Application`: a bundle placed there by hand, unknown to containermanagerd, is gone at the
next boot (first on-device run, 2026-12-01).

## Build

```sh
userland/yumi-installer/build.sh [OUT_DIR]        # default out/userland/yumi-installer
```

Output: `YumiInstaller.app`, `yumi-installerd`, `services.d/`, `cdhashes.txt`. Built on the macOS CI runner
(`.github/workflows/metal-plugin.yml`). Both are arm64e, signed ad hoc with 4 KiB pages; both CDHashes go into the
owner trust list.

## Services

`services.d/yumi-installer.conf` (the daemon, kept running) and `services.d/yumi-installer-finalize.conf` (once a
boot), enabled with `enabled/yumi-installer` and `enabled/yumi-installer-finalize`. oneios-init starts a service while
its `enabled/NAME` file exists, whatever it holds.

## When an installed app does not start

Every exec of an app prints one kernel line on the console (crosvm's log): `AMFI: Launch Constraint Violation (not
enforcing), ... launching proc[vc: 1 pid: N]: /Applications/<Name>.app/<Name>, launch type 3` (60 of 60 app processes
seen in the sessions of 2026-12-02/03 had it), and the first exec of an arm64 app since its install also `OneiOS: arm64
(non-arm64e) blob of the owner's trust cache run as non-platform`. So:

- **`AMFI: '/Applications/<Name>.app/<Name>' is adhoc signed`, `unsuitable CT policy 0 ... rejecting signature`,
  `proc N: load code signature error 4`, no crash report:** the kernel does not trust its CDHashes. Look for this
  boot's `trust at boot:` line in `log/yumi-installer-finalize.log`: absent (finalize did not run, or an engine older
  than 2026-12-04), `refused`, or a `not read` line that names the app's list file.
- **Neither line, no crash report:** iOS never exec'd it. The spawn was refused before the kernel read the code
  (launchd, runningboardd, FrontBoard), or posix_spawn failed on the file (a mode without the execute bit: what
  `modes of ...` lines now fix). Discord 329.0 (run-v11, run-v17) and Subway Surfers (run-v10) showed exactly this.
  The reason is in iOS's own log: `log/syslog.log` of the `oslog` service (`userland/helpers/README.md`, "The live
  log"), launchd's `/private/var/log/com.apple.xpc.launchd/launchd.log`, or `oneios-tool ioslog show` on the Data
  store.
- **The lines, then nothing:** it ran and died. A crash report in `/private/var/mobile/Library/Logs/CrashReporter`
  (dyld, a crash, a code-signing kill), or a `JetsamEvent` that names it (memory), or a FrontBoard watchdog line in
  `log/syslog.log`.
