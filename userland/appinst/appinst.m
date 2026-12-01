// appinst — on-device .ipa installer for the OneiOS guest. See appinst.h for the two-phase contract and README.md.
//
// Hard rule: the input .ipa must already be DECRYPTED. appinst never strips FairPlay/DRM. A still-encrypted
// slice (cryptid=1) is detected and the install is refused.
#import <Foundation/Foundation.h>

#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include "appinst.h"
#include "macho.h"
#include "sign.h"
#include "unzip.h"


static void logln(const char *fmt, ...) {
  va_list ap; va_start(ap, fmt);
  fprintf(stderr, "appinst: ");
  vfprintf(stderr, fmt, ap);
  fputc('\n', stderr);
  va_end(ap);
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
  if (mkdir_ok(tmp, mode) != 0) { logln("mkdir %s: %s", tmp, strerror(errno)); return -1; }
  return 0;
}

static void rm_rf(const char *path) {
  // the guest has no /bin/rm: remove in-process
  [NSFileManager.defaultManager removeItemAtPath:@(path) error:nil];
}

// Recursively chown a tree. The data container must belong to mobile (uid/gid 501) or the app cannot write it.
static void chown_r(const char *path, uid_t uid, gid_t gid) {
  lchown(path, uid, gid);
  DIR *d = opendir(path);
  if (!d) return;
  struct dirent *e;
  while ((e = readdir(d))) {
    if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
    char child[PATH_MAX];
    snprintf(child, sizeof child, "%s/%s", path, e->d_name);
    struct stat st;
    if (lstat(child, &st) == 0 && S_ISDIR(st.st_mode)) chown_r(child, uid, gid);
    else lchown(child, uid, gid);
  }
  closedir(d);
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

static NSString *hex_of(const uint8_t *b, int n) {
  NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
  for (int i = 0; i < n; i++) [s appendFormat:@"%02x", b[i]];
  return s;
}

// ---- write the trust inbox JSON (owner-trust-extra shape) ----
static int write_trust_inbox(NSString *bundle_id, NSArray<NSString *> *cdhashes_hex) {
  mkdirs(APPINST_TRUST_INBOX, 0755);
  NSDictionary *doc = @{ @"cdhashes": cdhashes_hex, @"category": @0, @"bundle_id": bundle_id };
  NSError *err = nil;
  NSData *json = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingPrettyPrinted error:&err];
  if (!json) { logln("trust inbox json: %s", err.localizedDescription.UTF8String); return -1; }
  NSString *path = [NSString stringWithFormat:@"%s/%@.json", APPINST_TRUST_INBOX, bundle_id];
  if (![json writeToFile:path atomically:YES]) { logln("cannot write %s", path.UTF8String); return -1; }
  return 0;
}

