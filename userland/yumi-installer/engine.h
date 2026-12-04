// Yumi Installer's engine (yumi-installerd): the on-device .ipa installer of the OneiOS guest. Shared paths, the
// install contract and the client channel.
//
// Two parts:
//   YumiInstaller.app  the app on the Home Screen (app/): pick a decrypted .ipa from Files, tap Install, read the log.
//                      It runs as mobile with no sandbox, like OneiOS's other apps, so it cannot place or trust code.
//   yumi-installerd    this engine, a root oneios-init service (services.d). `daemon` listens on YI_SOCKET and takes
//                      a request only from the app: the kernel names the peer's CDHash (csops_audittoken) and it must
//                      be YI_CLIENT_CDHASH, the app's own, built into this binary. No network listener.
//
// Why a restart (for now): the trust the kernel checks (AMFI, isCdhashInTrustCache) is built into the boot Image by
// the loader, so a freshly re-signed app is trusted from the next guest boot on: `install` drops its CDHashes in
// YI_TRUST_INBOX, the loader folds them into the owner trust module (xnuloader-crosvm --trust-inbox), and
// oneios-appreg registers the bundle placed in YI_APPS_ROOT. A runtime trust patch can remove the restart later.
//
//   yumi-installerd install FILE.ipa   unzip, thin to arm64e (fallback arm64), refuse an encrypted slice, re-sign
//                                      ad hoc at 4 KiB in-process (sign.c), trust inbox, place the bundle, marker
//   yumi-installerd finalize           at boot: trust the installed apps again (their CDHashes into the running
//                                      kernel), their modes, report the pending installs
//   yumi-installerd daemon             the app's channel (daemon.m)
#ifndef ONEIOS_YUMI_INSTALLER_H
#define ONEIOS_YUMI_INSTALLER_H

#define YI_ROOT        "/private/var/oneios/yumi-installer"
#define YI_WORK        YI_ROOT "/work"          // temp unzip/sign scratch
#define YI_PENDING     YI_ROOT "/pending"       // <bundleid>.plist markers until the app is visible
#define YI_INSTALLED   YI_ROOT "/installed"     // <bundleid>.plist: what Yumi Installer installed (the app's list)

// The trust inbox: one JSON per app, {"bundle_id":..., "cdhashes":[...hex...], "category":0}. The loader folds every
// file here into the owner trust module of the next boot Image (xnuloader-crosvm --trust-inbox), when the Image is
// made with this folder; whether it was or not, `finalize` loads these files and the records of YI_INSTALLED into the
// running kernel at every boot (yi_trust_installed, kernel patch 0094), so an installed app outlives a restart and a
// new image set.
#define YI_TRUST_INBOX "/private/var/oneios/trust-inbox"

// Where the signed bundle goes: the folder oneios-appreg reads at every boot (userland/apps). It copies each bundle
// there into the view the kernel mounts over /Applications (hosted 0091) and registers it with LaunchServices, the
// path OneiOS's own apps take. Not /var/containers/Bundle/Application: on the first on-device run (2026-12-01) a
// bundle placed there by hand, unknown to containermanagerd, was gone at the next boot.
#define YI_APPS_ROOT   "/private/var/ngpu/apps"

// The app's channel: a UNIX socket (mode 0666: the app runs as mobile). Each request is one line, "install PATH\n";
// the engine answers with log lines, then "done RC\n".
#define YI_SOCKET      YI_ROOT "/engine.sock"

// The app's CDHash, the only peer the daemon serves: build.sh signs the app first and passes it here.
#ifndef YI_CLIENT_CDHASH
#define YI_CLIENT_CDHASH ""
#endif

// subcommands
int yi_install(const char *ipa_path);
int yi_finalize(void);                       // idempotent; safe to run every boot
int yi_daemon(void);                         // daemon.m

// Where log lines go besides stderr: the daemon sets the client's socket while it serves a request (-1: none).
extern int yi_log_fd;
void yi_log(const char *fmt, ...);            // NSString format (%@ works); engine.m

// Register an already-placed, now-trusted bundle with installd/LaunchServices. register.m. 0 on success.
int yi_register_bundle(const char *app_path, const char *bundle_id, char *err, int errsz);

int yi_unregister_bundle(const char *app_path, char *err, int errsz);   // register.m

// manage.m
#ifdef __OBJC__
int yi_trust_now(NSArray<NSString *> *cdhashes);    // 0: trusted in the running kernel (patch 0094)
void yi_record_install(NSString *bundle_id, NSDictionary *info, NSString *app_path, NSArray<NSString *> *cdhashes);
#endif
int yi_trust_installed(void);                  // at boot: every installed app's CDHashes into the running kernel again
int yi_run_appreg(void);                       // 0: oneios-appreg ran and ended well
int yi_list(int fd);                           // "app\tID\tNAME\tVERSION\tBYTES\tPATH" lines
int yi_uninstall(const char *bundle_id);

// Leave a note that a guest restart finishes the install (vm.c). 0 when written.
int yi_request_restart(void);

#endif
