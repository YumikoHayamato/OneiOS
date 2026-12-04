// yumi-installerd — Yumi Installer's engine, the on-device .ipa installer of the OneiOS guest. See engine.h for the
// contract and README.md.
//
// Hard rule: the input .ipa must already be DECRYPTED. Yumi Installer never strips FairPlay/DRM. A still-encrypted
// slice (cryptid=1) is detected and the install is refused.
#import <Foundation/Foundation.h>

#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "engine.h"
#include "macho.h"
#include "sign.h"
#include "unzip.h"


int yi_log_fd = -1;

// NSString formatting, so %@ works beside the C conversions (vfprintf printed "@" for an object). Each line goes to
// stderr (the service log) and, while the daemon serves the app, to the app's socket.
void yi_log(const char *fmt, ...) {
  va_list ap; va_start(ap, fmt);
  NSString *s = [[NSString alloc] initWithFormat:@(fmt) arguments:ap];
  va_end(ap);
  const char *line = s.UTF8String ?: "";
  fprintf(stderr, "yumi-installer: %s\n", line);
  if (yi_log_fd >= 0) {
    dprintf(yi_log_fd, "%s\n", line);
  }
}

// mkdir -p. A component that exists answers EROFS/EPERM instead of EEXIST on the sealed system volume (/private),
// so a failed mkdir is fine when the path is already a directory.
static int mkdir_ok(const char *path, mode_t mode) {
  if (mkdir(path, mode) == 0 || errno == EEXIST) return 0;
  int e = errno;
  struct stat st;
  if (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) return 0;
  errno = e;
  return -1;
}

static int mkdirs(const char *path, mode_t mode) {
  char tmp[PATH_MAX];
  snprintf(tmp, sizeof tmp, "%s", path);
  for (char *p = tmp + 1; *p; p++)
    if (*p == '/') { *p = 0; mkdir_ok(tmp, mode); *p = '/'; }
  if (mkdir_ok(tmp, mode) != 0) { yi_log("mkdir %s: %s", tmp, strerror(errno)); return -1; }
  return 0;
}

static void rm_rf(const char *path) {
  // the guest has no /bin/rm: remove in-process
  [NSFileManager.defaultManager removeItemAtPath:@(path) error:nil];
}

// ---- find Payload/<X>.app under a directory ----
static NSString *find_dot_app(NSString *root) {
  NSString *payload = [root stringByAppendingPathComponent:@"Payload"];
  NSFileManager *fm = NSFileManager.defaultManager;
  for (NSString *name in [fm contentsOfDirectoryAtPath:payload error:nil])
    if ([name.pathExtension isEqualToString:@"app"]) return [payload stringByAppendingPathComponent:name];
  return nil;
}

// ---- recursively collect regular files that are Mach-O ----
static void collect_machos(NSString *dir, NSMutableArray<NSString *> *out) {
  NSFileManager *fm = NSFileManager.defaultManager;
  NSDirectoryEnumerator *e = [fm enumeratorAtPath:dir];
  for (NSString *rel in e) {
    NSString *full = [dir stringByAppendingPathComponent:rel];
    BOOL isdir = NO;
    if (![fm fileExistsAtPath:full isDirectory:&isdir] || isdir) continue;
    if (macho_is_macho(full.fileSystemRepresentation)) [out addObject:full];
  }
}

// ---- the bundle's file modes ----
// unzip.c takes each file's mode from the zip (0644 when the entry has none), and thinning and signing keep it. A zip
// made on Windows, or by a tool that writes no Unix modes, so leaves the app's executable at 0644: posix_spawn then
// refuses it (EACCES) before the kernel reads its code, with no crash report and no kernel line (2026-12-03: what
// Discord and Subway Surfers showed; the cause there is a hypothesis until the logs say so). Write bits for others on
// root's files of a bundle that mobile runs are not wanted either. So every folder becomes 0755, every Mach-O 0755,
// every other file 0644 (links are left alone). Counts the changes; *exe_mode gets the main executable's mode before
// (-1: not seen).
struct mode_fixes { int machos, files, dirs; int exe_mode; };

static void fix_one(NSString *path, BOOL is_main, struct mode_fixes *f) {
  struct stat st;
  const char *p = path.fileSystemRepresentation;
  if (lstat(p, &st) != 0 || S_ISLNK(st.st_mode)) return;
  mode_t want;
  if (S_ISDIR(st.st_mode)) want = 0755;
  else if (S_ISREG(st.st_mode)) want = macho_is_macho(p) ? 0755 : 0644;
  else return;
  if (is_main) f->exe_mode = (int)(st.st_mode & 07777);
  if ((st.st_mode & 07777) == want || chmod(p, want) != 0) return;
  if (S_ISDIR(st.st_mode)) f->dirs++;
  else if (want == 0755) f->machos++;
  else f->files++;
}

