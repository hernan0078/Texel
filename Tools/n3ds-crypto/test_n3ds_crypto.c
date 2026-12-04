// SPDX-License-Identifier: GPL-3.0-or-later
// Host test for n3ds-crypto with MADE-UP keys: synthetic .3ds, .cxi and .cia
// files built by the inverse (encrypt) path, decrypted and compared byte for
// byte; resume after simulated crashes at every chunk; missing keys, seeds,
// wrong keys, damaged files.
//
//   clang -std=gnu11 -Wall -Wextra -g -O1 -fsanitize=address,undefined -o /tmp/test_n3ds_crypto \
//     test_n3ds_crypto.c n3ds_fixture.c n3c_common.c n3c_ncch.c n3c_inplace.c n3c_cia.c
//   /tmp/test_n3ds_crypto /tmp/n3ds-crypto-test
#include "n3c_internal.h"
#include "n3ds_fixture.h"

#include <CommonCrypto/CommonCrypto.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures, checks;
#define CHECK(cond, ...) do { ++checks; if (!(cond)) { ++failures; fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

static char dir[1024];
static n3ds_keys *keys;

static char *path(const char *name)
{
    static char buffers[8][1200];
    static int next;
    char *p = buffers[next++ % 8];
    snprintf(p, 1200, "%s/%s", dir, name);
    return p;
}

static uint8_t *slurp(const char *file, size_t *size)
{
    FILE *f = fopen(file, "rb");
    if (!f) { *size = 0; return NULL; }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *data = malloc(n ? (size_t)n : 1);
    if (fread(data, 1, (size_t)n, f) != (size_t)n) { free(data); data = NULL; }
    fclose(f);
    *size = (size_t)n;
    return data;
}

static bool quiet;
static bool same_files(const char *a, const char *b)
{
    size_t sa, sb;
    uint8_t *da = slurp(a, &sa), *db = slurp(b, &sb);
    bool same = da && db && sa == sb && memcmp(da, db, sa) == 0;
    if (quiet) {
    } else if (da && db && sa == sb && !same) {
        for (size_t i = 0; i < sa; ++i)
            if (da[i] != db[i]) { fprintf(stderr, "  first difference at 0x%zx\n", i); break; }
    } else if (!same) {
        fprintf(stderr, "  sizes %zu / %zu\n", sa, sb);
    }
    free(da);
    free(db);
    return same;
}

static void copy_file(const char *from, const char *to)
{
    size_t n;
    uint8_t *d = slurp(from, &n);
    FILE *f = fopen(to, "wb");
    fwrite(d, 1, n, f);
    fclose(f);
    free(d);
}

static bool exists(const char *p) { return access(p, F_OK) == 0; }

