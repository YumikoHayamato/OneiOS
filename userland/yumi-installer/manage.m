// manage.m — what the engine does around an install: trust now (no restart), register now, list and uninstall.
//
// Trust now: the kernel (patch 0094) takes an owner trust module while the guest runs, from this engine only
// (sysctl security.codesigning.trustcaches.oneios_owner_add). The module is the boot owner module's shape: version 2,
// entries sorted, each a 20-byte CDHash with hash type 2, UUID = the first 16 bytes of the SHA-256 of the entries.
// On a kernel without 0094 the sysctl is absent and the app runs from the next boot (the trust inbox), as before.
//
// Register now: oneios-appreg (userland/apps) copies each bundle of YI_APPS_ROOT into the view over /Applications and
// registers it with LaunchServices; the engine runs it right after a trusted install instead of waiting for a boot.
//
// The installed list: one plist per app in YI_INSTALLED (bundle id, name, version, path, CDHashes, date).
#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fts.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include "engine.h"

extern char **environ;

static int hex_nibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

static int entry_order(const void *a, const void *b) { return memcmp(a, b, 20); }

int yi_trust_now(NSArray<NSString *> *cdhashes) {
  size_t n = cdhashes.count;
  if (n == 0 || n > 4096) return -1;
  size_t len = 24 + n * 24;
  uint8_t *m = calloc(1, len);
  if (!m) return -1;
  for (size_t i = 0; i < n; i++) {
    const char *h = cdhashes[i].UTF8String;
    uint8_t *e = m + 24 + i * 24;
    if (strlen(h) != 40) { free(m); return -1; }
    for (int k = 0; k < 20; k++) {
      int hi = hex_nibble(h[2 * k]), lo = hex_nibble(h[2 * k + 1]);
      if (hi < 0 || lo < 0) { free(m); return -1; }
      e[k] = (uint8_t)(hi << 4 | lo);
    }
    e[20] = 2;   // SHA-256 code directory
  }
  qsort(m + 24, n, 24, entry_order);
  size_t kept = 1;   // drop duplicates (a Mach-O signed twice the same way)
  for (size_t i = 1; i < n; i++)
    if (memcmp(m + 24 + (kept - 1) * 24, m + 24 + i * 24, 20)) memmove(m + 24 + kept++ * 24, m + 24 + i * 24, 24);
  n = kept;
  len = 24 + n * 24;
  uint8_t digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(m + 24, (CC_LONG)(n * 24), digest);
  m[0] = 2;
  memcpy(m + 4, digest, 16);
  m[20] = (uint8_t)n; m[21] = (uint8_t)(n >> 8); m[22] = (uint8_t)(n >> 16); m[23] = (uint8_t)(n >> 24);
  int rc = sysctlbyname("security.codesigning.trustcaches.oneios_owner_add", NULL, NULL, m, len);
  int e = errno;
  free(m);
  if (rc == 0) { yi_log("trusted now: %lu CDHash(es) loaded into the running kernel", (unsigned long)n); return 0; }
  if (e == EEXIST) { yi_log("trusted now: the kernel has these CDHashes already"); return 0; }
  if (e == ENOENT) yi_log("this kernel cannot trust at runtime (no 0094): the app runs from the next boot");
  else yi_log("runtime trust refused: %s: the app runs from the next boot", strerror(e));
  return -1;
}

// Runs oneios-appreg once and waits (it talks to lsd: up to a minute on a busy first boot).
int yi_run_appreg(void) {
  const char *exe = YI_APPS_ROOT "/oneios-appreg";
  if (access(exe, X_OK) != 0) { yi_log("no %s: the app is registered at the next boot", exe); return -1; }
  pid_t pid;
  const char *argv[] = { exe, NULL };
  int rc = posix_spawn(&pid, exe, NULL, NULL, (char *const *)argv, environ);
  if (rc != 0) { yi_log("oneios-appreg: %s", strerror(rc)); return -1; }
  for (int waited = 0; waited < 120; waited++) {
    int status = 0;
    pid_t r = waitpid(pid, &status, WNOHANG);
    if (r == pid) return WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : -1;
    if (r < 0) return -1;
    sleep(1);
  }
  kill(pid, SIGTERM);
  yi_log("oneios-appreg did not finish in 120 s");
  return -1;
}

static unsigned long long tree_bytes(NSString *path) {
  char *paths[] = { (char *)path.fileSystemRepresentation, NULL };
  FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
  if (!fts) return 0;
  unsigned long long total = 0;
  FTSENT *e;
  while ((e = fts_read(fts))) if (e->fts_info == FTS_F && e->fts_statp) total += (unsigned long long)e->fts_statp->st_blocks * 512;
  fts_close(fts);
  return total;
}

