// manage.m — what the engine does around an install: trust now (no restart), register now, list and uninstall.
//
// Trust now: the kernel (patch 0094) takes an owner trust module while the guest runs, from this engine only
// (sysctl security.codesigning.trustcaches.oneios_owner_add). The module is the boot owner module's shape: version 2,
// entries sorted, each a 20-byte CDHash with hash type 2, UUID = the first 16 bytes of the SHA-256 of the entries.
// On a kernel without 0094 the sysctl is absent and the app runs from the next boot (the trust inbox), as before.
//
// Trust again at boot: that runtime trust ends with the guest, so `finalize` loads the CDHashes of every installed
// app again at each boot (yi_trust_installed), from the lists kept on the Data volume.
//
// Register now: oneios-appreg (userland/apps) copies each bundle of YI_APPS_ROOT into the view over /Applications and
// registers it with LaunchServices; the engine runs it right after a trusted install instead of waiting for a boot.
//
// The installed list: one plist per app in YI_INSTALLED (bundle id, name, version, path, CDHashes, date).
#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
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

#define YI_TRUST_MODULE_MAX 4096   // the kernel's limit of entries a runtime module (0094, ONEIOS_OWNER_ADD_MAX)

static int entry_order(const void *a, const void *b) { return memcmp(a, b, 20); }

// Builds one owner module of the CDHashes (40 hex digits each) and hands it to the kernel. 0: loaded, or the kernel
// has this very module already (*had_it = 1); -1 with *err the errno (0: a bad list, nothing was asked).
static int load_owner_module(NSArray<NSString *> *cdhashes, size_t *loaded, int *had_it, int *err) {
  size_t n = cdhashes.count;
  *loaded = 0; *had_it = 0; *err = 0;
  if (n == 0 || n > YI_TRUST_MODULE_MAX) return -1;
  size_t len = 24 + n * 24;
  uint8_t *m = calloc(1, len);
  if (!m) return -1;
  for (size_t i = 0; i < n; i++) {
    const char *h = cdhashes[i].UTF8String;
    uint8_t *e = m + 24 + i * 24;
    if (!h || strlen(h) != 40) { free(m); return -1; }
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
  *loaded = n;
  if (rc == 0) return 0;
  if (e == EEXIST) { *had_it = 1; return 0; }
  *err = e;
  return -1;
}

int yi_trust_now(NSArray<NSString *> *cdhashes) {
  size_t n = 0; int had_it = 0, e = 0;
  if (load_owner_module(cdhashes, &n, &had_it, &e) == 0) {
    if (had_it) yi_log("trusted now: the kernel has these CDHashes already");
    else yi_log("trusted now: %lu CDHash(es) loaded into the running kernel", (unsigned long)n);
    return 0;
  }
  if (e == 0) return -1;
  if (e == ENOENT) yi_log("this kernel cannot trust at runtime (no 0094): the app runs from the next boot");
  else yi_log("runtime trust refused: %s: the app runs from the next boot", strerror(e));
  return -1;
}

// ---- trust again at boot ----
// The kernel's runtime trust (0094) lasts until the guest stops, and the boot Image knows only the CDHashes the PC
// folded into it when the Image was made (xnuloader-crosvm --trust-inbox, from a copy of the inbox that the sessions
// since 2026-12-01 never refreshed: Delta and Feather). So after a restart every other installed app was refused at
// exec ("AMFI: ... is adhoc signed", "load code signature error 4", sessions run-gl1c and run-gl2 of 2026-12-04) until
// it was installed again. The lists are on the Data volume, which a new image set does not touch: each app's inbox
// file and its record. finalize hands them back to the kernel at every boot, as one module (the kernel takes 64
// runtime modules a boot), before anybody can tap an icon.

static BOOL is_cdhash_hex(id o) {
  if (![o isKindOfClass:[NSString class]] || [(NSString *)o length] != 40) return NO;
  const char *h = [(NSString *)o UTF8String];
  if (!h || strlen(h) != 40) return NO;
  for (int k = 0; k < 40; k++) if (hex_nibble(h[k]) < 0) return NO;
  return YES;
}

// A list file is taken only as root wrote it: a regular file (not a link) of root's that nobody else can write, in a
// folder of the same kind. The engine runs as root and apps as mobile: a file an app could write must not become trust.
static BOOL root_only_dir(const char *dir) {
  struct stat st;
  return lstat(dir, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == 0 && !(st.st_mode & (S_IWGRP | S_IWOTH));
}

// why: what was wrong, for the log ("" when the file was read).
static NSData *read_root_file(NSString *path, char *why, size_t whysz) {
  why[0] = 0;
  int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0) { snprintf(why, whysz, "%s", strerror(errno)); return nil; }
  struct stat st = {0};
  NSData *data = nil;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0 || (st.st_mode & (S_IWGRP | S_IWOTH))) {
    snprintf(why, whysz, "not a file only root writes (mode %o, uid %d)", (unsigned)(st.st_mode & 07777), (int)st.st_uid);
  } else if (st.st_size <= 0 || st.st_size > (1 << 20)) {
    snprintf(why, whysz, "%lld bytes", (long long)st.st_size);
  } else {
    NSMutableData *d = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
    ssize_t got = read(fd, d.mutableBytes, (size_t)st.st_size);
    if (got == st.st_size) data = d;
    else snprintf(why, whysz, "short read");
  }
  close(fd);
  return data;
}