static n3ds_keys *keys_without(const char *name, const char *replace_value)
{
    char text[8192], out[8192] = "";
    n3ds_fixture_keys(text, sizeof text);
    char *save = NULL;
    for (char *line = strtok_r(text, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        size_t n = strlen(name);
        if (strncmp(line, name, n) == 0 && line[n] == '=') {
            if (!replace_value) continue;
            char changed[128];
            snprintf(changed, sizeof changed, "%s=%s\n", name, replace_value);
            strlcat(out, changed, sizeof out);
            continue;
        }
        strlcat(out, line, sizeof out);
        strlcat(out, "\n", sizeof out);
    }
    n3ds_keys *k = NULL;
    n3ds_keys_parse(out, strlen(out), &k, NULL);
    return k;
}

// ------------------------------------------------------------------ keys and primitives

static void test_keys_parser(void)
{
    const char *text =
        "# comment\r\n"
        "  generatorConstant = 00112233445566778899AABBCCDDEEFF  \r\n"
        ":AES\n"
        "slot0x2ckeyx=ffeeddccbbaa99887766554433221100 # trailing comment\n"
        "slot0x25KeyX=0011\n"                                   // too short: ignored
        "slot0x18KeyX=ZZ112233445566778899AABBCCDDEEFF\n"       // not hex: ignored
        "nfcSecret0Phrase=00112233445566778899AABBCCDDEEFF00112233\n"
        "common0=0F0E0D0C0B0A09080706050403020100\n"
        ":RSA\n"
        "slot0x1BKeyX=00112233445566778899AABBCCDDEEFF\n"     // RSA section: ignored
        ":AES\n"
        "common0=000102030405060708090A0B0C0D0E0F\n";          // last value wins
    n3ds_keys *k = NULL;
    n3ds_error e;
    CHECK(n3ds_keys_parse(text, strlen(text), &k, &e) == N3DS_OK, "parse: %s", e.message);
    CHECK(n3ds_keys_count(k) == 3, "count %zu", n3ds_keys_count(k));
    const uint8_t *g = n3ds_keys_get(k, "generatorconstant");
    CHECK(g && g[0] == 0x00 && g[15] == 0xFF, "generatorConstant");
    const uint8_t *x = n3ds_keys_get(k, "slot0x2CKeyX");
    CHECK(x && x[0] == 0xFF && x[15] == 0x00, "slot0x2CKeyX case-insensitive");
    CHECK(!n3ds_keys_get(k, "slot0x25KeyX") && !n3ds_keys_get(k, "slot0x18KeyX") && !n3ds_keys_get(k, "slot0x1BKeyX"), "ignored");
    const uint8_t *c0 = n3ds_keys_get(k, "common0");
    CHECK(c0 && c0[1] == 0x01, "last common0 wins");
    char missing[256];
    CHECK(n3ds_keys_missing(k, 0, missing, sizeof missing) == 0, "basic missing: %s", missing);
    CHECK(n3ds_keys_missing(k, 1, missing, sizeof missing) == 5, "all missing: %s", missing);
    CHECK(strcmp(missing, "slot0x25KeyX, slot0x18KeyX, slot0x1BKeyX, slot0x3DKeyX, common1") == 0, "names: %s", missing);
    n3ds_keys_free(k);
    CHECK(n3ds_keys_parse("", 0, &k, &e) == N3DS_OK && n3ds_keys_count(k) == 0, "empty");
    n3ds_keys_free(k);
}

static void test_scrambler(void)
{
    // Against a straightforward 128-bit integer version of NormalKey = ROL((ROL(X, 2) ^ Y) + C, 87).
    uint8_t x[16], y[16], c[16], got[16];
    for (int round = 0; round < 200; ++round) {
        for (int i = 0; i < 16; ++i) { x[i] = (uint8_t)(round * 7 + i * 13); y[i] = (uint8_t)(round * 31 ^ i * 5); c[i] = (uint8_t)(0xA5 ^ round ^ i); }
        if (round == 0) { memset(x, 0xFF, 16); memset(y, 0xFF, 16); memset(c, 0xFF, 16); }
        unsigned __int128 X = 0, Y = 0, C = 0;
        for (int i = 0; i < 16; ++i) { X = X << 8 | x[i]; Y = Y << 8 | y[i]; C = C << 8 | c[i]; }
        unsigned __int128 t = (X << 2 | X >> 126) ^ Y;
        t += C;
        unsigned __int128 n = t << 87 | t >> 41;
        n3c_scramble(x, y, c, got);
        uint8_t want[16];
        for (int i = 15; i >= 0; --i) { want[i] = (uint8_t)n; n >>= 8; }
        CHECK(memcmp(got, want, 16) == 0, "scrambler round %d", round);
    }
}

static void test_ctr(void)
{
    uint8_t key[16], ctr[16];
    for (int i = 0; i < 16; ++i) { key[i] = (uint8_t)i; ctr[i] = 0xFF; } // wraps all 128 bits
    ctr[0] = 0x00;
    enum { N = 70000 };
    uint8_t *whole = calloc(1, N), *pieces = calloc(1, N), *ecb = calloc(1, N + 16);
    n3c_aes_ctr_xor(key, ctr, 0, whole, N);
    // Reference: ECB of each counter block.
    uint8_t counter[16];
    memcpy(counter, ctr, 16);
    for (size_t b = 0; b < (N + 15) / 16; ++b) {
        size_t moved;
        CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key, 16, NULL, counter, 16, ecb + 16 * b, 16, &moved);
        for (int i = 15; i >= 0 && ++counter[i] == 0; --i) {}
    }
    CHECK(memcmp(whole, ecb, N) == 0, "CTR keystream with a 128-bit carry");
    // Same stream in odd pieces at odd offsets.
    size_t cuts[] = {0, 1, 17, 18, 4095, 65536 + 3, N};
    for (size_t i = 0; i + 1 < sizeof cuts / sizeof *cuts; ++i)
        n3c_aes_ctr_xor(key, ctr, cuts[i], pieces + cuts[i], cuts[i + 1] - cuts[i]);
    CHECK(memcmp(whole, pieces, N) == 0, "CTR at byte offsets");
    free(whole);
    free(pieces);
    free(ecb);
}

