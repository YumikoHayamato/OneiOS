// SPDX-License-Identifier: MIT
// oneios-oslog: iOS's unified log, live, into a file of ours and (a few lines) onto the console, so that the PC sees
// why an app dies when it leaves no crash report: what launchd, runningboardd, FrontBoard, dyld, amfid and the kernel
// said about it, every error and fault of any process, and every line that names an app Yumi Installer installed.
//
//   oneios-oslog [-c CONFIG] [-o OUT] [-a APPS_DIR] [-C CONSOLE]
//     -c  the filter (default /private/var/ngpu/etc/oslog.conf; the built-in rules below when it is missing)
//     -o  the log (default /private/var/oneios/log/syslog.log); past max_mb it is renamed OUT.1 (the older .1 goes)
//     -a  Yumi Installer's records of the installed apps (default /private/var/oneios/yumi-installer/installed)
//     -C  the console (default /dev/console; "-": none)
//
// One line per entry kept:
//   2026-12-03 14:13:05.123 E * runningboardd[32] (RunningBoard) [com.apple.runningboard:job] the message
// the time this process got it, the level (N default, I info, D debug, E error, F fault, ? not known), "*" when an
// app or a match= named it ("-" otherwise), process[pid], (the library that logged, when not the process itself),
// [subsystem:category], the message on one line ("\n" for its newlines).
//
// The filter, CONFIG: key=value lines, # comments (oslog.conf beside this file is the shipped one):
//   level=error         any process's lines at this level and above: debug, info, default, error, fault, none
//   info=1  debug=1     ask the stream for info and debug lines too (more work for diagnosticd and for us)
//   proc=NAME           every line of this process (the executable's name: runningboardd, launchd, kernel)
//   sender=NAME         every line logged by this library or framework (FrontBoard, dyld)
//   subsystem=PREFIX    every line of a subsystem that starts with PREFIX (com.apple.runningboard), exact case
//   subsystem=NAME:CAT  every line of the subsystem NAME (whole) whose category starts with CAT (com.apple.coreaudio:h)
//   match=TEXT          every line whose message, process, library, subsystem or category has TEXT (any case)
//   apps=1              the apps of APPS_DIR count as matches: bundle id (any case), name and executable (whole word,
//                       exact case), and every line of a process of that name. Read again when the folder changes
//   scan=1              look for matches in the message text too (0: only in the names; less work)
//   drop=TEXT           a line kept by level=, proc=, sender= or subsystem= alone is not written when it has TEXT
//   console=match       also on the console: off, match (app and match= lines), error (those and errors), all
//   console_rate=20     at most this many console lines a second; the rest is counted and said
//   max_mb=20           (or max_kb=) the size at which OUT is rotated
//   sync_s=5            fsync OUT this often while lines come (the VM is killed at the end of a session)
//   max_line=2000       longer messages are cut
//   enable=0            no stream (the service stays, idle): to turn it off from the addon
//   level_byte=N        read the level at candidate N (0..3, the status line names them) instead of the usual place
// The file is read again when it changes (checked every 10 s) and on SIGHUP. A file that is not this process's user's
// (root's) or that others can write is ignored (the built-in rules are used), as oneios-init does with services.d.
//
// Source: LoggingSupport's activity stream, served by diagnosticd: os_activity_stream_for_pid(-1, flags, block), the
// SPI LLDB's debugserver used for DarwinLog (llvm-project, release/12.x, lldb/tools/debugserver/source/MacOSX/
// DarwinLog/ActivityStreamSPI.h, Apache-2.0 WITH LLVM-exception: the names and constants below are that header's).
// The entry has grown since, and its head is packed to 4 bytes: 24A446's LoggingSupport fills type, pid, proc_id, a
// 32-bit uid, then the process's uuid and path pointers at +0x14 and +0x1c (not +0x18 and +0x20), the two activity
// ids, and the per-type part at +0x34; that part is laid out naturally (for a log message 184 bytes: the whole entry is
// 236). Read off the function that fills the entry from diagnosticd's reply and off the stream block's type encoding;
// `struct os_entry` below, with _Static_asserts that the host build checks too. Until 2026-12-04 this file had the
// head unpacked: every pointer was read 4 bytes off, so no line had a name or a text and nothing was kept.
// diagnosticd gives a stream to a client entitled com.apple.private.logging.stream (24A446's diagnosticd:
// "allowing %s (%d) entitled access to stream"); build.sh signs this helper with it.
//
// The level is the type byte of the entry's trace id (bits 8..15), as LoggingSupport's own event class reads it.
//
// The self-test, at start, says in log/oslog.log whether all of this holds on the running iOS. First the layout, on
// the first 200 log lines of any process: how many carry a process path, and whether the first 20 texts format; a
// wrong layout is said at once and nothing is kept. Then our own lines: whether one default and one error line
// (os_log) came back, with their text, subsystem and category, and whether the level reads 0x00 and 0x10 for them
// (three other places are tried when it does not; when none fits the level is "?" and lines are kept by the proc=,
// sender=, subsystem=, match= and app rules only). "self-test ok" needs all of it; "layout ok, own lines not back"
// means the lines are kept and the level is not checked. Whenever it is not "ok", the raw bytes of a few entries
// follow ("raw entry ..."), with every pointer in them that points at text: enough to read the layout of another
// iOS off the log.
//
// Status (start, the stream's events, the self-test, counts every 10 minutes) goes to stdout, which oneios-init keeps
// in log/oslog.log; a start line and failures also go to the console as "ONEIOS-OSLOG ...". The service must not be
// named "syslog": oneios-init would open log/syslog.log for its stdout, the file this helper rotates.
//
// Guest build: iOS SDK (dispatch, blocks, os_log, dlopen). Host build (-DONEIOS_HOST_TEST, the tests): entries come
// from stdin, one per line: LEVEL<TAB>PID<TAB>PROC<TAB>SENDER<TAB>SUBSYSTEM<TAB>CATEGORY<TAB>MESSAGE ("-": none).
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define DEFAULT_CONFIG "/private/var/ngpu/etc/oslog.conf"
#define DEFAULT_OUT "/private/var/oneios/log/syslog.log"
#define DEFAULT_APPS "/private/var/oneios/yumi-installer/installed"
#define DEFAULT_CONSOLE "/dev/console"
#define MAX_RULES 64
#define MAX_KEYS 192
#define LINE_ROOM 512          // the line's head at most: time, level, process, library, subsystem, category
#define MAX_MESSAGE 65536      // max_line's ceiling
#define CONSOLE_CUT 400        // console lines are cut here
#define STATS_EVERY 600

// os_log types (os/log.h), as the entry carries them
enum { LV_DEFAULT = 0x00, LV_INFO = 0x01, LV_DEBUG = 0x02, LV_ERROR = 0x10, LV_FAULT = 0x11, LV_UNKNOWN = -1 };
enum { CONSOLE_OFF, CONSOLE_MATCH, CONSOLE_ERROR, CONSOLE_ALL };
enum { KEY_TEXT, KEY_WORD, KEY_PROC };      // any-case substring; exact-case whole word; process name

struct rules {
  int level;                   // a rank (rank_of): lines at this rank and above are kept; 6 = none
  int info, debug, apps, scan, console, console_rate, sync_s, max_line, enable, level_byte;
  long max_bytes;
  char *proc[MAX_RULES], *sender[MAX_RULES], *subsystem[MAX_RULES], *match[MAX_RULES], *drop[MAX_RULES];
  int nproc, nsender, nsubsystem, nmatch, ndrop;
};

struct key { char *text; int kind; };