void yi_record_install(NSString *bundle_id, NSDictionary *info, NSString *app_path, NSArray<NSString *> *cdhashes) {
  mkdir(YI_ROOT, 0755);
  mkdir(YI_INSTALLED, 0755);
  NSDictionary *rec = @{
    @"bundle_id": bundle_id,
    @"name": info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: bundle_id,
    @"version": info[@"CFBundleShortVersionString"] ?: info[@"CFBundleVersion"] ?: @"?",
    @"app_path": app_path,
    @"cdhashes": cdhashes,
    @"installed": [NSDate date],
  };
  [rec writeToFile:[NSString stringWithFormat:@"%s/%@.plist", YI_INSTALLED, bundle_id] atomically:YES];
}

// One line per installed app, tab-separated: bundle id, name, version, bytes, path.
// Apps in YI_APPS_ROOT that no record names and that are not OneiOS's own (com.oneios.*): the ones the first
// installer (appinst, 2026-12-01) placed before records existed, such as Delta. Recorded here so the list shows them
// and Uninstall works (iOS offers only "Remove from Home Screen" for them: they live in /Applications).
static void adopt_untracked(void) {
  NSFileManager *fm = [NSFileManager defaultManager];
  for (NSString *n in [fm contentsOfDirectoryAtPath:@(YI_APPS_ROOT) error:nil]) {
    if (![n hasSuffix:@".app"]) continue;
    NSString *path = [@(YI_APPS_ROOT) stringByAppendingPathComponent:n];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
    NSString *bid = info[@"CFBundleIdentifier"];
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0 || [bid hasPrefix:@"com.oneios."] || [bid containsString:@"/"]) continue;
    if ([fm fileExistsAtPath:[NSString stringWithFormat:@"%s/%@.plist", YI_INSTALLED, bid]]) continue;
    yi_record_install(bid, info, path, @[]);
  }
}

int yi_list(int fd) {
  @autoreleasepool {
    adopt_untracked();
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@(YI_INSTALLED) error:nil];
    for (NSString *n in [names sortedArrayUsingSelector:@selector(compare:)]) {
      if (![n.pathExtension isEqualToString:@"plist"]) continue;
      NSDictionary *r = [NSDictionary dictionaryWithContentsOfFile:[@(YI_INSTALLED) stringByAppendingPathComponent:n]];
      NSString *path = r[@"app_path"];
      if (!r[@"bundle_id"] || !path) continue;
      BOOL there = [[NSFileManager defaultManager] fileExistsAtPath:path];
      dprintf(fd, "app\t%s\t%s\t%s\t%llu\t%s\n", [r[@"bundle_id"] UTF8String], [r[@"name"] UTF8String], [r[@"version"] UTF8String],
              there ? tree_bytes(path) : 0ULL, there ? path.UTF8String : "-");
    }
    return 0;
  }
}

int yi_uninstall(const char *bundle_id_c) {
  @autoreleasepool {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bid = @(bundle_id_c);
    NSString *recp = [NSString stringWithFormat:@"%s/%@.plist", YI_INSTALLED, bid];
    NSDictionary *r = [NSDictionary dictionaryWithContentsOfFile:recp];
    if (!r) { yi_log("%@ was not installed by Yumi Installer", bid); return 1; }
    NSString *name = [r[@"app_path"] lastPathComponent];
    if (name.length == 0 || [name containsString:@"/"] || ![name hasSuffix:@".app"]) { yi_log("%@: bad record", bid); return 1; }
    char err[256] = {0};
    if (yi_unregister_bundle([@"/Applications" stringByAppendingPathComponent:name].fileSystemRepresentation, err, sizeof err) != 0)
      yi_log("LaunchServices: %s (the icon goes at the next boot)", err);
    for (NSString *dir in @[ @(YI_APPS_ROOT), @"/private/var/oneios/appsview", @"/private/var/staged_system_apps" ]) {
      NSString *p = [dir stringByAppendingPathComponent:name];
      if ([fm fileExistsAtPath:p]) { [fm removeItemAtPath:p error:nil]; yi_log("removed %@", p); }
    }
    [fm removeItemAtPath:[NSString stringWithFormat:@"%s/%@.json", YI_TRUST_INBOX, bid] error:nil];
    [fm removeItemAtPath:[NSString stringWithFormat:@"%s/%@.plist", YI_PENDING, bid] error:nil];
    [fm removeItemAtPath:recp error:nil];
    yi_log("uninstalled %@", bid);
    return 0;
  }
}
