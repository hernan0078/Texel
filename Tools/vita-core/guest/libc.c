// SPDX-License-Identifier: GPL-3.0-or-later
// These functions are compiled for the guest ARM CPU. All pointers are Vita addresses.
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>

int notify_np_offline(void (*callback)(int, int, void *), void *userdata)
{
    callback(1, 0, userdata); // SCE_NP_SERVICE_STATE_SIGNED_OUT
    return 0;
}

void *memset(void *out, int byte, size_t n)
{
    unsigned char *d = out;
    while (n--) *d++ = (unsigned char)byte;
    return out;
}
void *memcpy(void *out, const void *src, size_t n)
{
    unsigned char *d = out;
    const unsigned char *s = src;
    while (n--) *d++ = *s++;
    return out;
}
void *memmove(void *out, const void *src, size_t n)
{
    unsigned char *d = out;
    const unsigned char *s = src;
    if ((uintptr_t)d <= (uintptr_t)s || (uintptr_t)d - (uintptr_t)s >= n) return memcpy(out, src, n);
    while (n) { --n; d[n] = s[n]; }
    return out;
}
int memcmp(const void *left, const void *right, size_t n)
{
    const unsigned char *a = left, *b = right;
    for (size_t i = 0; i < n; ++i) if (a[i] != b[i]) return (int)a[i] - (int)b[i];
    return 0;
}
size_t strlen(const char *s) { const char *end = s; while (*end) ++end; return (size_t)(end - s); }
size_t strnlen(const char *s, size_t n) { size_t i = 0; while (i < n && s[i]) ++i; return i; }
int strncmp(const char *a, const char *b, size_t n)
{
    while (n) {
        unsigned char x = (unsigned char)*a++, y = (unsigned char)*b++;
        if (x != y || !x) return (int)x - (int)y;
        --n;
    }
    return 0;
}
int strcmp(const char *a, const char *b) { return strncmp(a, b, (size_t)-1); }
char *strcpy(char *d, const char *s) { memcpy(d, s, strlen(s) + 1); return d; }
char *strncpy(char *d, const char *s, size_t n)
{
    size_t copied = strnlen(s, n);
    memcpy(d, s, copied);
    memset(d + copied, 0, n - copied);
    return d;
}
char *strchr(const char *s, int c)
{
    for (;;) {
        if ((unsigned char)*s == (unsigned char)c) return (char *)s;
        if (!*s++) return NULL;
    }
}
char *strrchr(const char *s, int c)
{
    const char *found = NULL;
    do { if ((unsigned char)*s == (unsigned char)c) found = s; } while (*s++);
    return (char *)found;
}

int abs(int value) { return value < 0 ? (int)(0u - (unsigned)value) : value; }
char *strcat(char *out, const char *tail)
{
    strcpy(out + strlen(out), tail);
    return out;
}
char *strstr(const char *s, const char *needle)
{
    size_t length = strlen(needle);
    if (!length) return (char *)s;
    for (; *s; ++s) if ((*s == *needle) && !strncmp(s, needle, length)) return (char *)s;
    return NULL;
}
static unsigned char ascii_lower(unsigned char c) { return c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : c; }
int strncasecmp(const char *a, const char *b, size_t limit)
{
    for (; limit; --limit) {
        int x = ascii_lower((unsigned char)*a++), y = ascii_lower((unsigned char)*b++);
        if (!x || x != y) return x - y;
    }
    return 0;
}
int strcasecmp(const char *a, const char *b) { return strncasecmp(a, b, (size_t)-1); }

typedef void (*destructor)(void *);
struct finalizer { destructor function; void *object, *dso; };
static struct finalizer finalizers[2048];
static unsigned finalizer_count;
static void *main_dso;