static struct mode_fixes fix_modes(NSString *app, NSString *exe) {
  struct mode_fixes f = {0, 0, 0, -1};
  NSString *main_exe = exe ? [app stringByAppendingPathComponent:exe] : nil;
  fix_one(app, NO, &f);
  for (NSString *rel in [NSFileManager.defaultManager enumeratorAtPath:app]) {
    NSString *full = [app stringByAppendingPathComponent:rel];
    fix_one(full, main_exe && [full isEqualToString:main_exe], &f);
  }
  return f;
}

static void say_modes(NSString *what, struct mode_fixes f) {
  if (!f.machos && !f.files && !f.dirs) return;
  yi_log("modes of %@: %d Mach-O(s) set to 0755, %d file(s) to 0644, %d folder(s) to 0755%@", what, f.machos, f.files,
         f.dirs, f.exe_mode >= 0 && (f.exe_mode & 0111) != 0111
           ? [NSString stringWithFormat:@"; the app's executable was %03o (not executable: iOS could not start it)", f.exe_mode]
           : @"");
}

// At boot, one line a bundle whatever happened, so the log tells "it was 755 already" from "finalize did not run".
static void say_bundle_modes(NSString *bundle, NSString *exe, struct mode_fixes f) {
  NSString *was = f.exe_mode < 0 ? @"not found"
                : [NSString stringWithFormat:@"was %03o%@", f.exe_mode,
                   (f.exe_mode & 0111) == 0111 ? @"" : @" (not executable: iOS could not start it)"];
  yi_log("modes of %@: executable %@ %@; set now: %d Mach-O(s) to 0755, %d file(s) to 0644, %d folder(s) to 0755", bundle,
         exe ?: @"(no CFBundleExecutable)", was, f.machos, f.files, f.dirs);
}

static NSString *hex_of(const uint8_t *b, int n) {
  NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
  for (int i = 0; i < n; i++) [s appendFormat:@"%02x", b[i]];
  return s;
}

// ---- write the trust inbox JSON (owner-trust-extra shape) ----
static int write_trust_inbox(NSString *bundle_id, NSArray<NSString *> *cdhashes_hex) {
  mkdirs(YI_TRUST_INBOX, 0755);
  NSDictionary *doc = @{ @"cdhashes": cdhashes_hex, @"category": @0, @"bundle_id": bundle_id };
  NSError *err = nil;
  NSData *json = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingPrettyPrinted error:&err];
  if (!json) { yi_log("trust inbox json: %s", err.localizedDescription.UTF8String); return -1; }
  NSString *path = [NSString stringWithFormat:@"%s/%@.json", YI_TRUST_INBOX, bundle_id];
  if (![json writeToFile:path atomically:YES]) { yi_log("cannot write %s", path.UTF8String); return -1; }
  chmod(path.fileSystemRepresentation, 0644);   // root's alone to write: finalize trusts it again at every boot
  return 0;
}

