// yumi-installerd daemon — the channel between Yumi Installer (the app) and the engine.
//
// A UNIX socket at YI_SOCKET, mode 0666 because the app runs as mobile. Who may use it is not the file mode: for each
// connection the kernel gives the peer's audit token (LOCAL_PEERTOKEN) and, from it, the CDHash of the peer's
// executable (csops_audittoken CS_OPS_CDHASH). Only YI_CLIENT_CDHASH — the app, signed by the same build and trusted
// by the owner trust list — is served; anything else gets "refused" and nothing runs. There is no network listener
// (the old serve.m page on 127.0.0.1:8088 let any web page post an .ipa).
//
// Protocol, one request a connection:
//   app -> "ping\n"               engine -> "ok yumi-installerd\n"
//   app -> "install PATH\n"       engine -> the install's log lines ("status: ready" = on the Home Screen now,
//                                 "status: restart" = from the next boot), then "done RC\n"
//   app -> "list\n"               engine -> "app\tID\tNAME\tVERSION\tBYTES\tPATH" lines, then "done 0\n"
//   app -> "uninstall ID\n"       engine -> log lines, then "done RC\n"
// PATH must be an absolute path to a regular *.ipa file; the engine reads it as root.
#import <Foundation/Foundation.h>

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <mach/message.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include "engine.h"

// <sys/un.h> keeps these under PRIVATE in the SDK; the values are XNU's (bsd/sys/un.h).
#ifndef SOL_LOCAL
#define SOL_LOCAL 0
#endif
#ifndef LOCAL_PEERTOKEN
#define LOCAL_PEERTOKEN 0x006
#endif
#define YI_CS_OPS_CDHASH 5   // bsd/sys/codesign.h
extern int csops_audittoken(pid_t pid, unsigned int ops, void *useraddr, size_t usersize, audit_token_t *token);

// The peer's CDHash in lowercase hex, or -1 (and *why) when the kernel does not say.
static int peer_cdhash(int fd, char hex[41], pid_t *pid_out, const char **why) {
  audit_token_t tok;
  socklen_t len = sizeof tok;
  if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &tok, &len) != 0 || len != sizeof tok) { *why = "no peer token"; return -1; }
  pid_t pid = (pid_t)tok.val[5];
  *pid_out = pid;
  uint8_t cd[20];
  if (csops_audittoken(pid, YI_CS_OPS_CDHASH, cd, sizeof cd, &tok) != 0) { *why = "no CDHash for the peer"; return -1; }
  for (int i = 0; i < 20; i++) snprintf(hex + 2 * i, 3, "%02x", cd[i]);
  return 0;
}

static int read_line(int fd, char *buf, size_t size) {
  size_t n = 0;
  while (n + 1 < size) {
    char c;
    ssize_t r = read(fd, &c, 1);
    if (r <= 0) return -1;
    if (c == '\n') break;
    buf[n++] = c;
  }
  buf[n] = 0;
  return n + 1 < size ? 0 : -1;   // a line that fills the buffer is refused
}

static int path_ok(const char *path, const char **why) {
  size_t len = strlen(path);
  if (path[0] != '/') { *why = "not an absolute path"; return 0; }
  if (len < 5 || strcasecmp(path + len - 4, ".ipa") != 0) { *why = "not an .ipa"; return 0; }
  struct stat st;
  if (lstat(path, &st) != 0) { *why = "no such file"; return 0; }
  if (!S_ISREG(st.st_mode)) { *why = "not a regular file"; return 0; }
  return 1;
}

static void serve(int fd) {
  struct timeval tv = { .tv_sec = 15 };
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);

  char hex[41] = {0};
  pid_t pid = -1;
  const char *why = NULL;
  if (peer_cdhash(fd, hex, &pid, &why) != 0) {
    yi_log("daemon: refused a peer (pid %d): %s", (int)pid, why);
    dprintf(fd, "refused: %s\n", why);
    return;
  }
  if (!YI_CLIENT_CDHASH[0] || strcasecmp(hex, YI_CLIENT_CDHASH) != 0) {
    yi_log("daemon: refused pid %d, CDHash %s: not Yumi Installer", (int)pid, hex);
    dprintf(fd, "refused: only Yumi Installer may ask\n");
    return;
  }

  char line[PATH_MAX + 16];
  if (read_line(fd, line, sizeof line) != 0) { dprintf(fd, "refused: no request\n"); return; }
  if (!strcmp(line, "ping")) { dprintf(fd, "ok yumi-installerd\n"); return; }
  if (!strcmp(line, "list")) { int rc = yi_list(fd); dprintf(fd, "done %d\n", rc); return; }
  if (!strncmp(line, "uninstall ", 10)) {
    const char *bid = line + 10;
    for (const char *c = bid; *c; c++)
      if (!(isalnum((unsigned char)*c) || *c == '.' || *c == '-' || *c == '_')) { dprintf(fd, "refused: bad bundle id\n"); return; }
    yi_log("daemon: pid %d asks to uninstall %s", (int)pid, bid);
    yi_log_fd = fd;
    int rc = yi_uninstall(bid);
    yi_log_fd = -1;
    dprintf(fd, "done %d\n", rc);
    return;
  }
  if (strncmp(line, "install ", 8) != 0) { dprintf(fd, "refused: unknown request\n"); return; }
  const char *path = line + 8;
  if (!path_ok(path, &why)) { dprintf(fd, "refused: %s\n", why); return; }

  yi_log("daemon: pid %d asks to install %s", (int)pid, path);
  yi_log_fd = fd;
  int rc = yi_install(path);
  yi_log_fd = -1;
  dprintf(fd, "done %d\n", rc);
  yi_log("daemon: install of %s ended with %d", path, rc);
}

int yi_daemon(void) {
  @autoreleasepool {
    signal(SIGPIPE, SIG_IGN);   // an app that goes away mid-install must not kill the engine
    mkdir(YI_ROOT, 0755);
    unlink(YI_SOCKET);
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0) { yi_log("daemon: socket: %s", strerror(errno)); return 1; }
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", YI_SOCKET);
    if (bind(s, (struct sockaddr *)&addr, sizeof addr) != 0) { yi_log("daemon: bind %s: %s", YI_SOCKET, strerror(errno)); return 1; }
    chmod(YI_SOCKET, 0666);
    if (listen(s, 4) != 0) { yi_log("daemon: listen: %s", strerror(errno)); return 1; }
    yi_log("daemon: serving %s for CDHash %s", YI_SOCKET, YI_CLIENT_CDHASH[0] ? YI_CLIENT_CDHASH : "(none: every request is refused)");
    for (;;) {
      int fd = accept(s, NULL, NULL);
      if (fd < 0) { if (errno == EINTR) continue; yi_log("daemon: accept: %s", strerror(errno)); sleep(1); continue; }
      @autoreleasepool { serve(fd); }
      close(fd);
    }
  }
}
