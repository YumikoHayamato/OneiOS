// sign.c — ad-hoc code signature for a thin arm64/arm64e Mach-O, made ON THE DEVICE (no cctools, no ldid).
//
// It is the C port of scripts/ios/ios-sign.py's ad-hoc path, for Yumi Installer: on the phone there is no Python and no
// codesign_allocate. We lean on one fact true of every .ipa Mach-O: it is already signed, so it carries an
// LC_CODE_SIGNATURE and its embedded signature is the last thing in the file (at the end of __LINKEDIT). So we do
// not have to make room the way codesign_allocate does — we rebuild the signature over everything before the old
// one (the code limit), write it where the old one began, and fix LC_CODE_SIGNATURE's size and __LINKEDIT's size.
//
// What we write (as `codesign --force --sign - --pagesize 4096`, minus entitlements): one SHA-256 CodeDirectory
// (version 0x20400, flags adhoc, 4 KiB pages), an empty requirement set, and an empty CMS blob. Entitlements are
// NOT carried in this version (a third-party app runs as a plain non-platform process under patch 0093; its
// entitlement-gated features do not work, which is expected for an ad-hoc install). The DER-entitlements encoder
// can be added later if an app needs them.
//
// Thin 64-bit only (macho_thin ran first). Signs in place. Returns the 20-byte CDHash in out_cdhash.
#include "sign.h"

#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define MH_MAGIC_64        0xFEEDFACFu
#define MH_EXECUTE         0x2u
#define LC_SEGMENT_64      0x19u
#define LC_CODE_SIGNATURE  0x1Du
#define PAGE_SHIFT_4K      12
#define PAGE_4K            (1u << PAGE_SHIFT_4K)
#define CS_ADHOC           0x2u
#define CS_EXECSEG_MAIN    0x1u
#define SEG_VMSIZE_ALIGN   0x4000u   // __LINKEDIT vmsize rounds to the 16 KiB arm64 page

static uint32_t rd_le32(const uint8_t *p) { return (uint32_t)p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint64_t rd_le64(const uint8_t *p) { return (uint64_t)rd_le32(p) | (uint64_t)rd_le32(p + 4) << 32; }
static void wr_le32(uint8_t *p, uint32_t v) { p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24; }
static void wr_le64(uint8_t *p, uint64_t v) { wr_le32(p, (uint32_t)v); wr_le32(p + 4, (uint32_t)(v >> 32)); }
static void wr_be32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }
static void wr_be64(uint8_t *p, uint64_t v) { wr_be32(p, (uint32_t)(v >> 32)); wr_be32(p + 4, (uint32_t)v); }

static uint8_t *slurp(const char *path, size_t *out_len, mode_t *mode) {
  int fd = open(path, O_RDONLY);
  if (fd < 0) return NULL;
  struct stat st;
  if (fstat(fd, &st) != 0 || st.st_size <= 0 || st.st_size > (off_t)512 * 1024 * 1024) { close(fd); return NULL; }
  size_t len = (size_t)st.st_size;
  uint8_t *buf = malloc(len);
  if (!buf) { close(fd); return NULL; }
  size_t got = 0;
  while (got < len) { ssize_t n = read(fd, buf + got, len - got); if (n <= 0) { free(buf); close(fd); return NULL; } got += (size_t)n; }
  close(fd);
  if (mode) *mode = st.st_mode & 0777;
  *out_len = len;
  return buf;
}

// A CodeSigning blob: >I magic, >I length, then body. Returns bytes written (8 + body_len).
static size_t cs_blob(uint8_t *out, uint32_t magic, const uint8_t *body, size_t body_len) {
  wr_be32(out, magic);
  wr_be32(out + 4, (uint32_t)(8 + body_len));
  if (body_len) memcpy(out + 8, body, body_len);
  return 8 + body_len;
}