// ------------------------------------------------------------------ in place

typedef struct cancel_ctx { int calls, cancel_at; uint64_t last_done, total; } cancel_ctx;
static int cancel_progress(void *context, uint64_t done, uint64_t total)
{
    cancel_ctx *c = context;
    c->last_done = done;
    c->total = total;
    return ++c->calls == c->cancel_at;
}

static void round_trip(int kind, uint8_t method, uint16_t version, bool seeded)
{
    const char *ext = kind == N3DS_FIXTURE_CCI ? "3ds" : "cxi";
    char name[64], plain_name[64];
    snprintf(name, sizeof name, "rt-%02x-v%u-%d.%s", method, version, seeded, ext);
    snprintf(plain_name, sizeof plain_name, "rt-%02x-v%u-%d.plain", method, version, seeded);
    uint8_t seed[16];
    for (int i = 0; i < 16; ++i) seed[i] = (uint8_t)(0x30 + i);
    char *enc = strdup(path(name)), *plain = strdup(path(plain_name)), *db = strdup(path("seeddb.bin"));
    CHECK(n3ds_fixture_make(kind, enc, plain, NULL, method, version, seeded ? seed : NULL, seeded ? db : NULL, "Round Trip", 0) == 0,
          "fixture %s", name);
    n3ds_file_info info;
    n3ds_error e;
    CHECK(n3ds_inspect(enc, &info, &e) == N3DS_OK && info.encrypted && info.uses_seed == seeded &&
          info.format == (kind == N3DS_FIXTURE_CCI ? N3DS_FORMAT_NCSD : N3DS_FORMAT_NCCH), "inspect encrypted %s", name);
    quiet = true;
    CHECK(!same_files(enc, plain), "encryption changed %s", name);
    quiet = false;
    // Decrypting twice must not re-encrypt.
    for (int pass = 0; pass < 2; ++pass) {
        n3ds_status s = n3ds_decrypt_in_place(enc, keys, seeded ? db : NULL, NULL, NULL, &e);
        CHECK(s == N3DS_OK, "decrypt %s pass %d: %s", name, pass, e.message);
        CHECK(same_files(enc, plain), "decrypted %s matches pass %d", name, pass);
    }
    char *journal = n3c_journal_path(enc);
    CHECK(!exists(journal), "journal removed");
    free(journal);
    CHECK(n3ds_inspect(enc, &info, &e) == N3DS_OK && !info.encrypted, "inspect decrypted %s", name);
    // And the inverse gives the encrypted file back.
    remove(enc); remove(plain); remove(db);
    free(enc); free(plain); free(db);
}

static void test_round_trips(void)
{
    const uint8_t methods[] = {0x00, 0x01, 0x0A, 0x0B};
    for (size_t m = 0; m < 4; ++m)
        for (uint16_t v = 0; v <= 2; ++v) round_trip(N3DS_FIXTURE_CCI, methods[m], v, false);
    round_trip(N3DS_FIXTURE_CXI, 0x00, 2, false);
    round_trip(N3DS_FIXTURE_CXI, 0x01, 0, false);
    round_trip(N3DS_FIXTURE_CCI, 0x01, 2, true);
    round_trip(N3DS_FIXTURE_CXI, 0x00, 2, true);
}

