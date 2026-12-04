// SPDX-License-Identifier: GPL-3.0-or-later
// Errors, CommonCrypto wrappers, the keys-file parser and license readers.
//
// The RIF layout and the NoNpDrm "fake license" account ID follow Vita3K
// (packages/license.h, GPL-2.0-or-later) and pkg2zip (Unlicense). The
// sealedkey layout follows the public PFS documentation. No key values are
// stored here: every key is looked up by name in the player's keys file.
#include "vc_internal.h"

#include <CommonCrypto/CommonCrypto.h>
#include <ctype.h>
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

vita_status vc_fail(vita_error *error, vita_status code, const char *format, ...)
{
    if (error) {
        error->code = code;
        va_list args;
        va_start(args, format);
        vsnprintf(error->message, sizeof(error->message), format, args);
        va_end(args);
    }
    return code;
}

const char *vita_status_name(vita_status status)
{
    switch (status) {
    case VITA_OK: return "ok";
    case VITA_ERR_INVALID_ARGUMENT: return "invalid argument";
    case VITA_ERR_IO: return "file error";
    case VITA_ERR_NO_MEMORY: return "out of memory";
    case VITA_ERR_KEYS_FILE: return "invalid keys file";
    case VITA_ERR_MISSING_KEY: return "missing key";
    case VITA_ERR_NO_LICENSE: return "no license";
    case VITA_ERR_WRONG_LICENSE: return "wrong license";
    case VITA_ERR_UNSUPPORTED_LICENSE: return "unsupported license";
    case VITA_ERR_UNSUPPORTED_FORMAT: return "unsupported format";
    case VITA_ERR_NO_SPACE: return "not enough space";
    case VITA_ERR_CORRUPT: return "corrupt file";
    case VITA_ERR_CANCELLED: return "cancelled";
    }
    return "unknown error";
}

// ------------------------------------------------------------------ crypto

int vc_aes_ecb(bool encrypt, const uint8_t *key, size_t key_len, const uint8_t *in, uint8_t *out, size_t len)
{
    if (len % 16) return -1;
    size_t moved = 0;
    CCCryptorStatus s = CCCrypt(encrypt ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, kCCOptionECBMode, key, key_len,
                                NULL, in, len, out, len, &moved);
    return s == kCCSuccess && moved == len ? 0 : -1;
}

int vc_aes_cbc(bool encrypt, const uint8_t *key, size_t key_len, const uint8_t iv[16], const uint8_t *in, uint8_t *out,
               size_t len)
{
    if (len % 16) return -1;
    if (!len) return 0;
    size_t moved = 0;
    CCCryptorStatus s =
        CCCrypt(encrypt ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, 0, key, key_len, iv, in, len, out, len, &moved);
    return s == kCCSuccess && moved == len ? 0 : -1;
}

int vc_aes_ctr(const uint8_t *key, size_t key_len, const uint8_t iv[16], const uint8_t *in, uint8_t *out, size_t len)
{
    enum { BLOCKS = 256 };
    uint8_t counter[16], stream[16 * BLOCKS], counters[16 * BLOCKS];
    memcpy(counter, iv, 16);
    CCCryptorRef ref = NULL;
    if (CCCryptorCreate(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key, key_len, NULL, &ref) != kCCSuccess) return -1;
    int result = 0;
    for (size_t done = 0; done < len && !result;) {
        size_t chunk = len - done < sizeof(stream) ? len - done : sizeof(stream);
        size_t blocks = (chunk + 15) / 16;
        for (size_t b = 0; b < blocks; ++b) {
            memcpy(counters + 16 * b, counter, 16);
            for (int i = 15; i >= 0 && ++counter[i] == 0; --i) {}
        }
        size_t moved = 0;
        if (CCCryptorUpdate(ref, counters, 16 * blocks, stream, sizeof(stream), &moved) != kCCSuccess ||
            moved != 16 * blocks) {
            result = -1;
            break;
        }
        for (size_t i = 0; i < chunk; ++i) out[done + i] = in[done + i] ^ stream[i];
        done += chunk;
    }
    CCCryptorRelease(ref);
    return result;
}

void vc_hmac_sha1(const uint8_t *key, size_t key_len, const void *data, size_t len, uint8_t out[20])
{
    CCHmac(kCCHmacAlgSHA1, key, key_len, data, len, out);
}

void vc_hmac_sha256(const uint8_t *key, size_t key_len, const void *data, size_t len, uint8_t out[32])
{
    CCHmac(kCCHmacAlgSHA256, key, key_len, data, len, out);
}

void vc_sha256(const void *data, size_t len, uint8_t out[32])
{
    CC_SHA256(data, (CC_LONG)len, out);
}