struct entry {                 // what the filter sees of one log line
  int level;                   // LV_* or LV_UNKNOWN
  int pid;
  const char *proc, *sender, *subsystem, *category;
  const char *message;         // NULL until formatted
};

// Everything below is used under `lock`.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct rules rules;
static struct key keys[MAX_KEYS];
static int nkeys;
static const char *config_path = DEFAULT_CONFIG, *out_path = DEFAULT_OUT, *apps_dir = DEFAULT_APPS,
                  *console_path = DEFAULT_CONSOLE;
static time_t config_mtime = -1, apps_mtime = -1;
static int out_fd = -1, console_fd = -1;
static long out_size;
static int out_dirty;
static time_t last_sync;
static int console_tokens, console_dropped;
static unsigned long n_seen, n_logs, n_kept, n_bytes, n_rotations, n_console, n_console_dropped, n_errors;

// ---- small string helpers ----------------------------------------------------------------------------------------

static char lower(char c) { return c >= 'A' && c <= 'Z' ? (char)(c - 'A' + 'a') : c; }

// TEXT anywhere in s, any case (ASCII).
static int has_text(const char *s, const char *text) {
  if (!s || !*text) return 0;
  size_t n = strlen(text);
  for (; *s; s++) {
    size_t i = 0;
    while (i < n && s[i] && lower(s[i]) == lower(text[i])) i++;
    if (i == n) return 1;
  }
  return 0;
}