// The "cdhashes" array of a record or an inbox file (nil: it has none).
static NSArray *cdhash_list(id doc) {
  if (![doc isKindOfClass:[NSDictionary class]]) return nil;
  id list = ((NSDictionary *)doc)[@"cdhashes"];
  return [list isKindOfClass:[NSArray class]] ? (NSArray *)list : nil;
}

// Adds the well-formed CDHashes of list (lower case) to all; *bad counts the entries that are not.
static void add_cdhashes(NSArray *list, NSMutableOrderedSet<NSString *> *all, unsigned *bad) {
  for (id o in list) {
    if (!is_cdhash_hex(o)) { (*bad)++; continue; }
    NSString *h = [(NSString *)o lowercaseString];
    [all addObject:h];
  }
}

int yi_trust_installed(void) {
  @autoreleasepool {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableOrderedSet<NSString *> *all = [NSMutableOrderedSet orderedSet];
    unsigned apps = 0, bad = 0, refused = 0;
    char why[128];

    // 1) the records: what Yumi Installer installed and has not uninstalled
    NSMutableSet<NSString *> *listed = [NSMutableSet set];   // bundle ids that gave CDHashes
    NSMutableArray<NSString *> *without = [NSMutableArray array];
    if (root_only_dir(YI_INSTALLED)) {
      for (NSString *name in [[fm contentsOfDirectoryAtPath:@(YI_INSTALLED) error:nil] sortedArrayUsingSelector:@selector(compare:)]) {
        if (![name.pathExtension isEqualToString:@"plist"]) continue;
        NSString *bid = name.stringByDeletingPathExtension;
        NSData *d = read_root_file([@(YI_INSTALLED) stringByAppendingPathComponent:name], why, sizeof why);
        id r = d ? [NSPropertyListSerialization propertyListWithData:d options:NSPropertyListImmutable format:NULL error:nil] : nil;
        if (![r isKindOfClass:[NSDictionary class]]) {
          refused++;
          yi_log("trust at boot: record %@ not read: %s", name, why[0] ? why : "not a property list");
          continue;
        }
        NSArray *list = cdhash_list(r);
        if (list.count) { add_cdhashes(list, all, &bad); [listed addObject:bid]; apps++; }
        else [without addObject:bid];
      }
    } else if ([fm fileExistsAtPath:@(YI_INSTALLED)]) {
      yi_log("trust at boot: %s is not a folder only root writes: not read", YI_INSTALLED);
    }

    // 2) the trust inbox: the same lists, and the apps placed before records existed (appinst, 2026-12-01)
    if (root_only_dir(YI_TRUST_INBOX)) {
      for (NSString *name in [[fm contentsOfDirectoryAtPath:@(YI_TRUST_INBOX) error:nil] sortedArrayUsingSelector:@selector(compare:)]) {
        if (![name.pathExtension isEqualToString:@"json"]) continue;
        NSString *bid = name.stringByDeletingPathExtension;
        NSData *d = read_root_file([@(YI_TRUST_INBOX) stringByAppendingPathComponent:name], why, sizeof why);
        id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if (![j isKindOfClass:[NSDictionary class]]) {
          refused++;
          yi_log("trust at boot: inbox file %@ not read: %s", name, why[0] ? why : "not JSON");
          continue;
        }
        NSArray *list = cdhash_list(j);
        if (!list.count) continue;
        add_cdhashes(list, all, &bad);
        if (![listed containsObject:bid]) { [listed addObject:bid]; apps++; }
      }
    } else if ([fm fileExistsAtPath:@(YI_TRUST_INBOX)]) {
      yi_log("trust at boot: %s is not a folder only root writes: not read", YI_TRUST_INBOX);
    }

    for (NSString *bid in without)
      if (![listed containsObject:bid])
        yi_log("trust at boot: %@ has no CDHashes on record: if it does not open, install it again", bid);
    if (bad) yi_log("trust at boot: %u entr%s that are not CDHashes (40 hex digits) left out", bad, bad == 1 ? "y" : "ies");
    if (all.count == 0) { yi_log("trust at boot: no installed app to trust (%u list file(s) not read)", refused); return 0; }

    // 3) one module (more only past the kernel's 4096 entries a module)
    NSArray<NSString *> *hashes = all.array;
    int rc = 0;
    for (NSUInteger at = 0; at < hashes.count; at += YI_TRUST_MODULE_MAX) {
      NSArray<NSString *> *part = [hashes subarrayWithRange:NSMakeRange(at, MIN((NSUInteger)YI_TRUST_MODULE_MAX, hashes.count - at))];
      size_t n = 0; int had_it = 0, e = 0;
      if (load_owner_module(part, &n, &had_it, &e) == 0) {
        yi_log("trust at boot: %lu CDHash(es) of %u installed app(s) %s", (unsigned long)n, apps,
               had_it ? "are in the running kernel already" : "loaded into the running kernel");
      } else {
        rc = -1;
        if (e == ENOENT) yi_log("trust at boot: this kernel cannot trust at runtime (no 0094): %lu CDHash(es) of %u app(s) "
                                "are trusted only if the boot Image has them (--trust-inbox)", (unsigned long)part.count, apps);
        else yi_log("trust at boot: the kernel refused %lu CDHash(es) of %u app(s): %s: the apps installed here do not "
                    "open until they are installed again", (unsigned long)part.count, apps, e ? strerror(e) : "a bad list");
      }
    }
    return rc;
  }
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
  NSString *recp = [NSString stringWithFormat:@"%s/%@.plist", YI_INSTALLED, bundle_id];
  [rec writeToFile:recp atomically:YES];
  chmod(recp.fileSystemRepresentation, 0644);   // root's alone to write: yi_trust_installed reads it at every boot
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