// ------------------------------------------------------------------ keys

typedef struct key_spec {
    const char *name;
    uint8_t length;
    uint8_t set;
} key_spec;

// Every key the pipeline can use. Values come only from the player's file.
static const key_spec KEY_SPECS[] = {
    {"pfs_keygen_key", 16, VITA_KEYSET_PFS},
    {"pfs_hmac_key0", 20, VITA_KEYSET_PFS},
    {"pfs_hmac_key1", 20, VITA_KEYSET_PFS},
    {"pfs_secret_iv", 16, VITA_KEYSET_PFS},

    {"npdrm_klic_key_0", 16, VITA_KEYSET_SELF_APP},
    {"npdrm_klic_iv_0", 16, VITA_KEYSET_SELF_APP},
    {"npdrm_klic_key_1", 16, VITA_KEYSET_SELF_APP},
    {"npdrm_klic_iv_1", 16, VITA_KEYSET_SELF_APP},
    {"self_app_key_rev0_legacy", 32, VITA_KEYSET_SELF_APP},
    {"self_app_iv_rev0_legacy", 16, VITA_KEYSET_SELF_APP},
    {"self_app_key_rev0", 32, VITA_KEYSET_SELF_APP},
    {"self_app_iv_rev0", 16, VITA_KEYSET_SELF_APP},
    {"self_app_key_rev1", 32, VITA_KEYSET_SELF_APP},
    {"self_app_iv_rev1", 16, VITA_KEYSET_SELF_APP},
    {"self_app_key_rev2", 32, VITA_KEYSET_SELF_APP},
    {"self_app_iv_rev2", 16, VITA_KEYSET_SELF_APP},
    {"self_app_key_rev3", 32, VITA_KEYSET_SELF_APP},
    {"self_app_iv_rev3", 16, VITA_KEYSET_SELF_APP},
    {"self_app_key_rev4", 32, VITA_KEYSET_SELF_APP},
    {"self_app_iv_rev4", 16, VITA_KEYSET_SELF_APP},
    {"self_app_key_rev5", 32, VITA_KEYSET_SELF_APP},
    {"self_app_iv_rev5", 16, VITA_KEYSET_SELF_APP},

    {"self_user_key_rev0_legacy", 32, VITA_KEYSET_SELF_USER},
    {"self_user_iv_rev0_legacy", 16, VITA_KEYSET_SELF_USER},
    {"self_user_key_rev0", 32, VITA_KEYSET_SELF_USER},
    {"self_user_iv_rev0", 16, VITA_KEYSET_SELF_USER},
    {"self_user_key_rev1", 32, VITA_KEYSET_SELF_USER},
    {"self_user_iv_rev1", 16, VITA_KEYSET_SELF_USER},
    {"self_user_key_rev2", 32, VITA_KEYSET_SELF_USER},
    {"self_user_iv_rev2", 16, VITA_KEYSET_SELF_USER},
    {"self_user_key_rev3", 32, VITA_KEYSET_SELF_USER},
    {"self_user_iv_rev3", 16, VITA_KEYSET_SELF_USER},
    {"self_user_key_rev4", 32, VITA_KEYSET_SELF_USER},
    {"self_user_iv_rev4", 16, VITA_KEYSET_SELF_USER},
    {"self_user_key_rev5", 32, VITA_KEYSET_SELF_USER},
    {"self_user_iv_rev5", 16, VITA_KEYSET_SELF_USER},

    {"sealedkey_hmac_key", 16, VITA_KEYSET_SEALEDKEY},
    {"sealedkey_enc_key", 16, VITA_KEYSET_SEALEDKEY},
};
#define KEY_COUNT (sizeof(KEY_SPECS) / sizeof(KEY_SPECS[0]))

struct vita_keys {
    bool present[KEY_COUNT];
    uint8_t value[KEY_COUNT][32];
};

static int spec_index(const char *name, size_t length)
{
    for (size_t i = 0; i < KEY_COUNT; ++i)
        if (strlen(KEY_SPECS[i].name) == length && !strncasecmp(KEY_SPECS[i].name, name, length)) return (int)i;
    return -1;
}

static int hex_value(int c)
{
    if (c >= '0' && c <= '9') return c - '0';
    c = tolower(c);
    return c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
}