static int word_char(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'; }

// WORD in s, exact case, not inside a longer word.
static int has_word(const char *s, const char *word) {
  if (!s || !*word) return 0;
  size_t n = strlen(word);
  for (const char *p = s; (p = strstr(p, word)); p++)
    if ((p == s || !word_char(p[-1])) && !word_char(p[n])) return 1;
  return 0;
}

static const char *base_name(const char *path) {
  if (!path) return NULL;
  const char *slash = strrchr(path, '/');
  return slash ? slash + 1 : path;
}

static void say(const char *format, ...) {
  char line[700], when[32];
  time_t now = time(NULL);
  struct tm tm;
  localtime_r(&now, &tm);
  strftime(when, sizeof when, "%Y-%m-%d %H:%M:%S", &tm);
  va_list ap;
  va_start(ap, format);
  vsnprintf(line, sizeof line, format, ap);
  va_end(ap);
  printf("%s oneios-oslog: %s\n", when, line);
  fflush(stdout);
}

// One line on the console, whatever the rate (start and failures).
static void console_say(const char *format, ...) {
  if (console_fd < 0) return;
  char line[400];
  va_list ap;
  va_start(ap, format);
  int n = vsnprintf(line, sizeof line - 1, format, ap);
  va_end(ap);
  if (n < 0) return;
  if ((size_t)n > sizeof line - 2) n = (int)sizeof line - 2;
  line[n++] = '\n';
  ssize_t r = write(console_fd, line, (size_t)n);
  (void)r;
}

// ---- the filter's file -----------------------------------------------------------------------------------------

static int rank_of(int level) {
  switch (level) {
    case LV_DEBUG: return 1;
    case LV_INFO: return 2;
    case LV_DEFAULT: return 3;
    case LV_ERROR: return 4;
    case LV_FAULT: return 5;
    default: return 0;         // not known: never kept by level= alone
  }
}

static int rank_named(const char *name) {
  static const char *names[] = {"", "debug", "info", "default", "error", "fault", "none"};
  for (int i = 1; i <= 6; i++)
    if (!strcmp(name, names[i])) return i;
  if (!strcmp(name, "notice")) return 3;
  return -1;
}

static void free_rules(struct rules *r) {
  char **lists[] = {r->proc, r->sender, r->subsystem, r->match, r->drop};
  int counts[] = {r->nproc, r->nsender, r->nsubsystem, r->nmatch, r->ndrop};
  for (int l = 0; l < 5; l++)
    for (int i = 0; i < counts[l]; i++) free(lists[l][i]);
  memset(r, 0, sizeof *r);
}

static int add_rule(char **list, int *count, const char *value) {
  if (*count == MAX_RULES || !*value) return -1;
  list[(*count)++] = strdup(value);
  return 0;
}

// key=value into r; -1 when the line means nothing.
static int set_rule(struct rules *r, const char *key, const char *value) {
  int number = atoi(value);
  if (!strcmp(key, "level")) {
    int rank = rank_named(value);
    if (rank < 0) return -1;
    r->level = rank;
  } else if (!strcmp(key, "info")) r->info = number != 0;
  else if (!strcmp(key, "debug")) r->debug = number != 0;
  else if (!strcmp(key, "apps")) r->apps = number != 0;
  else if (!strcmp(key, "scan")) r->scan = number != 0;
  else if (!strcmp(key, "enable")) r->enable = number != 0;
  else if (!strcmp(key, "level_byte")) {
    if (number < -1 || number > 3) return -1;
    r->level_byte = number;
  }
  else if (!strcmp(key, "console")) {
    if (!strcmp(value, "off")) r->console = CONSOLE_OFF;
    else if (!strcmp(value, "match")) r->console = CONSOLE_MATCH;
    else if (!strcmp(value, "error")) r->console = CONSOLE_ERROR;
    else if (!strcmp(value, "all")) r->console = CONSOLE_ALL;
    else return -1;
  } else if (!strcmp(key, "console_rate")) r->console_rate = number > 0 ? number : 1;
  else if (!strcmp(key, "max_mb")) r->max_bytes = (number > 0 ? number : 1) * 1024L * 1024L;
  else if (!strcmp(key, "max_kb")) r->max_bytes = (number > 0 ? number : 1) * 1024L;
  else if (!strcmp(key, "sync_s")) r->sync_s = number > 0 ? number : 1;
  else if (!strcmp(key, "max_line")) r->max_line = number < 80 ? 80 : number > MAX_MESSAGE ? MAX_MESSAGE : number;
  else if (!strcmp(key, "proc")) return add_rule(r->proc, &r->nproc, value);
  else if (!strcmp(key, "sender")) return add_rule(r->sender, &r->nsender, value);
  else if (!strcmp(key, "subsystem")) return add_rule(r->subsystem, &r->nsubsystem, value);
  else if (!strcmp(key, "match")) return add_rule(r->match, &r->nmatch, value);
  else if (!strcmp(key, "drop")) return add_rule(r->drop, &r->ndrop, value);
  else return -1;
  return 0;
}

// The built-in rules: those of the shipped oslog.conf.
static const char *builtin[] = {
  "level=error", "proc=launchd", "proc=runningboardd", "proc=amfid", "proc=ReportCrash", "proc=kernel", "proc=SpringBoard",
  "sender=FrontBoard", "sender=FrontBoardServices", "sender=dyld",
  "subsystem=com.apple.runningboard", "subsystem=com.apple.FrontBoard",
  "subsystem=com.apple.corehaptics", "subsystem=com.apple.coreaudio:h", "subsystem=com.apple.coreaudio:sss",
  "subsystem=com.apple.UIKit:Feedback", "subsystem=com.apple.UIKit:UIKBFeedbackGenerator", "subsystem=com.apple.ToneLibrary",
  "proc=audiomxd", "subsystem=com.apple.BackBoard:Common",
  "apps=1", "scan=1", "match=discord", "console=match", NULL,
};

static void defaults(struct rules *r) {
  memset(r, 0, sizeof *r);
  r->level = 4;
  r->apps = r->scan = r->enable = 1;
  r->console = CONSOLE_MATCH;
  r->console_rate = 20;
  r->max_bytes = 20L * 1024 * 1024;
  r->sync_s = 5;
  r->max_line = 2000;
  r->level_byte = -1;
}

static void parse_line(struct rules *r, char *line, const char *where, int number) {
  size_t n = strlen(line);
  while (n && (line[n - 1] == '\n' || line[n - 1] == '\r' || line[n - 1] == ' ' || line[n - 1] == '\t')) line[--n] = 0;
  char *s = line;
  while (*s == ' ' || *s == '\t') s++;
  if (!*s || *s == '#') return;
  char *eq = strchr(s, '=');
  if (eq) *eq = 0;
  if (!eq || set_rule(r, s, eq + 1) < 0)
    say("%s:%d: not a rule (key=value with a known key and value, at most %d of a kind); ignored", where, number, MAX_RULES);
}

static void load_rules(void) {
  struct rules next;
  defaults(&next);
  struct stat st;
  FILE *f = NULL;
  config_mtime = 0;
  if (stat(config_path, &st) == 0) {
    config_mtime = st.st_mtime;
    if (st.st_uid != geteuid() || (st.st_mode & 022))
      say("%s is not uid %d's or others can write it: built-in rules", config_path, (int)geteuid());
    else if (!(f = fopen(config_path, "r"))) say("%s: %s: built-in rules", config_path, strerror(errno));
  }
  if (f) {
    char line[1024];
    int number = 0;
    while (fgets(line, sizeof line, f)) parse_line(&next, line, config_path, ++number);
    fclose(f);
  } else {
    char line[256];
    for (int i = 0; builtin[i]; i++) {
      snprintf(line, sizeof line, "%s", builtin[i]);
      parse_line(&next, line, "built-in", i + 1);
    }
  }
  free_rules(&rules);
  rules = next;
}

// ---- the apps' names (Yumi Installer's records) ------------------------------------------------------------------

static void add_key(const char *text, int kind) {
  if (!text || strlen(text) < 3 || nkeys == MAX_KEYS) return;
  for (int i = 0; i < nkeys; i++)
    if (keys[i].kind == kind && !strcmp(keys[i].text, text)) return;
  keys[nkeys].text = strdup(text);
  keys[nkeys].kind = kind;
  nkeys++;
}

// The <string> after <key>NAME</key> in an XML plist, unescaped, into out ("" when absent).
static void plist_string(const char *xml, const char *name, char *out, size_t size) {
  static const struct { const char *from; char to; } entities[] = {
    {"&amp;", '&'}, {"&lt;", '<'}, {"&gt;", '>'}, {"&apos;", '\''}, {"&quot;", '"'}};
  char want[80];
  out[0] = 0;
  snprintf(want, sizeof want, "<key>%s</key>", name);
  const char *k = strstr(xml, want);
  if (!k) return;
  const char *s = strstr(k + strlen(want), "<string>");
  if (!s) return;
  s += 8;
  const char *end = strstr(s, "</string>");
  if (!end) return;
  size_t o = 0;
  while (s < end && o + 1 < size) {
    int done = 0;
    for (size_t e = 0; e < sizeof entities / sizeof entities[0] && !done; e++) {
      size_t n = strlen(entities[e].from);
      if (!strncmp(s, entities[e].from, n)) { out[o++] = entities[e].to; s += n; done = 1; }
    }
    if (!done) out[o++] = *s++;
  }
  out[o] = 0;
}

// The match= texts, and with apps=1 every installed app's bundle id (the record's file name), name and bundle
// folder name (the executable's name: the installer keeps the .ipa's folder).
static void load_keys(void) {
  for (int i = 0; i < nkeys; i++) free(keys[i].text);
  nkeys = 0;
  struct stat st;
  apps_mtime = stat(apps_dir, &st) == 0 ? st.st_mtime : 0;
  for (int i = 0; i < rules.nmatch; i++) add_key(rules.match[i], KEY_TEXT);
  if (!rules.apps) return;
  DIR *d = opendir(apps_dir);
  if (!d) return;
  struct dirent *e;
  while ((e = readdir(d))) {
    size_t n = strlen(e->d_name);
    if (n <= 6 || strcmp(e->d_name + n - 6, ".plist") || e->d_name[0] == '.') continue;
    char id[256], file[1200], name[256], path[1024];
    if (n - 6 >= sizeof id) continue;
    memcpy(id, e->d_name, n - 6);
    id[n - 6] = 0;
    add_key(id, KEY_TEXT);
    snprintf(file, sizeof file, "%s/%s", apps_dir, e->d_name);
    FILE *f = fopen(file, "r");
    if (!f) continue;
    char xml[16384];
    size_t got = fread(xml, 1, sizeof xml - 1, f);
    fclose(f);
    xml[got] = 0;
    if (!strncmp(xml, "bplist", 6)) continue;     // NSDictionary writes XML; a binary one gives the id only
    plist_string(xml, "name", name, sizeof name);
    add_key(name, KEY_WORD);
    plist_string(xml, "app_path", path, sizeof path);
    const char *leaf = base_name(path);
    size_t l = strlen(leaf);
    if (l > 4 && !strcmp(leaf + l - 4, ".app")) {
      char exe[256];
      snprintf(exe, sizeof exe, "%.*s", (int)(l - 4), leaf);
      add_key(exe, KEY_WORD);
      add_key(exe, KEY_PROC);
    }
  }
  closedir(d);
}

static void keys_line(char *out, size_t size) {
  size_t o = 0;
  out[0] = 0;
  for (int i = 0; i < nkeys && o + 2 < size; i++) {
    int n = snprintf(out + o, size - o, "%s%s%s", o ? ", " : "", keys[i].kind == KEY_PROC ? "proc " : "", keys[i].text);
    if (n < 0) break;
    o += (size_t)n;
  }
  if (o >= size) out[size - 1] = 0;
}

// ---- the decision -------------------------------------------------------------------------------------------------

static int key_hit(const struct key *k, const char *s) {
  return k->kind == KEY_WORD ? has_word(s, k->text) : has_text(s, k->text);
}

// An app or match= in the names (not the message).
static int hit_in_names(const struct entry *e) {
  for (int i = 0; i < nkeys; i++) {
    const struct key *k = &keys[i];
    if (k->kind == KEY_PROC) {
      if (e->proc && !strcmp(e->proc, k->text)) return 1;
      continue;
    }
    if (key_hit(k, e->proc) || key_hit(k, e->sender) || key_hit(k, e->subsystem) || key_hit(k, e->category)) return 1;
  }
  return 0;
}

static int hit_in_message(const struct entry *e) {
  for (int i = 0; i < nkeys; i++)
    if (keys[i].kind != KEY_PROC && key_hit(&keys[i], e->message)) return 1;
  return 0;
}

static int in_list(char *const *list, int count, const char *s) {
  if (!s) return 0;
  for (int i = 0; i < count; i++)
    if (!strcmp(list[i], s)) return 1;
  return 0;
}

static int rule_hit(const struct entry *e) {
  if (rank_of(e->level) >= rules.level) return 1;
  if (in_list(rules.proc, rules.nproc, e->proc) || in_list(rules.sender, rules.nsender, e->sender)) return 1;
  if (e->subsystem)
    for (int i = 0; i < rules.nsubsystem; i++) {
      const char *rule = rules.subsystem[i], *colon = strchr(rule, ':');
      if (!colon) {
        if (!strncmp(e->subsystem, rule, strlen(rule))) return 1;
        continue;
      }
      size_t n = (size_t)(colon - rule);     // NAME:CAT: the whole subsystem, the category's start
      if (strncmp(e->subsystem, rule, n) || e->subsystem[n]) continue;
      if (!strncmp(e->category ? e->category : "", colon + 1, strlen(colon + 1))) return 1;
    }
  return 0;
}

static int dropped(const struct entry *e) {
  for (int i = 0; i < rules.ndrop; i++)
    if (has_text(e->message, rules.drop[i])) return 1;
  return 0;
}

// ---- the log file ----------------------------------------------------------------------------------------------

static void out_open(void) {
  out_fd = open(out_path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0640);
  if (out_fd < 0) { say("%s: %s", out_path, strerror(errno)); out_size = 0; return; }
  struct stat st;
  out_size = fstat(out_fd, &st) == 0 ? (long)st.st_size : 0;
}

// Lines wait here at most a second (one write a second, not one a line); an app line and a rotation write at once.
static char out_buf[64 * 1024];
static size_t out_len;

static void out_flush(void) {
  if (!out_len) return;
  if (out_fd < 0) out_open();
  if (out_fd >= 0) {
    size_t done = 0;
    while (done < out_len) {
      ssize_t w = write(out_fd, out_buf + done, out_len - done);
      if (w <= 0) break;
      done += (size_t)w;
    }
    out_size += (long)done;
    n_bytes += done;
    out_dirty = 1;
  }
  out_len = 0;
}

static void out_rotate(void) {
  char old[1100];
  out_flush();
  if (out_fd >= 0) { fsync(out_fd); close(out_fd); out_fd = -1; }
  snprintf(old, sizeof old, "%s.1", out_path);
  if (rename(out_path, old) != 0 && errno != ENOENT) say("rename %s: %s", out_path, strerror(errno));
  n_rotations++;
  out_open();
}

static void out_write(const char *line, size_t n, int now) {
  long pending = out_size + (long)out_len;
  if (pending > 0 && pending + (long)n > rules.max_bytes) out_rotate();
  if (out_len + n > sizeof out_buf) out_flush();
  if (n > sizeof out_buf) {
    if (out_fd < 0) out_open();
    ssize_t w = out_fd >= 0 ? write(out_fd, line, n) : -1;
    if (w > 0) { out_size += w; n_bytes += (unsigned long)w; out_dirty = 1; }
    return;
  }
  memcpy(out_buf + out_len, line, n);
  out_len += n;
  if (now) out_flush();
}

static void out_sync(time_t now) {
  out_flush();
  if (out_dirty && out_fd >= 0 && now - last_sync >= rules.sync_s) {
    fsync(out_fd);
    out_dirty = 0;
    last_sync = now;
  }
}

static void console_line(const char *line, size_t n) {
  if (console_fd < 0) return;
  if (console_tokens <= 0) { console_dropped++; n_console_dropped++; return; }
  console_tokens--;
  char buf[CONSOLE_CUT + 16];
  size_t m = n > CONSOLE_CUT ? CONSOLE_CUT : n;
  memcpy(buf, "oslog: ", 7);
  memcpy(buf + 7, line, m);
  if (buf[7 + m - 1] != '\n') buf[7 + m++] = '\n';
  ssize_t w = write(console_fd, buf, 7 + m);
  if (w > 0) n_console++;
}

// Once a second: the console's allowance, and what it could not take.
static void console_tick(void) {
  if (console_dropped) {
    console_say("oslog: %d lines not mirrored here (console_rate=%d): all are in %s", console_dropped, rules.console_rate, out_path);
    console_dropped = 0;
  }
  console_tokens = rules.console_rate;
}

// ---- one entry ------------------------------------------------------------------------------------------------

static char level_letter(int level) {
  switch (level) {
    case LV_DEFAULT: return 'N';
    case LV_INFO: return 'I';
    case LV_DEBUG: return 'D';
    case LV_ERROR: return 'E';
    case LV_FAULT: return 'F';
    default: return '?';
  }
}

// The line for e into buf (size > LINE_ROOM + 64); its length, '\n' included.
static size_t format_line(char *buf, size_t size, const struct entry *e, int hit) {
  struct timeval tv;
  struct tm tm;
  gettimeofday(&tv, NULL);
  time_t secs = tv.tv_sec;
  localtime_r(&secs, &tm);
  size_t o = strftime(buf, size, "%Y-%m-%d %H:%M:%S", &tm);
  char sender[160] = "", where[300] = "";
  if (e->sender && (!e->proc || strcmp(e->sender, e->proc))) snprintf(sender, sizeof sender, " (%s)", e->sender);
  if (e->subsystem && *e->subsystem)
    snprintf(where, sizeof where, " [%s:%s]", e->subsystem, e->category ? e->category : "");
  int n = snprintf(buf + o, LINE_ROOM - o, ".%03d %c %c %s[%d]%s%s ", (int)(tv.tv_usec / 1000), level_letter(e->level),
                   hit ? '*' : '-', e->proc ? e->proc : "?", e->pid, sender, where);
  o = n < 0 ? o : o + (size_t)n >= LINE_ROOM ? LINE_ROOM - 1 : o + (size_t)n;
  const char *m = e->message ? e->message : "";
  size_t limit = (size_t)rules.max_line, used = 0, end = size - 40;   // room for the cut note and '\n'
  for (; *m && used < limit && o + 2 < end; m++, used++) {
    unsigned char c = (unsigned char)*m;
    if (c == '\n') { buf[o++] = '\\'; buf[o++] = 'n'; }
    else if (c == '\r') { buf[o++] = '\\'; buf[o++] = 'r'; }
    else if (c < 0x20 || c == 0x7f) buf[o++] = ' ';
    else buf[o++] = (char)c;
  }
  if (*m) {                                  // cut, not inside a UTF-8 sequence
    while (o > 0 && ((unsigned char)buf[o - 1] & 0xC0) == 0x80) o--;
    if (o > 0 && ((unsigned char)buf[o - 1] & 0xC0) == 0xC0) o--;
    n = snprintf(buf + o, size - o - 1, "... [%zu bytes]", strlen(e->message));
    if (n > 0) o += (size_t)n < size - o - 2 ? (size_t)n : size - o - 2;
  }
  buf[o++] = '\n';
  buf[o] = 0;
  return o;
}

// The filter and the writers for one entry. format(ctx) gives the message when it is needed (NULL: none).
typedef const char *(*format_fn)(void *ctx);

static void handle(struct entry *e, format_fn format, void *ctx) {
  static char line[LINE_ROOM + MAX_MESSAGE * 2 + 64];
  n_logs++;
  int app = hit_in_names(e);
  int kept = app || rule_hit(e);
  if (!kept && !(rules.scan && nkeys)) return;
  e->message = format ? format(ctx) : NULL;
  if (!app && rules.scan && nkeys) app = hit_in_message(e);
  if (!app && (!kept || dropped(e))) return;
  size_t room = LINE_ROOM + (size_t)rules.max_line * 2 + 64;
  size_t n = format_line(line, room < sizeof line ? room : sizeof line, e, app);
  out_write(line, n, app);
  n_kept++;
  if (rules.console == CONSOLE_ALL || (rules.console != CONSOLE_OFF && app) ||
      (rules.console == CONSOLE_ERROR && rank_of(e->level) >= 4))
    console_line(line, n);
}

// Every second: console allowance, fsync, the filter's and the apps' files, counts.
static void tick(void) {
  static time_t last_check, last_stats;
  time_t now = time(NULL);
  console_tick();
  out_sync(now);
  if (now - last_check >= 10) {
    last_check = now;
    struct stat st;
    time_t m = stat(config_path, &st) == 0 ? st.st_mtime : 0;
    if (m != config_mtime) {
      load_rules();
      load_keys();
      say("%s changed: read again (level rank %d, %d proc, %d sender, %d subsystem, %d match, %d drop)", config_path,
          rules.level, rules.nproc, rules.nsender, rules.nsubsystem, rules.nmatch, rules.ndrop);
    }
    m = stat(apps_dir, &st) == 0 ? st.st_mtime : 0;
    if (m != apps_mtime) {
      char list[400];
      load_keys();
      keys_line(list, sizeof list);
      say("apps: %s", nkeys ? list : "none");
    }
  }
  if (!last_stats) last_stats = now;
  if (now - last_stats >= STATS_EVERY) {
    last_stats = now;
    say("%lu entries (%lu log lines), %lu kept, %lu bytes, %lu rotations, %lu on the console (%lu not), %lu stream errors",
        n_seen, n_logs, n_kept, n_bytes, n_rotations, n_console, n_console_dropped, n_errors);
  }
}

// ---- the stream entry's layout (24A446; the host build checks the offsets too) ------------------------------------

struct os_timeval { int64_t sec; int32_t usec; };            // Darwin's timeval: 16 bytes
struct os_timezone { int32_t minuteswest, dsttime; };
struct os_common {             // {os_activity_stream_common_s=QQQ**{timeval=qi}{timezone=ii}QQI}: 88 bytes
  uint64_t trace_id;           // bits 8..15: the os_log type (the level)
  uint64_t timestamp, thread;
  const uint8_t *image_uuid;
  const char *image_path;      // the library that logged
  struct os_timeval tv_gmt;
  struct os_timezone tz;
  uint64_t offset, format_offset;
  uint32_t flags;              // bit 0: a 32-bit process
};
struct os_message {            // {os_log_message_s=<common>**Q*Q**ICB(?=QQ)*(?=CC)C*}: 184 bytes
  struct os_common c;
  const char *format;
  const uint8_t *buffer;
  uint64_t buffer_sz;
  const uint8_t *privdata;
  uint64_t privdata_sz;
  const char *subsystem, *category;
  uint32_t oversize_id;
  uint8_t ttl;
  bool persisted;
  union { uint64_t a, b; } added_u64;
  const char *added_str1;
  union { uint8_t a, b; } added_u8;   // level candidate 0
  uint8_t added_byte;                 // level candidate 3
  const char *added_str2;
};
#pragma pack(push, 4)
struct os_entry {              // {os_activity_stream_entry_s=IiQI**QQ(...)}: the head is packed to 4 bytes
  uint32_t type;
  int32_t pid;
  uint64_t proc_id;
  uint32_t uid;
  const uint8_t *proc_imageuuid;      // +0x14
  const char *proc_imagepath;         // +0x1c
  uint64_t activity_id, parent_id;
  union { struct os_common common; struct os_message log; } u;   // +0x34
};
#pragma pack(pop)
#define MESSAGE_AT offsetof(struct os_entry, u)
#if UINTPTR_MAX == 0xffffffffffffffffu
_Static_assert(offsetof(struct os_common, offset) == 64 && sizeof(struct os_common) == 88, "os_activity_stream_common_s");
_Static_assert(offsetof(struct os_message, format) == 88, "os_log_message_s format");
_Static_assert(offsetof(struct os_message, subsystem) == 128, "os_log_message_s subsystem");
_Static_assert(offsetof(struct os_message, persisted) == 149, "os_log_message_s persisted");
_Static_assert(offsetof(struct os_message, added_u8) == 168, "os_log_message_s level byte");
_Static_assert(offsetof(struct os_message, added_str2) == 176 && sizeof(struct os_message) == 184, "os_log_message_s size");
_Static_assert(offsetof(struct os_entry, uid) == 0x10, "os_activity_stream_entry_s uid");
_Static_assert(offsetof(struct os_entry, proc_imageuuid) == 0x14, "os_activity_stream_entry_s uuid");
_Static_assert(offsetof(struct os_entry, proc_imagepath) == 0x1c, "os_activity_stream_entry_s path");
_Static_assert(offsetof(struct os_entry, activity_id) == 0x24, "os_activity_stream_entry_s activity");
_Static_assert(MESSAGE_AT == 0x34, "os_activity_stream_entry_s union");
_Static_assert(MESSAGE_AT + offsetof(struct os_message, c.image_path) == 0x54, "library path");
_Static_assert(MESSAGE_AT + offsetof(struct os_message, subsystem) == 0xb4, "subsystem");
_Static_assert(MESSAGE_AT + offsetof(struct os_message, category) == 0xbc, "category");
_Static_assert(MESSAGE_AT + offsetof(struct os_message, persisted) == 0xc9, "persisted");
_Static_assert(sizeof(struct os_entry) == 0xec, "os_activity_stream_entry_s size");
#endif

// ---- the guest: LoggingSupport's activity stream ------------------------------------------------------------------
#if defined(__APPLE__) && !defined(ONEIOS_HOST_TEST)
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <os/log.h>
#include <mach/mach.h>

// ActivityStreamSPI.h's constants (see the head of this file)
#define STREAM_DEBUG 0x00000020u
#define STREAM_INFO 0x00000100u
#define STREAM_TYPE_LOG 0x0400u          // LOG_MESSAGE; LEGACY_LOG_MESSAGE is 0x0480: (type & 0xff00) == 0x0400
#define STREAM_EVENT_STARTED 1u
#define STREAM_EVENT_STOPPED 2u
#define STREAM_EVENT_FAILED 3u

// A string pointer of a stream entry, or NULL when it does not point at mapped memory (checked by the kernel, no fault).
static const char *readable(const char *p) {
  if (!p || (uintptr_t)p < 0x1000) return NULL;
  char c;
  vm_size_t got = 0;   // vm_read_overwrite: mach_vm.h is not available on iOS
  if (vm_read_overwrite(mach_task_self(), (vm_address_t)(uintptr_t)p, 1, (vm_address_t)(uintptr_t)&c, &got) != KERN_SUCCESS || got != 1)
    return NULL;
  return p;
}

typedef bool (^stream_block_t)(struct os_entry *entry, int error);
typedef void (^event_block_t)(void *stream, uint32_t event);
static void *(*stream_for_pid)(pid_t pid, uint32_t flags, stream_block_t block);
static void (*stream_resume)(void *stream);
static void (*stream_cancel)(void *stream);
static void (*stream_set_event_handler)(void *stream, event_block_t block);
static char *(*copy_formatted_message)(void *message);   // os_log_message_s *: the entry's part at MESSAGE_AT

#define CANDIDATES 4
static const char *candidate_names[CANDIDATES] = {
  "0: the byte after the signpost fields (message +168)", "1: the trace id's type byte (bits 8..15)",
  "2: the entry type's low byte", "3: the byte at message +169"};
static int level_source = 1;    // the trace id's type byte, until the self-test says otherwise; -1: not known
static int selftest_done, selftest_seen[2], selftest_value[2][CANDIDATES], selftest_names[2], selftest_sent;
static uint8_t selftest_raw[2][40];          // the message's bytes 144..183 (oversize_id to the end)
static uint32_t selftest_type[2];
static uint64_t selftest_trace[2];
static time_t selftest_at;
static os_log_t selftest_log;
static unsigned own_seen, own_text;          // log entries of our pid before the self-test ended; those with a text
static char own_proc[64];

// The layout's own check, whether or not our lines come back: of the first SAMPLE log lines of any process, those
// with a process and a library path; of the first SAMPLE_TEXTS of other processes, those whose text formats. Judged
// once (layout_judge): 1 ok, -1 wrong (then no entry is formatted or kept: its pointers are not what we think).
#define SAMPLE 200
#define SAMPLE_TEXTS 20
static unsigned sample_n, sample_proc, sample_sender, sample_formatted, sample_text;
static char sample_first[96];
static int layout_state;

// A few entries as they came, said when the self-test fails: up to 3 of the first lines, up to 2 of our own.
#define DUMPS 5
#define DUMPS_OTHERS 3
static struct { uint8_t raw[sizeof(struct os_entry)]; char strings[480]; int own; } dumps[DUMPS];
static int ndumps, ndumps_others, dumps_said;

// The stream: started and stopped on `queue` only, never under the lock (its entries take the lock on their queue).
static void *stream;
static unsigned stream_generation;
static uint32_t stream_flags;
static int stream_failures;
static time_t stream_retry_at;
static dispatch_queue_t queue;
static pid_t self_pid;

static int candidate(int which, const struct os_entry *e) {
  switch (which) {
    case 0: return e->u.log.added_u8.a;
    case 1: return (int)((e->u.log.c.trace_id >> 8) & 0xff);
    case 2: return (int)(e->type & 0xff);
    default: return e->u.log.added_byte;
  }
}

// The text at `address` into out when it is mapped and starts with 3 printable characters (read by the kernel, no
// fault; not past the 4K page it starts in); 0 otherwise.
static int peek_string(uint64_t address, char *out, size_t size) {
  if (address < 0x100000000ull) return 0;        // below every mapping of a 64-bit process
  size_t n = 0x1000 - (size_t)(address & 0xfff);
  if (n > size - 1) n = size - 1;
  vm_size_t got = 0;
  if (vm_read_overwrite(mach_task_self(), (vm_address_t)address, n, (vm_address_t)(uintptr_t)out, &got) != KERN_SUCCESS)
    return 0;
  out[got < n ? got : n] = 0;
  size_t i = 0;
  while (out[i] && (unsigned char)out[i] >= 0x20 && (unsigned char)out[i] <= 0x7e) i++;
  out[i] = 0;
  return i >= 3;
}

// Keep e's bytes and the texts its pointers reach (under the lock, while the entry is alive).
static void capture(const struct os_entry *e, int own) {
  if (ndumps == DUMPS || (!own && ndumps_others == DUMPS_OTHERS)) return;
  vm_size_t got = 0;
  if (vm_read_overwrite(mach_task_self(), (vm_address_t)(uintptr_t)e, sizeof dumps[0].raw,
                        (vm_address_t)(uintptr_t)dumps[ndumps].raw, &got) != KERN_SUCCESS || got != sizeof dumps[0].raw)
    return;
  char *text = dumps[ndumps].strings;
  size_t o = 0;
  text[0] = 0;
  for (size_t at = 0; at + 8 <= sizeof dumps[0].raw && o + 64 < sizeof dumps[0].strings; at += 4) {
    uint64_t p;
    char s[40];
    memcpy(&p, dumps[ndumps].raw + at, sizeof p);
    if (!peek_string(p, s, sizeof s)) continue;
    int n = snprintf(text + o, sizeof dumps[0].strings - o, " +0x%02x=\"%s\"", (unsigned)at, s);
    if (n > 0) o += (size_t)n;
  }
  dumps[ndumps].own = own;
  if (!own) ndumps_others++;
  ndumps++;
}

static void dumps_say(void) {
  if (dumps_said) return;
  dumps_said = 1;
  if (!ndumps) say("raw entries: none kept (no log line came, or its bytes could not be read)");
  for (int d = 0; d < ndumps; d++) {
    for (size_t row = 0; row < sizeof dumps[d].raw; row += 64) {
      char hex[64 * 2 + 16 + 1];
      size_t o = 0;
      for (size_t b = row; b < row + 64 && b < sizeof dumps[d].raw; b++) {
        if (b > row && b % 4 == 0) hex[o++] = ' ';
        o += (size_t)snprintf(hex + o, 3, "%02x", dumps[d].raw[b]);
      }
      hex[o] = 0;
      say("raw entry %d%s +0x%02x: %s", d, dumps[d].own ? " (our own)" : "", (unsigned)row, hex);
    }
    say("raw entry %d: pointers to text (offset=\"its start\"):%s", d, dumps[d].strings[0] ? dumps[d].strings : " none");
  }
}

// The layout's verdict (under the lock), as soon as the sample is full: a wrong layout is said, with the raw
// entries, before anything else can go wrong with it.
static void layout_judge(void) {
  if (layout_state || !sample_n) return;
  int ok = sample_proc * 4 >= sample_n && (!sample_formatted || sample_text);
  layout_state = ok ? 1 : -1;
  say("self-test: layout %s: %u of the first %u log lines carry a process path (the first: %s), %u a library path; "
      "%u of %u texts formatted", ok ? "ok" : "WRONG", sample_proc, sample_n, sample_first[0] ? sample_first : "none",
      sample_sender, sample_text, sample_formatted);
  if (ok) return;
  say("self-test FAILED: layout. No line is kept. The raw bytes of a few entries follow: read the layout off them");
  console_say("ONEIOS-OSLOG self-test FAILED: layout (%u of %u lines with a process path); nothing is kept; raw entries "
              "in /private/var/oneios/log/oslog.log", sample_proc, sample_n);
  dumps_say();
}

// Our two self-test lines (on `queue`, without the lock).
static void selftest_send(void) {
  pthread_mutex_lock(&lock);
  if (!selftest_log) selftest_log = os_log_create("com.oneios.oslog", "self-test");
  os_log_t log = selftest_log;
  selftest_sent++;
  selftest_at = time(NULL);
  pthread_mutex_unlock(&lock);
  os_log_with_type(log, OS_LOG_TYPE_DEFAULT, "oneios-oslog self-test default");
  os_log_with_type(log, OS_LOG_TYPE_ERROR, "oneios-oslog self-test error");
}

// The self-test's verdict (under the lock): when both lines are back, or when they are not after 30 s.
static void selftest_report(void) {
  selftest_done = 1;
  int both = selftest_seen[0] && selftest_seen[1];
  layout_judge();
  if (!layout_state) say("self-test: layout not judged yet: no log line of any process has come");
  int layout = layout_state > 0;
  int names = both && selftest_names[0] && selftest_names[1];
  int found = -1;
  if (both) {
    static const int order[CANDIDATES] = {1, 0, 2, 3};
    for (int i = 0; i < CANDIDATES && found < 0; i++)
      if (selftest_value[0][order[i]] == LV_DEFAULT && selftest_value[1][order[i]] == LV_ERROR) found = order[i];
    level_source = found;
  }
  say("self-test: our own lines: %u entries of pid %d seen (%u with a text; process name read: %s), default line %s, "
      "error line %s, subsystem and category %s (%lu entries seen in all)", own_seen, (int)self_pid, own_text,
      own_proc[0] ? own_proc : "none", selftest_seen[0] ? "back" : "NOT back", selftest_seen[1] ? "back" : "NOT back",
      names ? "ok" : both ? "WRONG" : "not checked", n_seen);
  if (both) {
    char values[200];
    snprintf(values, sizeof values, "default/error read at 0..3: 0x%02x/0x%02x, 0x%02x/0x%02x, 0x%02x/0x%02x, 0x%02x/0x%02x",
             selftest_value[0][0], selftest_value[1][0], selftest_value[0][1], selftest_value[1][1], selftest_value[0][2],
             selftest_value[1][2], selftest_value[0][3], selftest_value[1][3]);
    for (int w = 0; w < 2; w++) {
      char hex[3 * sizeof selftest_raw[w] + 1];
      for (size_t b = 0; b < sizeof selftest_raw[w]; b++) snprintf(hex + 3 * b, 4, "%02x ", selftest_raw[w][b]);
      say("self-test %s line: entry type 0x%04x, trace id 0x%016llx, message bytes 144..183: %s", w ? "error" : "default",
          selftest_type[w], (unsigned long long)selftest_trace[w], hex);
    }
    if (found >= 0) say("self-test: the level is %s (%s)", candidate_names[found], values);
    else say("self-test: no candidate reads the levels (%s): levels are '?', level= keeps nothing", values);
  } else {
    say("self-test: the level is taken from %s, not checked (our lines did not come back)", candidate_names[level_source]);
  }
  if (layout && names && found >= 0) {
    say("self-test ok: the entry layout works (pid, process, library, subsystem, category, text, level)");
    console_say("ONEIOS-OSLOG self-test ok: layout and levels work; log %s", out_path);
    return;
  }
  if (layout && !both) {     // not known to be wrong: diagnosticd may not send a client its own lines
    say("self-test: layout ok, our own lines not back: the level is not checked. Raw entries follow, to check by eye");
    console_say("ONEIOS-OSLOG self-test: layout ok, own lines not back, level unchecked; log %s", out_path);
    dumps_say();
    return;
  }
  char failed[120];
  if (!layout)               // our own lines were not looked at, or nothing came at all
    snprintf(failed, sizeof failed, "%s", layout_state ? " layout" : " no-log-line-came");
  else                       // both lines are back: their names or their level are not what was sent
    snprintf(failed, sizeof failed, "%s%s", names ? "" : " names", found < 0 ? " level" : "");
  say("self-test FAILED:%s. The raw bytes of a few entries follow: read the layout off them", failed);
  console_say("ONEIOS-OSLOG self-test FAILED:%s; raw entries in /private/var/oneios/log/oslog.log", failed);
  dumps_say();
}

// One of our own lines (under the lock): a self-test line records what was read of it.
static void selftest_entry(const struct os_entry *e, const struct entry *x, const char *text) {
  own_seen++;
  if (text) own_text++;
  if (x->proc && !own_proc[0]) snprintf(own_proc, sizeof own_proc, "%s", x->proc);
  capture(e, 1);
  int which = !text ? -1 : strstr(text, "oneios-oslog self-test error") ? 1 : strstr(text, "oneios-oslog self-test default") ? 0 : -1;
  if (which < 0) return;
  selftest_seen[which] = 1;
  selftest_names[which] = x->subsystem && !strcmp(x->subsystem, "com.oneios.oslog") && x->category &&
                          !strcmp(x->category, "self-test");
  for (int c = 0; c < CANDIDATES; c++) selftest_value[which][c] = candidate(c, e);
  memcpy(selftest_raw[which], (const uint8_t *)e + MESSAGE_AT + 144, sizeof selftest_raw[which]);
  selftest_type[which] = e->type;
  selftest_trace[which] = e->u.log.c.trace_id;
  if (selftest_seen[0] && selftest_seen[1]) selftest_report();
}

static const char *format_entry(void *ctx) {
  struct os_entry *e = ctx;
  static char *last;
  free(last);
  last = copy_formatted_message ? copy_formatted_message((char *)e + MESSAGE_AT) : NULL;
  if (!last && readable(e->u.log.format)) last = strdup(e->u.log.format);
  return last;
}

// One entry, on the stream's queue.
static bool on_entry(struct os_entry *e, int error, unsigned generation) {
  pthread_mutex_lock(&lock);
  if (generation != stream_generation) { pthread_mutex_unlock(&lock); return false; }
  if (error || !e) {
    n_errors++;
    if (n_errors < 20 || n_errors % 1000 == 0) say("stream error %d (entry %p)", error, (void *)e);
    pthread_mutex_unlock(&lock);
    return true;
  }
  n_seen++;
  if ((e->type & 0xff00u) != STREAM_TYPE_LOG) { pthread_mutex_unlock(&lock); return true; }
  struct entry x = {0};
  int source = rules.level_byte >= 0 ? rules.level_byte : level_source;
  x.level = source >= 0 ? candidate(source, e) : LV_UNKNOWN;
  if (x.level != LV_DEFAULT && x.level != LV_INFO && x.level != LV_DEBUG && x.level != LV_ERROR && x.level != LV_FAULT)
    x.level = LV_UNKNOWN;
  x.pid = e->pid;
  // Each string is used only when its first byte can be read (a wrong layout once gave a crash every 30 s in strrchr).
  const char *path = readable(e->proc_imagepath), *library = readable(e->u.log.c.image_path);
  x.proc = base_name(path);
  if (x.proc && !*x.proc) x.proc = NULL;
  if (e->pid == 0 && (!x.proc || !strncmp(x.proc, "kernel", 6))) x.proc = "kernel";   // kernel.development, or no path
  x.sender = base_name(library);
  if (x.sender && !*x.sender) x.sender = NULL;
  x.subsystem = readable(e->u.log.subsystem);
  x.category = readable(e->u.log.category);
  if (!layout_state) {
    sample_n++;
    if (path && path[0] == '/') {
      sample_proc++;
      if (!sample_first[0]) snprintf(sample_first, sizeof sample_first, "%s", path);
    }
    if (library && library[0] == '/') sample_sender++;
    if (e->pid != self_pid && sample_formatted < SAMPLE_TEXTS) {
      const char *text = format_entry(e);
      sample_formatted++;
      if (text && *text) sample_text++;
    }
    if (sample_n >= SAMPLE) layout_judge();
  }
  if (e->pid != self_pid) capture(e, 0);     // the first few only
  if (layout_state < 0) { pthread_mutex_unlock(&lock); return true; }
  if (e->pid == self_pid) {                // our own lines: the self-test only, never written (no loop)
    if (!selftest_done) selftest_entry(e, &x, format_entry(e));
    pthread_mutex_unlock(&lock);
    return true;
  }
  handle(&x, format_entry, e);
  pthread_mutex_unlock(&lock);
  return true;
}

static void retry_later(const char *what) {   // under the lock
  stream_failures++;
  stream_retry_at = time(NULL) + (stream_failures < 6 ? 5 * stream_failures : 60);
  say("%s (try %d); again in %ld s", what, stream_failures, (long)(stream_retry_at - time(NULL)));
  if (stream_failures == 1) console_say("ONEIOS-OSLOG %s: see /private/var/oneios/log/oslog.log", what);
}

static void stream_stop(void) {         // on `queue`, without the lock
  pthread_mutex_lock(&lock);
  void *old = stream;
  stream = NULL;
  stream_generation++;
  pthread_mutex_unlock(&lock);
  if (old) stream_cancel(old);
}

static void on_event(uint32_t event, unsigned generation) {   // on `queue`
  int stop = 0;
  pthread_mutex_lock(&lock);
  if (generation == stream_generation) {
    if (event == STREAM_EVENT_STARTED) {
      stream_failures = 0;
      say("stream started (flags 0x%x)", stream_flags);
    } else if (event == STREAM_EVENT_STOPPED || event == STREAM_EVENT_FAILED) {
      retry_later(event == STREAM_EVENT_FAILED ? "the stream failed (diagnosticd refused it, or went)"
                                               : "the stream stopped");
      stop = 1;
    } else {
      say("stream event %u", event);
    }
  }
  pthread_mutex_unlock(&lock);
  if (stop) stream_stop();
}

static void stream_start(void) {        // on `queue`, without the lock
  pthread_mutex_lock(&lock);
  uint32_t flags = (rules.info ? STREAM_INFO : 0) | (rules.debug ? STREAM_DEBUG : 0);
  unsigned generation = ++stream_generation;
  pthread_mutex_unlock(&lock);
  void *s = stream_for_pid(-1, flags, ^bool(struct os_entry *e, int error) { return on_entry(e, error, generation); });
  pthread_mutex_lock(&lock);
  if (!s) {
    retry_later("os_activity_stream_for_pid gave no stream");
    pthread_mutex_unlock(&lock);
    return;
  }
  stream = s;
  stream_flags = flags;
  int send = !selftest_done;
  pthread_mutex_unlock(&lock);
  stream_set_event_handler(s, ^(void *x, uint32_t event) {
    (void)x;
    dispatch_async(queue, ^{ on_event(event, generation); });
  });
  stream_resume(s);
  if (send) selftest_send();
}

static void on_tick(void) {             // on `queue`, every second
  int start = 0, stop = 0, send = 0;
  pthread_mutex_lock(&lock);
  tick();
  time_t now = time(NULL);
  uint32_t flags = (rules.info ? STREAM_INFO : 0) | (rules.debug ? STREAM_DEBUG : 0);
  if (!rules.enable) {
    if (stream) { say("enable=0 in %s: the stream stops", config_path); stop = 1; }
  } else if (!stream) {
    start = now >= stream_retry_at;
  } else if (flags != stream_flags) {
    say("info/debug changed: a new stream");
    stop = start = 1;
  }
  if (stream && !stop && !selftest_done && now - selftest_at >= 10) {
    if (selftest_sent < 3) {
      send = 1;
    } else {
      selftest_report();
    }
  }
  pthread_mutex_unlock(&lock);
  if (stop) stream_stop();
  if (start) stream_start();
  if (send) selftest_send();
}

static int run(void) {
  self_pid = getpid();
  void *ls = dlopen("/System/Library/PrivateFrameworks/LoggingSupport.framework/LoggingSupport", RTLD_NOW);
  if (ls) {
    stream_for_pid = (void *(*)(pid_t, uint32_t, stream_block_t))dlsym(ls, "os_activity_stream_for_pid");
    stream_resume = (void (*)(void *))dlsym(ls, "os_activity_stream_resume");
    stream_cancel = (void (*)(void *))dlsym(ls, "os_activity_stream_cancel");
    stream_set_event_handler = (void (*)(void *, event_block_t))dlsym(ls, "os_activity_stream_set_event_handler");
    copy_formatted_message = (char *(*)(void *))dlsym(ls, "os_log_copy_formatted_message");
  }
  if (!stream_for_pid || !stream_resume || !stream_cancel || !stream_set_event_handler) {
    pthread_mutex_lock(&lock);
    say("LoggingSupport's activity stream is not there (%s): idle", ls ? "symbols missing" : dlerror());
    console_say("ONEIOS-OSLOG no activity stream in LoggingSupport: idle");
    pthread_mutex_unlock(&lock);
    for (;;) pause();
  }
  if (!copy_formatted_message) say("no os_log_copy_formatted_message: lines carry the format string only");
  queue = dispatch_queue_create("com.oneios.oslog", DISPATCH_QUEUE_SERIAL);
  signal(SIGHUP, SIG_IGN);
  dispatch_source_t hup = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGHUP, 0, queue);
  dispatch_source_set_event_handler(hup, ^{
    pthread_mutex_lock(&lock);
    load_rules();
    load_keys();
    say("SIGHUP: %s read again", config_path);
    pthread_mutex_unlock(&lock);
  });
  dispatch_resume(hup);
  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_SEC, NSEC_PER_SEC / 10);
  dispatch_source_set_event_handler(timer, ^{ on_tick(); });
  dispatch_resume(timer);
  dispatch_main();
}