static void test_resume(void)
{
    char *enc = strdup(path("resume.3ds")), *plain = strdup(path("resume.plain")), *work = strdup(path("resume-work.3ds"));
    CHECK(n3ds_fixture_make(N3DS_FIXTURE_CCI, enc, plain, NULL, 0x01, 2, NULL, NULL, "Resume", 200 * 1024) == 0, "fixture");
    char *journal = n3c_journal_path(work);
    n3ds_error e;
    const size_t chunk = 12 * 1024; // 3 pages per chunk; many chunks
    int tested = 0;
    for (int mode = 0; mode <= 2; ++mode) {
        for (long at = 0;; ++at) {
            copy_file(enc, work);
            n3ds_status s = n3c_decrypt_in_place(work, keys, NULL, NULL, NULL, at, mode, chunk, &e);
            if (s == N3DS_OK) break; // `at` is past the last chunk
            CHECK(s == N3DS_ERR_CANCELLED, "crash mode %d at %ld: %s", mode, at, e.message);
            CHECK(exists(journal), "journal kept");
            // A second crash while repairing, then a clean finish.
            if (at % 5 == 0) {
                s = n3c_decrypt_in_place(work, keys, NULL, NULL, NULL, 1, (mode + 1) % 3, chunk, &e);
                CHECK(s == N3DS_ERR_CANCELLED || s == N3DS_OK, "second crash: %s", e.message);
            }
            s = n3ds_decrypt_in_place(work, keys, NULL, NULL, NULL, &e);
            CHECK(s == N3DS_OK, "resume mode %d at %ld: %s", mode, at, e.message);
            CHECK(same_files(work, plain), "resumed mode %d at %ld matches", mode, at);
            CHECK(!exists(journal), "journal removed after resume");
            ++tested;
        }
    }
    CHECK(tested > 60, "crash points tested: %d", tested);
    for (int mode = 3; mode <= 4; ++mode) {
        copy_file(enc, work);
        CHECK(n3c_decrypt_in_place(work, keys, NULL, NULL, NULL, -1, mode, chunk, &e) == N3DS_ERR_CANCELLED, "finish crash %d", mode);
        n3ds_file_info info;
        CHECK(n3ds_inspect(work, &info, &e) == N3DS_OK && info.partly_decrypted, "partly decrypted after crash %d", mode);
        CHECK(n3ds_decrypt_in_place(work, keys, NULL, NULL, NULL, &e) == N3DS_OK, "resume finish %d: %s", mode, e.message);
        CHECK(same_files(work, plain), "finish crash %d matches", mode);
    }
    // Cancel from the progress callback, then continue (also with a different chunk size: the journal's wins).
    copy_file(enc, work);
    cancel_ctx cc = {.cancel_at = 4};
    CHECK(n3c_decrypt_in_place(work, keys, NULL, cancel_progress, &cc, -1, 0, chunk, &e) == N3DS_ERR_CANCELLED, "cancel");
    uint64_t paused_at = cc.last_done;
    CHECK(paused_at > 0 && paused_at < cc.total, "paused part way (%llu of %llu)", (unsigned long long)paused_at, (unsigned long long)cc.total);
    cancel_ctx cc2 = {.cancel_at = -1};
    CHECK(n3ds_decrypt_in_place(work, keys, NULL, cancel_progress, &cc2, &e) == N3DS_OK, "continue: %s", e.message);
    CHECK(same_files(work, plain), "continued matches");
    // A resumed run needs the keys again: without them it stops and keeps the journal.
    copy_file(enc, work);
    CHECK(n3c_decrypt_in_place(work, keys, NULL, NULL, NULL, 3, 1, chunk, &e) == N3DS_ERR_CANCELLED, "crash");
    n3ds_keys *partial = keys_without("slot0x25KeyX", NULL);
    CHECK(n3ds_decrypt_in_place(work, partial, NULL, NULL, NULL, &e) == N3DS_ERR_MISSING_KEY, "resume without key");
    CHECK(exists(journal), "journal kept");
    CHECK(n3ds_decrypt_in_place(work, keys, NULL, NULL, NULL, &e) == N3DS_OK && same_files(work, plain), "resume with key");
    n3ds_keys_free(partial);
    // A file changed under the journal is refused.
    copy_file(enc, work);
    CHECK(n3c_decrypt_in_place(work, keys, NULL, NULL, NULL, 2, 1, chunk, &e) == N3DS_ERR_CANCELLED, "crash");
    copy_file(plain, work);
    CHECK(n3ds_decrypt_in_place(work, keys, NULL, NULL, NULL, &e) == N3DS_ERR_CORRUPT, "changed file refused: %s", e.message);
    unlink(journal);
    // The encrypted copy put back over a half-decrypted file: refused before anything is written.
    for (int variant = 0; variant < 2; ++variant) {
        copy_file(enc, work);
        if (variant == 0) {
            CHECK(n3c_decrypt_in_place(work, keys, NULL, NULL, NULL, 5, 1, chunk, &e) == N3DS_ERR_CANCELLED, "crash");
        } else {
            cancel_ctx stop = {.cancel_at = 7};
            CHECK(n3c_decrypt_in_place(work, keys, NULL, cancel_progress, &stop, -1, 0, chunk, &e) == N3DS_ERR_CANCELLED, "cancel");
        }
        copy_file(enc, work);
        CHECK(n3ds_decrypt_in_place(work, keys, NULL, NULL, NULL, &e) == N3DS_ERR_CORRUPT && strstr(e.message, "changed"),
              "swapped-back file refused (%d): %s", variant, e.message);
        CHECK(same_files(work, enc), "nothing written to the swapped-back file (%d)", variant);
        unlink(journal);
    }
    free(journal);
    remove(enc); remove(plain); remove(work);
    free(enc); free(plain); free(work);
}