void vita_set_dso(void *dso) { main_dso = dso; }
int vita_cxa_atexit(destructor function, void *object, void *dso)
{
    if (!function || finalizer_count == sizeof(finalizers) / sizeof(finalizers[0])) return -1;
    finalizers[finalizer_count++] = (struct finalizer){function, object, dso ? dso : main_dso};
    return 0;
}
int vita_aeabi_atexit(void *object, destructor function, void *dso)
{
    return vita_cxa_atexit(function, object, dso);
}
void vita_cxa_finalize(void *dso)
{
    for (unsigned i = finalizer_count; i;) {
        struct finalizer *f = &finalizers[--i];
        if (!f->function || (dso && f->dso != dso)) continue;
        destructor call = f->function;
        f->function = NULL;
        call(f->object);
        i = finalizer_count; // Finalizers can register additional finalizers.
    }
    while (finalizer_count && !finalizers[finalizer_count-1].function) --finalizer_count;
}

// The emulated console keeps recent output available in guest memory for diagnostics.
static volatile uint8_t console_bytes[4096];
static uint32_t console_write;

void _putchar(char ch)
{
    console_bytes[console_write++ % sizeof(console_bytes)] = (uint8_t)ch;
}
int putchar(int ch)
{
    _putchar((char)ch);
    return (unsigned char)ch;
}
int puts(const char *s)
{
    while (*s) _putchar(*s++);
    return putchar('\n');
}

int vita_debug_log(const char *file, int line, int severity, const char *component, const char *format, ...)
{
    extern int vprintf_(const char *, va_list);
    (void)file; (void)line; (void)severity; (void)component;
    if (format) {
        va_list args;
        va_start(args, format);
        vprintf_(format, args);
        va_end(args);
        putchar('\n');
    }
    return 0;
}

size_t vita_wcslen(const uint16_t *s)
{
    const uint16_t *end=s;
    while (*end) ++end;
    return (size_t)(end-s);
}

size_t vita_mbstowcs(uint16_t *out, const char *text, size_t capacity)
{
    const uint8_t *s = (const uint8_t *)text;
    size_t written = 0;
    while (!out || written < capacity) {
        uint32_t value = *s++;
        if (!value) { if (out) out[written] = 0; break; }
        if (value >= 0x80) {
            unsigned more;
            uint32_t minimum;
            if (value >= 0xc2 && value < 0xe0) { more = 1; minimum = 0x80; value &= 0x1f; }
            else if (value >= 0xe0 && value < 0xf0) { more = 2; minimum = 0x800; value &= 0x0f; }
            else if (value >= 0xf0 && value <= 0xf4) { more = 3; minimum = 0x10000; value &= 7; }
            else return (size_t)-1;
            for (unsigned i = 0; i < more; ++i) {
                uint8_t next = *s++;
                if ((next & 0xc0) != 0x80) return (size_t)-1;
                value = (value << 6) | (next & 0x3f);
            }
            if (value < minimum || value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff)) return (size_t)-1;
        }
        if (value > 0xffff) {
            if (out && capacity - written < 2) break;
            value -= 0x10000;
            if (out) out[written] = (uint16_t)(0xd800 + (value >> 10));
            ++written;
            value = 0xdc00 + (value & 0x3ff);
        }
        if (out) out[written] = (uint16_t)value;
        ++written;
    }
    return written;
}
uint16_t *vita_wcsrchr(const uint16_t *s, uint16_t c)
{
    const uint16_t *found=NULL;
    do { if (*s==c) found=s; } while (*s++);
    return (uint16_t *)found;
}

// The Vita C runtime uses 32-bit Unix seconds and the nine standard tm fields.
int32_t *vita_gmtime(const int32_t *timep)
{
    static int32_t tm[9];
    static const uint8_t month_days[] = {31,28,31,30,31,30,31,31,30,31,30,31};
    if (!timep) return NULL;
    int32_t days = *timep / 86400, within = *timep % 86400;
    if (within < 0) { --days; within += 86400; }
    tm[0] = within % 60;
    tm[1] = within / 60 % 60;
    tm[2] = within / 3600;
    tm[6] = (days % 7 + 11) % 7; // Thursday, 1 January 1970
    int year = 1970;
    while (days < 0) { --year; days += 365 + (year % 4 == 0); }
    while (days >= 365 + (year % 4 == 0)) { days -= 365 + (year % 4 == 0); ++year; }
    tm[5] = year - 1900;
    tm[7] = days;
    int month = 0;
    while (month < 11) {
        int length = month_days[month] + (month == 1 && year % 4 == 0);
        if (days < length) break;
        days -= length;
        ++month;
    }
    tm[3] = days + 1;
    tm[4] = month;
    tm[8] = 0;
    return tm;
}