sign_err macho_sign_adhoc(const char *path, const char *identifier, uint8_t out_cdhash[SIGN_CDHASH_LEN]) {
  size_t len = 0;
  mode_t mode = 0755;
  uint8_t *data = slurp(path, &len, &mode);
  if (!data) return SIGN_IO;
  sign_err rc = SIGN_BAD;

  if (len < 32 || rd_le32(data) != MH_MAGIC_64) goto done;
  uint32_t filetype = rd_le32(data + 12);
  uint32_t ncmds = rd_le32(data + 16);

  // Walk the load commands once: find LC_CODE_SIGNATURE (its offset in the file, dataoff, datasize), the
  // __LINKEDIT segment command (to resize) and __TEXT's file range (execSegBase/Limit).
  size_t cs_cmd_off = 0, le_cmd_off = 0;
  uint32_t sig_dataoff = 0, sig_datasize = 0;
  uint64_t text_off = 0, text_size = 0, le_fileoff = 0;
  size_t at = 32;
  for (uint32_t i = 0; i < ncmds; i++) {
    if (at + 8 > len) goto done;
    uint32_t cmd = rd_le32(data + at), cmdsize = rd_le32(data + at + 4);
    if (cmdsize < 8 || at + cmdsize > len) goto done;
    if (cmd == LC_CODE_SIGNATURE && cmdsize >= 16) {
      cs_cmd_off = at;
      sig_dataoff = rd_le32(data + at + 8);
      sig_datasize = rd_le32(data + at + 12);
    } else if (cmd == LC_SEGMENT_64 && cmdsize >= 72) {
      const char *name = (const char *)(data + at + 8);
      if (!strncmp(name, "__LINKEDIT", 16)) { le_cmd_off = at; le_fileoff = rd_le64(data + at + 40); }
      else if (!strncmp(name, "__TEXT", 16)) { text_off = rd_le64(data + at + 40); text_size = rd_le64(data + at + 48); }
    }
    at += cmdsize;
  }
  if (!cs_cmd_off || !le_cmd_off) { rc = SIGN_NO_CODESIG; goto done; }   // only already-signed Mach-Os (every .ipa binary)
  if (sig_dataoff == 0 || sig_dataoff > len) goto done;
  // The embedded signature must be the last thing in the file: we rebuild everything before it and append the
  // new signature, so anything after the old one would be lost. (Same invariant ios-sign.py requires.)
  if ((uint64_t)sig_dataoff + sig_datasize != len) goto done;

  // The code limit is where the old signature began: everything before it is hashed, the signature replaces it.
  uint64_t limit = sig_dataoff;

  // ---- dimensions of the signature (depend only on the code limit and identifier, not on the hash values) ----
  const uint8_t *ident = (const uint8_t *)identifier;
  size_t ident_len = strlen(identifier) + 1;                    // NUL-terminated
  uint32_t n_special = 2;                                       // slot 2 (requirements) is the highest we set
  uint32_t n_code = (uint32_t)((limit + PAGE_4K - 1) / PAGE_4K);
  uint32_t header = 88;                                         // CodeDirectory fixed header, before the identifier
  uint32_t hash_offset = (uint32_t)(header + ident_len + 32 * n_special);
  uint32_t cd_length = hash_offset + 32 * n_code;

  // the requirements blob (an empty requirement set: count 0) and the empty CMS, and the superblob size
  uint8_t req[12];
  { uint8_t zero4[4] = {0}; cs_blob(req, 0xFADE0C01u, zero4, 4); }
  uint8_t empty_cms[8]; cs_blob(empty_cms, 0xFADE0B01u, NULL, 0);
  uint32_t count = 3;                                           // CodeDirectory, requirements, empty CMS
  uint32_t idx = 12 + 8 * count;
  uint32_t sb_len = idx + cd_length + 12 /*req*/ + 8 /*cms*/;

  // ---- patch the load commands BEFORE hashing, so the page hashes cover the bytes we actually write ----
  // LC_CODE_SIGNATURE: dataoff stays `limit`, datasize becomes sb_len.
  wr_le32(data + cs_cmd_off + 8, (uint32_t)limit);
  wr_le32(data + cs_cmd_off + 12, sb_len);
  // __LINKEDIT: in segment_command_64, vmaddr(+24) vmsize(+32) fileoff(+40) filesize(+48) — vmsize +32, filesize +48.
  uint64_t le_filesize = (limit + sb_len) - le_fileoff;
  uint64_t le_vmsize = (le_filesize + SEG_VMSIZE_ALIGN - 1) & ~(uint64_t)(SEG_VMSIZE_ALIGN - 1);
  wr_le64(data + le_cmd_off + 32, le_vmsize);
  wr_le64(data + le_cmd_off + 48, le_filesize);

  // ---- build the CodeDirectory (its page hashes now cover the patched load commands) ----
  uint8_t *cd = calloc(1, cd_length);
  if (!cd) { rc = SIGN_IO; goto done; }
  wr_be32(cd + 0, 0xFADE0C02u);           // magic CSMAGIC_CODEDIRECTORY
  wr_be32(cd + 4, cd_length);             // length
  wr_be32(cd + 8, 0x20400u);              // version
  wr_be32(cd + 12, CS_ADHOC);             // flags
  wr_be32(cd + 16, hash_offset);          // hashOffset (to the code page hashes)
  wr_be32(cd + 20, header);               // identOffset
  wr_be32(cd + 24, n_special);            // nSpecialSlots
  wr_be32(cd + 28, n_code);               // nCodeSlots
  wr_be32(cd + 32, (uint32_t)limit);      // codeLimit
  cd[36] = 32;                            // hashSize
  cd[37] = 2;                             // hashType SHA-256
  cd[38] = 0;                             // platform
  cd[39] = PAGE_SHIFT_4K;                 // pageSize (log2)
  // spare2 (40), scatterOffset (44), teamOffset (48), spare3 (52) stay 0
  // codeLimit64 (56) stays 0
  wr_be64(cd + 64, text_off);             // execSegBase
  wr_be64(cd + 72, text_size);            // execSegLimit
  wr_be64(cd + 80, filetype == MH_EXECUTE ? CS_EXECSEG_MAIN : 0);  // execSegFlags
  memcpy(cd + header, ident, ident_len);  // identifier

  // special slots, written for n = n_special .. 1 at [header+ident_len ..]; only slot 2 (requirements) is set.
  for (uint32_t n = n_special; n >= 1; n--) {
    uint8_t *slot = cd + header + ident_len + (size_t)(n_special - n) * 32;
    if (n == 2) CC_SHA256(req, 12, slot);     // SHA-256 of the requirements blob
    // slot 1 (info/Info.plist) stays zero (we do not seal a bundle)
  }
  // code page hashes
  for (uint32_t p = 0; p < n_code; p++) {
    uint64_t off = (uint64_t)p * PAGE_4K;
    uint32_t n = (uint32_t)(off + PAGE_4K <= limit ? PAGE_4K : limit - off);
    CC_SHA256(data + off, n, cd + hash_offset + (size_t)p * 32);
  }

  // CDHash = SHA-256(CodeDirectory), truncated to 20 bytes
  uint8_t cdfull[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(cd, cd_length, cdfull);
  memcpy(out_cdhash, cdfull, SIGN_CDHASH_LEN);

  // superblob: CSMAGIC_EMBEDDED_SIGNATURE, length, count; index of (type, offset); then the blobs
  //   CodeDirectory (type 0), requirements (type 2), empty CMS (type 0x10000)
  uint8_t *sb = calloc(1, sb_len);
  if (!sb) { free(cd); rc = SIGN_IO; goto done; }
  wr_be32(sb + 0, 0xFADE0CC0u);
  wr_be32(sb + 4, sb_len);
  wr_be32(sb + 8, count);
  uint32_t o = idx;
  wr_be32(sb + 12 + 0 * 8, 0);        wr_be32(sb + 12 + 0 * 8 + 4, o); memcpy(sb + o, cd, cd_length); o += cd_length;
  wr_be32(sb + 12 + 1 * 8, 2);        wr_be32(sb + 12 + 1 * 8 + 4, o); memcpy(sb + o, req, 12);        o += 12;
  wr_be32(sb + 12 + 2 * 8, 0x10000);  wr_be32(sb + 12 + 2 * 8 + 4, o); memcpy(sb + o, empty_cms, 8);   o += 8;
  free(cd);

  // ---- rewrite the file: content up to the code limit (load commands already patched), then the signature ----
  // Write content[0..limit] + superblob to a temp file, then rename.
  char tmp[4096];
  snprintf(tmp, sizeof tmp, "%s.sign.tmp", path);
  int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, mode);
  if (fd < 0) { free(sb); rc = SIGN_IO; goto done; }
  int ok = 1;
  size_t w = 0;
  while (ok && w < limit) { ssize_t n = write(fd, data + w, limit - w); if (n <= 0) ok = 0; else w += (size_t)n; }
  w = 0;
  while (ok && w < sb_len) { ssize_t n = write(fd, sb + w, sb_len - w); if (n <= 0) ok = 0; else w += (size_t)n; }
  free(sb);
  if (!ok || close(fd) != 0 || rename(tmp, path) != 0) { unlink(tmp); rc = SIGN_IO; goto done; }
  rc = SIGN_OK;

done:
  free(data);
  return rc;
}

const char *sign_strerror(sign_err e) {
  switch (e) {
    case SIGN_OK: return "ok";
    case SIGN_BAD: return "malformed Mach-O";
    case SIGN_NO_CODESIG: return "no LC_CODE_SIGNATURE (the .ipa binary must already be signed)";
    case SIGN_IO: return "I/O or memory error";
  }
  return "unknown";
}