// ---- the host: entries from stdin (tests) -------------------------------------------------------------------------
#else

static const char *host_message(void *ctx) { return ctx; }

static int level_named(const char *s) {
  if (!strcmp(s, "default")) return LV_DEFAULT;
  if (!strcmp(s, "info")) return LV_INFO;
  if (!strcmp(s, "debug")) return LV_DEBUG;
  if (!strcmp(s, "error")) return LV_ERROR;
  if (!strcmp(s, "fault")) return LV_FAULT;
  return LV_UNKNOWN;
}

static int run(void) {
  static char line[MAX_MESSAGE + 1024];
  pthread_mutex_lock(&lock);
  if (!rules.enable) {
    say("enable=0 in %s: idle", config_path);
    pthread_mutex_unlock(&lock);
    return 0;
  }
  console_tokens = rules.console_rate;
  while (fgets(line, sizeof line, stdin)) {
    size_t n = strlen(line);
    if (n && line[n - 1] == '\n') line[--n] = 0;
    char *field[7] = {0};
    char *p = line;
    for (int i = 0; i < 7 && p; i++) {
      field[i] = p;
      char *tab = i < 6 ? strchr(p, '\t') : NULL;
      if (tab) *tab++ = 0;
      p = tab;
    }
    if (!field[6]) continue;
    for (int i = 2; i < 6; i++)
      if (!strcmp(field[i], "-")) field[i] = NULL;
    for (char *c = field[6]; (c = strstr(c, "\\n")); ) { c[0] = '\n'; memmove(c + 1, c + 2, strlen(c + 2) + 1); }
    struct entry e = {0};
    e.level = level_named(field[0]);
    e.pid = atoi(field[1]);
    e.proc = field[2];
    e.sender = field[3];
    e.subsystem = field[4];
    e.category = field[5];
    n_seen++;
    handle(&e, host_message, field[6]);
  }
  tick();
  out_flush();
  if (out_fd >= 0) fsync(out_fd);
  say("%lu entries, %lu kept, %lu bytes, %lu rotations, %lu on the console (%lu not)", n_seen, n_kept, n_bytes,
      n_rotations, n_console, n_console_dropped);
  pthread_mutex_unlock(&lock);
  return 0;
}
#endif