static uint32_t rand_state;
static int rand_seeded;
void vita_srand(unsigned seed) { rand_state = seed; rand_seeded = 1; }
int vita_rand(void)
{
    if (!rand_seeded) vita_srand(1);
    rand_state = rand_state * 1103515245u + 12345u;
    return (int)((rand_state >> 16) & 0x7fffu);
}

uint16_t *vita_wmemcpy(uint16_t *dst, const uint16_t *src, size_t size)
{
    return memcpy(dst, src, size * sizeof(*dst));
}
uint16_t *vita_wmemmove(uint16_t *dst, const uint16_t *src, size_t size)
{
    return memmove(dst, src, size * sizeof(*dst));
}
uint16_t *vita_wmemset(uint16_t *dst, uint16_t value, size_t size)
{
    for (size_t i = 0; i < size; ++i) dst[i] = value;
    return dst;
}

typedef int (*compare_elements)(const void *, const void *);
static void swap_elements(unsigned char *a, unsigned char *b, size_t width)
{
    for (size_t i = 0; i < width; ++i) {
        unsigned char old = a[i];
        a[i] = b[i];
        b[i] = old;
    }
}
static void sift_down(unsigned char *base, size_t root, size_t count, size_t width, compare_elements compare)
{
    while (root < count / 2) {
        size_t child = root * 2 + 1;
        if (child + 1 < count && compare(base + child * width, base + (child + 1) * width) < 0) ++child;
        if (compare(base + root * width, base + child * width) >= 0) break;
        swap_elements(base + root * width, base + child * width, width);
        root = child;
    }
}
void vita_qsort(void *array, size_t count, size_t width, compare_elements compare)
{
    if (count < 2 || !width || count > SIZE_MAX / width) return;
    unsigned char *base = array;
    for (size_t i = count / 2; i; --i) sift_down(base, i - 1, count, width, compare);
    while (--count) {
        swap_elements(base, base + count * width, width);
        sift_down(base, 0, count, width, compare);
    }
}

static unsigned int digit_value(unsigned char c)
{
    if (c>='0' && c<='9') return c-'0';
    if (c>='a' && c<='z') return c-'a'+10u;
    if (c>='A' && c<='Z') return c-'A'+10u;
    return 36;
}

static uint32_t parse_long(const char *text, char **end, int base, int signed_range)
{
    const char *s=text;
    if (end) *end=(char *)text;
    if (!text || (base!=0 && (base<2 || base>36))) return 0;
    while (*s==' ' || (*s>='\t' && *s<='\r')) ++s;
    int negative=*s=='-';
    if (negative || *s=='+') ++s;
    if ((!base || base==16) && s[0]=='0' && (s[1]=='x' || s[1]=='X') && digit_value(s[2])<16) { s+=2; base=16; }
    if (!base) base=*s=='0'?8:10;
    const char *digits=s;
    uint32_t limit = signed_range ? (negative ? 0x80000000u : 0x7fffffffu) : UINT32_MAX;
    uint64_t value = 0;
    for (unsigned d=digit_value(*s);d<(unsigned)base;d=digit_value(*++s)) {
        if (value <= limit) value = value * (unsigned)base + d;
    }
    if (end && s!=digits) *end=(char *)s;
    if (value > limit) return signed_range && negative ? 0u - limit : limit;
    return negative ? 0u - (uint32_t)value : (uint32_t)value;
}

int32_t vita_strtol(const char *text, char **end, int base)
{
    return (int32_t)parse_long(text, end, base, 1);
}

uint32_t vita_stoul(const char *text, char **end, int base)
{
    return parse_long(text, end, base, 0);
}