// ======================================================================================================
// Phase 1: install
// ======================================================================================================
int appinst_install(const char *ipa_path) {
  @autoreleasepool {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:@(ipa_path)]) { logln("no such file: %s", ipa_path); return 1; }

    mkdirs(APPINST_WORK, 0755);
    char work_c[PATH_MAX];
    snprintf(work_c, sizeof work_c, "%s/%d", APPINST_WORK, (int)getpid());
    rm_rf(work_c);
    NSString *work = @(work_c);

    char err[256];
    logln("unzipping %s", ipa_path);
    if (unzip_extract(ipa_path, work_c, err, sizeof err) != 0) { logln("unzip: %s", err); rm_rf(work_c); return 1; }

    NSString *app = find_dot_app(work);
    if (!app) { logln("no Payload/*.app in the .ipa"); rm_rf(work_c); return 1; }

    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Info.plist"]];
    NSString *bundle_id = info[@"CFBundleIdentifier"];
    NSString *exe = info[@"CFBundleExecutable"];
    if (!bundle_id || !exe) { logln("Info.plist has no CFBundleIdentifier/CFBundleExecutable"); rm_rf(work_c); return 1; }
    logln("app %@ (%@)", bundle_id, info[@"CFBundleName"] ?: exe);

    NSMutableArray<NSString *> *machos = [NSMutableArray array];
    collect_machos(app, machos);
    if (machos.count == 0) { logln("no Mach-O found in the bundle"); rm_rf(work_c); return 1; }

    NSString *main_exe = [app stringByAppendingPathComponent:exe];
    NSMutableArray<NSString *> *cdhashes = [NSMutableArray array];

    for (NSString *m in machos) {
      const char *mc = m.fileSystemRepresentation;

      // 1) thin to arm64e (fallback arm64); refuse an encrypted slice.
      const char *arch = NULL;
      macho_err te = macho_thin(mc, &arch);
      if (te == MACHO_ENCRYPTED) {
        logln("REFUSED: %s is still encrypted (cryptid=1). This .ipa is not decrypted; appinst does not strip DRM.",
              m.lastPathComponent.UTF8String);
        rm_rf(work_c); return 2;
      }
      if (te == MACHO_NOT_MACHO) continue;          // shouldn't happen (we filtered), but be safe
      if (te != MACHO_OK) { logln("thin %s: %s", m.lastPathComponent.UTF8String, macho_strerror(te)); rm_rf(work_c); return 1; }

      BOOL is_main = [m isEqualToString:main_exe];

      // 2) re-sign ad-hoc at 4 KiB in-process (clears the platform-binary flag by definition of an ad-hoc
      //    signature). Entitlements are NOT carried in this version: a third-party app runs as a plain
      //    non-platform process under the guest kernel's arm64-nonplatform patch. The signing identifier is the
      //    bundle id for the main executable, else the Mach-O's file name (trust is by CDHash, not identifier).
      uint8_t cd[SIGN_CDHASH_LEN];
      const char *ident = is_main ? bundle_id.UTF8String : m.lastPathComponent.UTF8String;
      sign_err sr = macho_sign_adhoc(mc, ident, cd);
      if (sr != SIGN_OK) { logln("sign %s: %s", m.lastPathComponent.UTF8String, sign_strerror(sr)); rm_rf(work_c); return 1; }

      // 3) verify: read the CDHash back from the file we just wrote (catches a malformed signature) and
      //    confirm it matches what the signer reported.
      uint8_t cd2[MACHO_CDHASH_LEN];
      macho_err ce = macho_cdhash(mc, cd2);
      if (ce != MACHO_OK || memcmp(cd, cd2, SIGN_CDHASH_LEN) != 0) {
        logln("cdhash readback %s: %s", m.lastPathComponent.UTF8String, ce == MACHO_OK ? "mismatch" : macho_strerror(ce));
        rm_rf(work_c); return 1; }
      [cdhashes addObject:hex_of(cd, SIGN_CDHASH_LEN)];
      logln("signed %-28s %s", m.lastPathComponent.UTF8String, arch);
    }

    // 5) trust inbox (xnuhost folds these into the owner trust module at the next boot).
    if (write_trust_inbox(bundle_id, cdhashes) != 0) { rm_rf(work_c); return 1; }

    // 6) place the bundle under a fresh container UUID and pre-create the data container.
    NSString *bundle_uuid = NSUUID.UUID.UUIDString;
    NSString *data_uuid = NSUUID.UUID.UUIDString;
    NSString *dest_dir = [@(APPINST_BUNDLE_ROOT) stringByAppendingPathComponent:bundle_uuid];
    mkdirs(dest_dir.fileSystemRepresentation, 0755);
    NSString *dest_app = [dest_dir stringByAppendingPathComponent:app.lastPathComponent];
    NSError *mv = nil;
    if (![fm moveItemAtPath:app toPath:dest_app error:&mv]) { logln("place bundle: %s", mv.localizedDescription.UTF8String);
      rm_rf(work_c); return 1; }

    NSString *data_dir = [@(APPINST_DATA_ROOT) stringByAppendingPathComponent:data_uuid];
    for (NSString *sub in @[@"Documents", @"Library", @"Library/Caches", @"Library/Preferences", @"tmp", @"SystemData"])
      mkdirs([data_dir stringByAppendingPathComponent:sub].fileSystemRepresentation, 0755);
    chown_r(data_dir.fileSystemRepresentation, 501, 501);   // mobile owns its data container

    // 7) pending marker for phase 2 (registration after the restart makes the CDHashes valid).
    mkdirs(APPINST_PENDING, 0755);
    NSDictionary *marker = @{ @"bundle_id": bundle_id, @"app_path": dest_app, @"data_path": data_dir,
                              @"bundle_uuid": bundle_uuid, @"data_uuid": data_uuid };
    NSString *marker_path = [NSString stringWithFormat:@"%s/%@.plist", APPINST_PENDING, bundle_id];
    [marker writeToFile:marker_path atomically:YES];

    rm_rf(work_c);
    logln("staged %@ — %lu Mach-O(s) trusted. Restart the guest to finish.", bundle_id, (unsigned long)cdhashes.count);

    // 8) ask for the guest-VM restart that commits the trust cache.
    if (appinst_request_restart() != 0)
      logln("could not request a restart automatically — restart the guest VM to finish installing %@.", bundle_id);
    return 0;
  }
}

// ======================================================================================================
// Phase 2: finalize (run at boot, after xnuhost injected the new CDHashes)
// ======================================================================================================
int appinst_finalize(void) {
  @autoreleasepool {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *pend = [fm contentsOfDirectoryAtPath:@(APPINST_PENDING) error:nil];
    if (pend.count == 0) return 0;
    int failures = 0;
    for (NSString *name in pend) {
      if (![name.pathExtension isEqualToString:@"plist"]) continue;
      NSString *mp = [@(APPINST_PENDING) stringByAppendingPathComponent:name];
      NSDictionary *m = [NSDictionary dictionaryWithContentsOfFile:mp];
      NSString *app_path = m[@"app_path"], *bundle_id = m[@"bundle_id"];
      if (!app_path || !bundle_id || ![fm fileExistsAtPath:app_path]) { [fm removeItemAtPath:mp error:nil]; continue; }
      char err[256] = {0};
      logln("registering %@", bundle_id);
      if (appinst_register_bundle(app_path.fileSystemRepresentation, bundle_id.fileSystemRepresentation, err, sizeof err) == 0) {
        [fm removeItemAtPath:mp error:nil];
        logln("installed %@", bundle_id);
      } else {
        failures++;
        logln("register %@ failed: %s (left pending; will retry next boot)", bundle_id, err);
      }
    }
    return failures ? 1 : 0;
  }
}

static int usage(void) {
  fprintf(stderr,
    "usage: appinst install FILE.ipa    stage a decrypted .ipa (phase 1), then request a guest restart\n"
    "       appinst finalize            register staged apps after the restart (phase 2; run at boot)\n"
    "       appinst serve [PORT]        localhost install page (default %d)\n", APPINST_HTTP_PORT);
  return 2;
}

int main(int argc, char **argv) {
  if (argc < 2) return usage();
  if (!strcmp(argv[1], "install") && argc == 3) return appinst_install(argv[2]);
  if (!strcmp(argv[1], "finalize") && argc == 2) return appinst_finalize();
  if (!strcmp(argv[1], "serve")) return appinst_serve(argc >= 3 ? atoi(argv[2]) : APPINST_HTTP_PORT);
  return usage();
}