int main(int argc, char **argv) {
  for (int i = 1; i < argc; i++) {
    const char *a = argv[i];
    if (i + 1 < argc && !strcmp(a, "-c")) config_path = argv[++i];
    else if (i + 1 < argc && !strcmp(a, "-o")) out_path = argv[++i];
    else if (i + 1 < argc && !strcmp(a, "-a")) apps_dir = argv[++i];
    else if (i + 1 < argc && !strcmp(a, "-C")) console_path = argv[++i];
    else {
      fprintf(stderr, "usage: oneios-oslog [-c CONFIG] [-o OUT] [-a APPS_DIR] [-C CONSOLE|-]\n");
      return 2;
    }
  }
  signal(SIGPIPE, SIG_IGN);
  pthread_mutex_lock(&lock);
  load_rules();
  load_keys();
  if (strcmp(console_path, "-")) console_fd = open(console_path, O_WRONLY | O_NOCTTY | O_APPEND | O_CREAT, 0644);
  out_open();
  if (out_fd >= 0 && out_size > rules.max_bytes) out_rotate();
  char list[400], head[300];
  keys_line(list, sizeof list);
  say("start, pid %d: %s (%s), out %s (rotated at %ld bytes), console %s; level rank %d, %d proc, %d sender, %d subsystem, "
      "%d match, %d drop; apps: %s", (int)getpid(), config_path, config_mtime > 0 ? "read" : "missing: built-in rules", out_path,
      rules.max_bytes, console_fd >= 0 ? console_path : "none", rules.level, rules.nproc, rules.nsender, rules.nsubsystem,
      rules.nmatch, rules.ndrop, nkeys ? list : "none");
  int n = snprintf(head, sizeof head, "--- oneios-oslog start, pid %d, filter %s ---\n", (int)getpid(),
                   config_mtime > 0 ? config_path : "built-in");
  if (n > 0) out_write(head, (size_t)n, 1);
  console_say("ONEIOS-OSLOG up, pid %d: the unified log into %s", (int)getpid(), out_path);
  pthread_mutex_unlock(&lock);
  return run();
}