vita_status vita_keys_parse(const char *text, size_t length, vita_keys **out, vita_error *error)
{
    if (!out || (!text && length)) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "No keys text given.");
    *out = NULL;
    vita_keys *keys = calloc(1, sizeof(*keys));
    if (!keys) return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading the keys file.");
    size_t line_number = 0;
    for (size_t pos = 0; pos < length;) {
        size_t end = pos;
        while (end < length && text[end] != '\n') ++end;
        ++line_number;
        const char *line = text + pos;
        size_t n = end - pos;
        pos = end + 1;
        // Strip comments, then surrounding whitespace.
        for (size_t i = 0; i < n; ++i)
            if (line[i] == '#' || line[i] == ';') { n = i; break; }
        while (n && isspace((unsigned char)line[n - 1])) --n;
        while (n && isspace((unsigned char)*line)) { ++line; --n; }
        if (!n) continue;
        const char *eq = memchr(line, '=', n);
        if (!eq) {
            vita_keys_free(keys);
            return vc_fail(error, VITA_ERR_KEYS_FILE, "Keys file line %zu has no '=' (expected name = hex).", line_number);
        }
        size_t name_len = (size_t)(eq - line);
        while (name_len && isspace((unsigned char)line[name_len - 1])) --name_len;
        const char *hex = eq + 1;
        size_t hex_len = n - (size_t)(hex - line);
        while (hex_len && isspace((unsigned char)*hex)) { ++hex; --hex_len; }
        int index = spec_index(line, name_len);
        if (index < 0) continue; // unknown names are ignored
        const key_spec *spec = &KEY_SPECS[index];
        uint8_t value[32];
        size_t digits = 0;
        for (size_t i = 0; i < hex_len; ++i) {
            int v = hex_value((unsigned char)hex[i]);
            if (v < 0) {
                if (isspace((unsigned char)hex[i])) continue;
                vita_keys_free(keys);
                return vc_fail(error, VITA_ERR_KEYS_FILE, "Key %s on line %zu is not hexadecimal.", spec->name,
                               line_number);
            }
            if (digits / 2 >= spec->length) { ++digits; continue; }
            if (digits % 2 == 0) value[digits / 2] = (uint8_t)(v << 4);
            else value[digits / 2] |= (uint8_t)v;
            ++digits;
        }
        if (digits != 2u * spec->length) {
            vita_keys_free(keys);
            return vc_fail(error, VITA_ERR_KEYS_FILE, "Key %s on line %zu must be %u bytes (%u hex digits), found %zu digits.",
                           spec->name, line_number, spec->length, 2u * spec->length, digits);
        }
        memcpy(keys->value[index], value, spec->length);
        keys->present[index] = true;
    }
    *out = keys;
    return VITA_OK;
}

vita_status vita_keys_load_file(const char *path, vita_keys **out, vita_error *error)
{
    if (!path || !out) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "No keys file path given.");
    FILE *f = fopen(path, "rb");
    if (!f) return vc_fail(error, VITA_ERR_IO, "Cannot open keys file %s: %s", path, strerror(errno));
    char *text = NULL;
    size_t size = 0, capacity = 0;
    for (;;) {
        if (capacity - size < 4096) {
            if (capacity > (1u << 20)) {
                free(text);
                fclose(f);
                return vc_fail(error, VITA_ERR_KEYS_FILE, "The keys file is larger than 1 MB.");
            }
            char *more = realloc(text, capacity += 8192);
            if (!more) {
                free(text);
                fclose(f);
                return vc_fail(error, VITA_ERR_NO_MEMORY, "Out of memory reading the keys file.");
            }
            text = more;
        }
        size_t got = fread(text + size, 1, capacity - size, f);
        size += got;
        if (!got) break;
    }
    int failed = ferror(f);
    fclose(f);
    if (failed) {
        free(text);
        return vc_fail(error, VITA_ERR_IO, "Cannot read keys file %s.", path);
    }
    vita_status status = vita_keys_parse(text, size, out, error);
    free(text);
    return status;
}

void vita_keys_free(vita_keys *keys)
{
    if (keys) memset(keys, 0, sizeof(*keys));
    free(keys);
}

size_t vita_keys_missing(const vita_keys *keys, unsigned sets, char *buffer, size_t capacity)
{
    size_t missing = 0, used = 0;
    if (buffer && capacity) buffer[0] = 0;
    for (size_t i = 0; i < KEY_COUNT; ++i) {
        if (!(KEY_SPECS[i].set & sets) || (keys && keys->present[i])) continue;
        if (buffer && capacity) {
            int n = snprintf(buffer + used, capacity - used, "%s%s", missing ? ", " : "", KEY_SPECS[i].name);
            if (n > 0) used = (size_t)n < capacity - used ? used + (size_t)n : capacity - 1;
        }
        ++missing;
    }
    return missing;
}

const uint8_t *vita_keys_get(const vita_keys *keys, const char *name, size_t *length)
{
    int index = keys && name ? spec_index(name, strlen(name)) : -1;
    if (index < 0 || !keys->present[index]) return NULL;
    if (length) *length = KEY_SPECS[index].length;
    return keys->value[index];
}