// ======================================================================================================
// Phase 1: install
// ======================================================================================================
int yi_install(const char *ipa_path) {
  @autoreleasepool {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:@(ipa_path)]) { yi_log("no such file: %s", ipa_path); return 1; }

    mkdirs(YI_WORK, 0755);
    char work_c[PATH_MAX];
    snprintf(work_c, sizeof work_c, "%s/%d", YI_WORK, (int)getpid());
    rm_rf(work_c);
    NSString *work = @(work_c);

    char err[256];
    yi_log("unzipping %s", ipa_path);
    if (unzip_extract(ipa_path, work_c, err, sizeof err) != 0) { yi_log("unzip: %s", err); rm_rf(work_c); return 1; }

    NSString *app = find_dot_app(work);
    if (!app) { yi_log("no Payload/*.app in the .ipa"); rm_rf(work_c); return 1; }

    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Info.plist"]];
    NSString *bundle_id = info[@"CFBundleIdentifier"];
    NSString *exe = info[@"CFBundleExecutable"];
    if (!bundle_id || !exe) { yi_log("Info.plist has no CFBundleIdentifier/CFBundleExecutable"); rm_rf(work_c); return 1; }
    // com.oneios.* are OneiOS's own (the engine's identity among them): an .ipa may not take one.
    if ([bundle_id.lowercaseString hasPrefix:@"com.oneios."]) {
      yi_log("REFUSED: %@ is a OneiOS bundle id; an .ipa may not use com.oneios.*", bundle_id); rm_rf(work_c); return 3;
    }
    yi_log("app %@ (%@)", bundle_id, info[@"CFBundleName"] ?: exe);

    say_modes(@"the .ipa", fix_modes(app, exe));

    NSMutableArray<NSString *> *machos = [NSMutableArray array];
    collect_machos(app, machos);
    if (machos.count == 0) { yi_log("no Mach-O found in the bundle"); rm_rf(work_c); return 1; }

    NSString *main_exe = [app stringByAppendingPathComponent:exe];
    NSMutableArray<NSString *> *cdhashes = [NSMutableArray array];

    for (NSString *m in machos) {
      const char *mc = m.fileSystemRepresentation;

      // 1) thin to arm64e (fallback arm64); refuse an encrypted slice.
      const char *arch = NULL;
      macho_err te = macho_thin(mc, &arch);
      if (te == MACHO_ENCRYPTED) {
        yi_log("REFUSED: %s is still encrypted (cryptid=1). This .ipa is not decrypted; Yumi Installer does not strip DRM.",
              m.lastPathComponent.UTF8String);
        rm_rf(work_c); return 2;
      }
      if (te == MACHO_NOT_MACHO) continue;          // shouldn't happen (we filtered), but be safe
      if (te != MACHO_OK) { yi_log("thin %s: %s", m.lastPathComponent.UTF8String, macho_strerror(te)); rm_rf(work_c); return 1; }

      BOOL is_main = [m isEqualToString:main_exe];

      // 2) re-sign ad-hoc at 4 KiB in-process (clears the platform-binary flag by definition of an ad-hoc
      //    signature). Entitlements are NOT carried in this version: a third-party app runs as a plain
      //    non-platform process under the guest kernel's arm64-nonplatform patch. The signing identifier is the
      //    bundle id for the main executable, else the Mach-O's file name (trust is by CDHash, not identifier).
      uint8_t cd[SIGN_CDHASH_LEN];
      const char *ident = is_main ? bundle_id.UTF8String : m.lastPathComponent.UTF8String;
      sign_err sr = macho_sign_adhoc(mc, ident, cd);
      if (sr != SIGN_OK) { yi_log("sign %s: %s", m.lastPathComponent.UTF8String, sign_strerror(sr)); rm_rf(work_c); return 1; }

      // 3) verify: read the CDHash back from the file we just wrote (catches a malformed signature) and
      //    confirm it matches what the signer reported.
      uint8_t cd2[MACHO_CDHASH_LEN];
      macho_err ce = macho_cdhash(mc, cd2);
      if (ce != MACHO_OK || memcmp(cd, cd2, SIGN_CDHASH_LEN) != 0) {
        yi_log("cdhash readback %s: %s", m.lastPathComponent.UTF8String, ce == MACHO_OK ? "mismatch" : macho_strerror(ce));
        rm_rf(work_c); return 1; }
      [cdhashes addObject:hex_of(cd, SIGN_CDHASH_LEN)];
      yi_log("signed %-28s %s", m.lastPathComponent.UTF8String, arch);
    }

    // 5) trust inbox (xnuhost folds these into the owner trust module at the next boot).
    if (write_trust_inbox(bundle_id, cdhashes) != 0) { rm_rf(work_c); return 1; }

    // 6) place the bundle where oneios-appreg finds it at the next boot (YI_APPS_ROOT), replacing an older copy.
    mkdirs(YI_APPS_ROOT, 0755);
    NSString *dest_app = [@(YI_APPS_ROOT) stringByAppendingPathComponent:app.lastPathComponent];
    if ([fm fileExistsAtPath:dest_app]) rm_rf(dest_app.fileSystemRepresentation);
    NSError *mv = nil;
    if (![fm moveItemAtPath:app toPath:dest_app error:&mv]) { yi_log("place bundle: %s", mv.localizedDescription.UTF8String);
      rm_rf(work_c); return 1; }
    yi_log("placed %@", dest_app);

    // 7) pending marker for phase 2 (registration after the restart makes the CDHashes valid).
    mkdirs(YI_PENDING, 0755);
    NSDictionary *marker = @{ @"bundle_id": bundle_id, @"app_path": dest_app };
    NSString *marker_path = [NSString stringWithFormat:@"%s/%@.plist", YI_PENDING, bundle_id];
    [marker writeToFile:marker_path atomically:YES];

    rm_rf(work_c);
    yi_record_install(bundle_id, info, dest_app, cdhashes);

    // 8) trust it in the running kernel (patch 0094) and register it now; else it runs from the next boot.
    if (yi_trust_now(cdhashes) == 0) {
      yi_log("registering %@ now (oneios-appreg)", bundle_id);
      yi_run_appreg();
      NSString *view = [@"/Applications" stringByAppendingPathComponent:dest_app.lastPathComponent];
      if ([fm fileExistsAtPath:view]) {
        [fm removeItemAtPath:marker_path error:nil];
        yi_log("installed %@ — %lu Mach-O(s); it is on the Home Screen now", bundle_id, (unsigned long)cdhashes.count);
        yi_log("status: ready");
        return 0;
      }
      yi_log("%@ is trusted but not visible at %@ yet: it appears at the next boot", bundle_id, view);
    }
    yi_log("staged %@ — %lu Mach-O(s) trusted. It runs from the next guest boot.", bundle_id, (unsigned long)cdhashes.count);
    if (yi_request_restart() != 0)
      yi_log("could not leave the restart note: restart the guest to finish installing %@.", bundle_id);
    yi_log("status: restart");
    return 0;
  }
}