static void test_errors(void)
{
    char *enc = strdup(path("errors.3ds")), *plain = strdup(path("errors.plain")), *copy = strdup(path("errors-copy.3ds"));
    n3ds_error e;
    CHECK(n3ds_fixture_make(N3DS_FIXTURE_CCI, enc, plain, NULL, 0x0B, 2, NULL, NULL, "Errors", 0) == 0, "fixture");
    copy_file(enc, copy);
    // Missing keys: named, nothing changed.
    n3ds_keys *k = keys_without("slot0x1BKeyX", NULL);
    CHECK(n3ds_decrypt_in_place(copy, k, NULL, NULL, NULL, &e) == N3DS_ERR_MISSING_KEY && strstr(e.message, "slot0x1BKeyX"),
          "missing secondary: %s", e.message);
    n3ds_keys_free(k);
    k = keys_without("generatorConstant", NULL);
    CHECK(n3ds_decrypt_in_place(copy, k, NULL, NULL, NULL, &e) == N3DS_ERR_MISSING_KEY && strstr(e.message, "generatorConstant"),
          "missing constant: %s", e.message);
    n3ds_keys_free(k);
    CHECK(same_files(copy, enc), "untouched after missing keys");
    // A wrong key is caught by the hashes before anything is written.
    k = keys_without("slot0x2CKeyX", "000102030405060708090A0B0C0D0E0F");
    CHECK(n3ds_decrypt_in_place(copy, k, NULL, NULL, NULL, &e) == N3DS_ERR_CORRUPT, "wrong primary: %s", e.message);
    n3ds_keys_free(k);
    k = keys_without("slot0x1BKeyX", "000102030405060708090A0B0C0D0E0F");
    CHECK(n3ds_decrypt_in_place(copy, k, NULL, NULL, NULL, &e) == N3DS_ERR_CORRUPT, "wrong secondary: %s", e.message);
    n3ds_keys_free(k);
    CHECK(same_files(copy, enc), "untouched after wrong keys");
    // Damaged data in the RomFS superblock.
    {
        FILE *f = fopen(copy, "r+b");
        uint8_t head[0x200];
        fread(head, 1, 0x200, f);
        uint64_t p0 = (uint64_t)n3c_le32(head + 0x120) * 0x200;
        fseek(f, (long)p0, SEEK_SET);
        fread(head, 1, 0x200, f);
        uint64_t romfs = p0 + (uint64_t)n3c_le32(head + 0x1B0) * 0x200 + 0x10;
        fseek(f, (long)romfs, SEEK_SET);
        fputc(0x55, f);
        fclose(f);
        CHECK(n3ds_decrypt_in_place(copy, keys, NULL, NULL, NULL, &e) == N3DS_ERR_CORRUPT && strstr(e.message, "RomFS"),
              "damaged RomFS: %s", e.message);
    }
    // Truncated.
    copy_file(enc, copy);
    truncate(copy, 0x5000);
    CHECK(n3ds_decrypt_in_place(copy, keys, NULL, NULL, NULL, &e) == N3DS_ERR_CORRUPT, "truncated: %s", e.message);
    // Not a 3DS file.
    FILE *f = fopen(copy, "wb");
    for (int i = 0; i < 0x4000; ++i) fputc(i & 0xFF, f);
    fclose(f);
    CHECK(n3ds_decrypt_in_place(copy, keys, NULL, NULL, NULL, &e) == N3DS_ERR_UNSUPPORTED_FORMAT, "not 3ds: %s", e.message);
    n3ds_file_info info;
    CHECK(n3ds_inspect(copy, &info, &e) == N3DS_ERR_UNSUPPORTED_FORMAT, "inspect not 3ds");
    // Seeds: none, a wrong one, the right one.
    uint8_t seed[16], wrong[16];
    for (int i = 0; i < 16; ++i) { seed[i] = (uint8_t)(i * 9); wrong[i] = (uint8_t)(i * 9 + 1); }
    char *db = strdup(path("seed-ok.bin")), *wrong_db = strdup(path("seed-wrong.bin")), *scratch = strdup(path("seed-scratch.3ds"));
    CHECK(n3ds_fixture_make(N3DS_FIXTURE_CCI, enc, plain, NULL, 0x00, 2, seed, db, "Seeded", 0) == 0, "seeded fixture");
    CHECK(n3ds_fixture_make(N3DS_FIXTURE_CXI, scratch, NULL, NULL, 0x00, 2, wrong, wrong_db, "Wrong", 0) == 0, "wrong seed db");
    copy_file(enc, copy);
    CHECK(n3ds_decrypt_in_place(copy, keys, NULL, NULL, NULL, &e) == N3DS_ERR_NEEDS_SEED && strstr(e.message, "0004000000ABC100"),
          "no seeddb: %s", e.message);
    CHECK(n3ds_decrypt_in_place(copy, keys, path("no-such-seeddb.bin"), NULL, NULL, &e) == N3DS_ERR_NEEDS_SEED, "missing seeddb file");
    CHECK(n3ds_decrypt_in_place(copy, keys, wrong_db, NULL, NULL, &e) == N3DS_ERR_NEEDS_SEED && strstr(e.message, "doesn't match"),
          "wrong seed: %s", e.message);
    CHECK(same_files(copy, enc), "untouched without the seed");
    CHECK(n3ds_decrypt_in_place(copy, keys, db, NULL, NULL, &e) == N3DS_OK && same_files(copy, plain), "with seed: %s", e.message);
    remove(enc); remove(plain); remove(copy); remove(db); remove(wrong_db); remove(scratch);
    free(enc); free(plain); free(copy); free(db); free(wrong_db); free(scratch);
}