const uint8_t *vc_key(const vita_keys *keys, const char *name, size_t length, vita_error *error)
{
    size_t actual = 0;
    const uint8_t *value = vita_keys_get(keys, name, &actual);
    if (!value || actual != length) {
        vc_fail(error, VITA_ERR_MISSING_KEY, "The keys file has no %s. Add it to your keys file and try again.", name);
        return NULL;
    }
    return value;
}

// ------------------------------------------------------------------ licenses

// RIF layout (big-endian fields): 0x08 account ID, 0x10 content ID (0x30),
// 0x50 key (klicensee). NoNpDrm writes the account ID 0x0123456789ABCDEF in
// little-endian byte order; such "fake" licenses carry the klicensee in clear.
// Real licenses hold the key encrypted for one console, which we cannot undo.
static const uint8_t FAKE_ACCOUNT_ID[8] = {0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01};

vita_status vita_license_parse(const uint8_t *rif, size_t length, vita_license *out, vita_error *error)
{
    if (!rif || !out) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "No license given.");
    memset(out, 0, sizeof(*out));
    if (length != 512)
        return vc_fail(error, VITA_ERR_NO_LICENSE, "A Vita license (.rif or work.bin) is 512 bytes; this one is %zu.", length);
    const uint8_t *id = rif + 0x10;
    size_t id_len = 0;
    while (id_len < 0x30 && id[id_len]) ++id_len;
    if (id_len != 36)
        return vc_fail(error, VITA_ERR_NO_LICENSE, "This file is not a Vita license (no content ID).");
    for (size_t i = 0; i < id_len; ++i)
        if (id[i] < 0x20 || id[i] > 0x7e) return vc_fail(error, VITA_ERR_NO_LICENSE, "This file is not a Vita license.");
    memcpy(out->content_id, id, 36);
    out->content_id[36] = 0;
    out->is_fake = !memcmp(rif + 0x08, FAKE_ACCOUNT_ID, 8);
    if (!out->is_fake)
        return vc_fail(error, VITA_ERR_UNSUPPORTED_LICENSE,
                       "The license for %s is bound to one console, so its key cannot be read. Use a NoNpDrm license "
                       "(work.bin) made for this game.",
                       out->content_id);
    memcpy(out->klicensee, rif + 0x50, 16);
    static const uint8_t zero[16];
    if (!memcmp(out->klicensee, zero, 16))
        return vc_fail(error, VITA_ERR_WRONG_LICENSE, "The license for %s has an empty key.", out->content_id);
    return VITA_OK;
}

vita_status vita_license_load_file(const char *path, vita_license *out, vita_error *error)
{
    if (!path || !out) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "No license path given.");
    FILE *f = fopen(path, "rb");
    if (!f)
        return vc_fail(error, errno == ENOENT ? VITA_ERR_NO_LICENSE : VITA_ERR_IO, "Cannot open license %s: %s", path,
                       strerror(errno));
    uint8_t rif[513];
    size_t got = fread(rif, 1, sizeof(rif), f);
    fclose(f);
    return vita_license_parse(rif, got, out, error);
}

// sealedkey: "pfsSKKey", type 2.0, 6 padding bytes, IV, encrypted key,
// HMAC-SHA256 of the first 0x30 bytes.
vita_status vita_sealedkey_decrypt(const uint8_t *sk, size_t length, const vita_keys *keys, uint8_t klicensee[16],
                                   vita_error *error)
{
    if (!sk || !klicensee) return vc_fail(error, VITA_ERR_INVALID_ARGUMENT, "No sealedkey given.");
    static const uint8_t zero[6];
    if (length < 0x60 || memcmp(sk, "pfsSKKey", 8) || sk[8] != 2 || sk[9] != 0 || memcmp(sk + 10, zero, 6))
        return vc_fail(error, VITA_ERR_CORRUPT, "sealedkey is not in the expected format.");
    const uint8_t *hmac_key = vc_key(keys, "sealedkey_hmac_key", 16, error);
    const uint8_t *enc_key = vc_key(keys, "sealedkey_enc_key", 16, error);
    if (!hmac_key || !enc_key) return VITA_ERR_MISSING_KEY;
    uint8_t mac[32];
    vc_hmac_sha256(hmac_key, 16, sk, 0x30, mac);
    if (memcmp(mac, sk + 0x30, 32)) return vc_fail(error, VITA_ERR_WRONG_LICENSE, "sealedkey does not match the keys file.");
    if (vc_aes_cbc(false, enc_key, 16, sk + 0x10, sk + 0x20, klicensee, 16))
        return vc_fail(error, VITA_ERR_CORRUPT, "Could not decrypt sealedkey.");
    return VITA_OK;
}
