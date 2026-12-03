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
2. Restart: the loader folds the inbox into the owner trust module of the boot Image
   (`xnuloader-crosvm --trust-inbox DIR`); oneios-appreg copies the bundle into the view the kernel mounts over
   `/Applications` (hosted 0091) and registers it. An arm64 (not arm64e) app runs as a non-platform process (kernel
   patch 0083).
3. `yumi-installerd finalize` (each boot) sets the same modes on the bundles of the apps already installed (ours and
   oneios-appreg's two copies; `modes of PATH: ...` when it changed any) and reports whether each pending app is
   visible yet.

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