// ------------------------------------------------------------------ CIA

static void test_cia(uint8_t method, bool seeded)
{
    char *enc = strdup(path("game.cia")), *plain = strdup(path("game-plain.cia")), *cxi = strdup(path("game-plain.cxi"));
    char *out = strdup(path("game-out.cia")), *out_cxi = strdup(path("game-out.cxi")), *db = strdup(path("cia-seeddb.bin"));
    uint8_t seed[16];
    for (int i = 0; i < 16; ++i) seed[i] = (uint8_t)(0xC0 ^ i);
    n3ds_error e;
    CHECK(n3ds_fixture_make(N3DS_FIXTURE_CIA, enc, plain, cxi, method, 2, seeded ? seed : NULL, seeded ? db : NULL, "CIA Game", 0) == 0,
          "cia fixture");
    n3ds_file_info info;
    CHECK(n3ds_inspect(enc, &info, &e) == N3DS_OK && info.format == N3DS_FORMAT_CIA && info.encrypted &&
          info.title_id == 0x0004000000ABC100ull, "inspect cia");
    const char *seeddb = seeded ? db : NULL;
    CHECK(n3ds_decrypt_cia(enc, out, N3DS_CIA_OUTPUT_CIA, keys, seeddb, NULL, NULL, &e) == N3DS_OK, "cia -> cia: %s", e.message);
    CHECK(same_files(out, plain), "decrypted cia matches (method %02x seed %d)", method, seeded);
    CHECK(n3ds_inspect(out, &info, &e) == N3DS_OK && !info.encrypted, "decrypted cia inspects clear");
    CHECK(n3ds_decrypt_cia(enc, out_cxi, N3DS_CIA_OUTPUT_CXI, keys, seeddb, NULL, NULL, &e) == N3DS_OK, "cia -> cxi: %s", e.message);
    CHECK(same_files(out_cxi, cxi), "decrypted cxi matches");
    // Decrypting the decrypted .cia again changes nothing.
    CHECK(n3ds_decrypt_cia(out, out, N3DS_CIA_OUTPUT_CIA, keys, seeddb, NULL, NULL, &e) == N3DS_OK && same_files(out, plain),
          "clear cia again: %s", e.message);
    if (seeded) {
        CHECK(n3ds_decrypt_cia(enc, out_cxi, N3DS_CIA_OUTPUT_CXI, keys, NULL, NULL, NULL, &e) == N3DS_ERR_NEEDS_SEED, "cia needs seed");
        char tmp[1300];
        snprintf(tmp, sizeof tmp, "%s.texel-tmp", out_cxi);
        CHECK(!exists(tmp), "no temporary left");
    }
    // In place (replace the .cia).
    char *work = strdup(path("game-work.cia"));
    copy_file(enc, work);
    CHECK(n3ds_decrypt_cia(work, work, N3DS_CIA_OUTPUT_CIA, keys, seeddb, NULL, NULL, &e) == N3DS_OK && same_files(work, plain),
          "cia replaced in place: %s", e.message);
    // Missing and wrong common keys; cancel.
    n3ds_keys *k = keys_without("common1", NULL);
    CHECK(n3ds_decrypt_cia(enc, out, N3DS_CIA_OUTPUT_CXI, k, seeddb, NULL, NULL, &e) == N3DS_ERR_MISSING_KEY && strstr(e.message, "common1"),
          "missing common1: %s", e.message);
    n3ds_keys_free(k);
    k = keys_without("common1", "00000000000000000000000000000001");
    CHECK(n3ds_decrypt_cia(enc, out_cxi, N3DS_CIA_OUTPUT_CXI, k, seeddb, NULL, NULL, &e) == N3DS_ERR_CORRUPT, "wrong common1: %s", e.message);
    n3ds_keys_free(k);
    cancel_ctx cc = {.cancel_at = 1};
    remove(out_cxi);
    CHECK(n3ds_decrypt_cia(enc, out_cxi, N3DS_CIA_OUTPUT_CXI, keys, seeddb, cancel_progress, &cc, &e) == N3DS_ERR_CANCELLED, "cia cancel");
    char tmp[1300];
    snprintf(tmp, sizeof tmp, "%s.texel-tmp", out_cxi);
    CHECK(!exists(tmp) && !exists(out_cxi), "cancel leaves nothing");
    // Damaged content (hash mismatch against the TMD).
    copy_file(enc, work);
    {
        size_t n;
        uint8_t *d = slurp(work, &n);
        d[n - 0x3AC0 - 0x40] ^= 1; // inside the last content
        FILE *f = fopen(work, "wb");
        fwrite(d, 1, n, f);
        fclose(f);
        free(d);
    }
    CHECK(n3ds_decrypt_cia(work, out, N3DS_CIA_OUTPUT_CIA, keys, seeddb, NULL, NULL, &e) == N3DS_ERR_CORRUPT, "damaged cia: %s", e.message);
    remove(enc); remove(plain); remove(cxi); remove(out); remove(out_cxi); remove(db); remove(work);
    free(enc); free(plain); free(cxi); free(out); free(out_cxi); free(db); free(work);
}

int main(int argc, char **argv)
{
    snprintf(dir, sizeof dir, "%s", argc > 1 ? argv[1] : "/tmp/n3ds-crypto-test");
    mkdir(dir, 0755);
    char text[8192];
    n3ds_fixture_keys(text, sizeof text);
    n3ds_error e;
    if (n3ds_keys_parse(text, strlen(text), &keys, &e) != N3DS_OK) { fprintf(stderr, "keys: %s\n", e.message); return 1; }
    test_keys_parser();
    test_scrambler();
    test_ctr();
    test_round_trips();
    test_resume();
    test_errors();
    test_cia(0x00, false);
    test_cia(0x01, false);
    test_cia(0x0A, true);
    n3ds_keys_free(keys);
    printf("%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