// ======================================================================================================
// Phase 2: finalize (run at boot, after xnuhost injected the new CDHashes)
// ======================================================================================================
int yi_finalize(void) {
  @autoreleasepool {
    NSFileManager *fm = NSFileManager.defaultManager;
    // First of all, before an icon can be tapped: the installed apps' CDHashes into this boot's kernel (manage.m).
    yi_trust_installed();
    // The modes of the apps installed before fix_modes, in the three places their bundle is: ours and oneios-appreg's
    // two copies (the view over /Applications, the staged system apps). Only bundles Yumi Installer recorded.
    for (NSString *name in [fm contentsOfDirectoryAtPath:@(YI_INSTALLED) error:nil]) {
      if (![name.pathExtension isEqualToString:@"plist"]) continue;
      NSDictionary *r = [NSDictionary dictionaryWithContentsOfFile:[@(YI_INSTALLED) stringByAppendingPathComponent:name]];
      NSString *leaf = [r[@"app_path"] isKindOfClass:[NSString class]] ? [r[@"app_path"] lastPathComponent] : nil;
      if (![leaf hasSuffix:@".app"] || [leaf hasPrefix:@"."]) continue;
      NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                            [[@(YI_APPS_ROOT) stringByAppendingPathComponent:leaf] stringByAppendingPathComponent:@"Info.plist"]];
      NSString *exe = [info[@"CFBundleExecutable"] isKindOfClass:[NSString class]] ? info[@"CFBundleExecutable"] : nil;
      for (NSString *dir in @[ @(YI_APPS_ROOT), @"/private/var/oneios/appsview", @"/private/var/staged_system_apps" ]) {
        NSString *bundle = [dir stringByAppendingPathComponent:leaf];
        BOOL is_dir = NO;
        if ([fm fileExistsAtPath:bundle isDirectory:&is_dir] && is_dir) say_bundle_modes(bundle, exe, fix_modes(bundle, exe));
      }
    }
    NSArray *pend = [fm contentsOfDirectoryAtPath:@(YI_PENDING) error:nil];
    if (pend.count == 0) return 0;
    int failures = 0;
    for (NSString *name in pend) {
      if (![name.pathExtension isEqualToString:@"plist"]) continue;
      NSString *mp = [@(YI_PENDING) stringByAppendingPathComponent:name];
      NSDictionary *m = [NSDictionary dictionaryWithContentsOfFile:mp];
      NSString *app_path = m[@"app_path"], *bundle_id = m[@"bundle_id"];
      if (!app_path || !bundle_id) { yi_log("%@: no app_path/bundle_id: marker dropped", name); [fm removeItemAtPath:mp error:nil]; continue; }
      if (![fm fileExistsAtPath:app_path]) {
        yi_log("%@: %@ is gone: marker dropped (install it again)", bundle_id, app_path);
        [fm removeItemAtPath:mp error:nil]; continue;
      }
      // oneios-appreg registers the bundles of YI_APPS_ROOT at every boot, through the kernel's view over
      // /Applications; this only reports whether the app is there yet and keeps the marker until it is.
      NSString *view = [@"/Applications" stringByAppendingPathComponent:app_path.lastPathComponent];
      if ([fm fileExistsAtPath:view]) {
        yi_log("%@: visible at %@ (oneios-appreg registers it): installed", bundle_id, view);
        [fm removeItemAtPath:mp error:nil];
      } else {
        failures++;
        yi_log("%@: %@ placed, not yet visible at %@ (oneios-appreg copies it at boot): kept pending", bundle_id, app_path, view);
      }
    }
    return failures ? 1 : 0;
  }
}

static int usage(void) {
  fprintf(stderr,
    "usage: yumi-installerd install FILE.ipa   install a decrypted .ipa; it runs from the next guest boot\n"
    "       yumi-installerd finalize           trust the installed apps again, report the pending installs (run at boot)\n"
    "       yumi-installerd daemon             serve Yumi Installer (the app) on %s\n", YI_SOCKET);
  return 2;
}

int main(int argc, char **argv) {
  umask(022);   // what root writes here (records, the trust inbox) nobody else may write: they become trust at boot
  if (argc < 2) return usage();
  if (!strcmp(argv[1], "install") && argc == 3) return yi_install(argv[2]);
  if (!strcmp(argv[1], "finalize") && argc == 2) return yi_finalize();
  if (!strcmp(argv[1], "daemon") && argc == 2) return yi_daemon();
  return usage();
}
