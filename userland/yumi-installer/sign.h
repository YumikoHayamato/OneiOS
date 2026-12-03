// sign.h — on-device ad-hoc code signing for Yumi Installer (see sign.c).
#ifndef ONEIOS_YI_SIGN_H
#define ONEIOS_YI_SIGN_H
#include <stdint.h>
#include <stddef.h>

#define SIGN_CDHASH_LEN 20   // the SHA-256 CodeDirectory hash, truncated (the trust-cache cdhash length)

typedef enum {
  SIGN_OK = 0,
  SIGN_BAD,          // not a thin 64-bit Mach-O / malformed
  SIGN_NO_CODESIG,   // no LC_CODE_SIGNATURE (an unsigned Mach-O; .ipa binaries are always signed)
  SIGN_IO,           // read/write/alloc failure
} sign_err;

// Re-sign the thin arm64/arm64e Mach-O at `path` ad-hoc (SHA-256, 4 KiB pages), in place, with code-signing
// identifier `identifier`. No entitlements in this version. On SIGN_OK, out_cdhash holds the 20-byte CDHash
// (the value that must be in a trust cache for the guest kernel to accept the binary).
sign_err macho_sign_adhoc(const char *path, const char *identifier, uint8_t out_cdhash[SIGN_CDHASH_LEN]);

const char *sign_strerror(sign_err e);

#endif
