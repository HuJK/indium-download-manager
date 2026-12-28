// Whether this machine's hardware does the work of the video devices, and does it right (videocodec.c, without the devices and
// without a guest). build-platform.sh makes one program of it.
//
//   videotest                 makes streams of its own without hardware, has them decoded with and without, and compares every
//                             picture; encodes with hardware, and looks at what came out
//   videotest encode          only the last of that
//   videotest FILE...         decodes .ivf, .h264 and .hevc files (the last two with access unit delimiters) both ways
//
// On Windows and Linux the hardware is tried in another process first, as in the app (videoguard.h); that is this program again.
//   INDIUM_VIDEO_UNTRIED=1   not so
//   INDIUM_VIDEO_KEEP=FILE   remembers there what ended this program; INDIUM_VIDEO_CRASHED=1 says that it was ended the last time
//   INDIUM_VIDEO_FAULT=...   trial-crash, trial-abort, trial-hang: that happens there; a number: at that picture a driver ends this one
//
// It begins with the graphics cards there are. INDIUM_VIDEO_LOG=1 says why something is not used, and 2 also which card and driver
// does it. INDIUM_VIDEO_HARDWARE=NAME  only that one of the ways there are (videohardware.c). Ends with 1 when something was wrong; that
// there is no hardware is not wrong.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <libavutil/log.h>
#include <libavutil/time.h>
#ifdef _WIN32
#define COBJMACROS
#include <locale.h>
#include <initguid.h>
#include <dxgi.h>
// Windows' shells leave a * to the program.
int _dowildcard = -1;
#endif
#include "indiummedia.h"
#include "video.h"

#define WIDTH 1280
#define HEIGHT 720
#define COUNT 90

struct stream { uint32_t coded; uint8_t *bytes; size_t size, room; size_t *ends; int count; };
struct pictures { uint64_t *sums; int count, kept; uint8_t *first, *all; size_t *ends, size, room; double seconds; char by[64], begun[64]; struct picture is; };

static int wrong;

static const char *name_of(uint32_t coded) {
    return coded == PIX_H264 ? "H.264" : coded == PIX_HEVC ? "HEVC" : coded == PIX_VP8 ? "VP8" : coded == PIX_VP9 ? "VP9" : coded == PIX_AV1 ? "AV1" : "MPEG-2";
}

static void add(struct stream *s, const void *data, size_t size) {
    if (s->size + size > s->room) s->bytes = realloc(s->bytes, s->room = (s->size + size) * 2);
    memcpy(s->bytes + s->size, data, size);
    s->size += size;
    s->ends = realloc(s->ends, (size_t)(s->count + 1) * sizeof(size_t));
    s->ends[s->count++] = s->size;
}

static struct layout const layout = {.pixels = PIX_NV12, .stride = WIDTH, .lines = HEIGHT};

// A picture with a ramp that moves and a square that moves the other way.
static void draw(uint8_t *memory, int k) {
    for (int y = 0; y < HEIGHT; y++)
        for (int x = 0; x < WIDTH; x++) {
            bool const square = x > 1000 - k * 8 && x < 1200 - k * 8 && y > 200 && y < 400;
            memory[y * WIDTH + x] = (uint8_t)(square ? 220 - (x + y) % 16 : 30 + (x / 4 + y / 4 + k * 2) % 180);
        }
    uint8_t *colors = memory + WIDTH * HEIGHT;
    for (int y = 0; y < HEIGHT / 2; y++)
        for (int x = 0; x < WIDTH / 2; x++) colors[y * WIDTH + x * 2] = (uint8_t)(90 + (x / 8 + k) % 70), colors[y * WIDTH + x * 2 + 1] = (uint8_t)(100 + (y / 6 + k) % 60);
}

// What one encoder makes of them. NULL: there is none.
static struct stream *encode(uint32_t coded, bool hardware, double *seconds, char by[64]) {
    codec_use_hardware(hardware);
    struct encoder_setup const setup = {.coded = coded, .picture = {.width = WIDTH, .height = HEIGHT, .depth = 8, .colorspace = 3}, .rate = 30, .rate_base = 1, .bitrate = 6000000, .peak = 12000000,
                                        .gop = 30, .profile = -1, .level = -1};
    struct codec *c = codec_open_encoder(&setup);
    if (!c) return NULL;
    struct stream *s = calloc(1, sizeof(*s));
    s->coded = coded;
    uint8_t *memory = malloc(WIDTH * HEIGHT * 3 / 2);
    int64_t spent = 0;
    uint64_t number;
    uint32_t kind;
    int keys = 0;
    for (int k = 0; k <= COUNT; k++) {
        if (k < COUNT) draw(memory, k);
        int64_t const begin = av_gettime_relative();
        if (k == COUNT) codec_finish(c);
        else if (!codec_encode(c, memory, layout, (uint64_t)k, k == 45)) printf("  picture %d was refused\n", k), wrong = 1;
        for (enum codec_next next; (next = codec_next(c, &number, &kind)) != CODEC_ENDED;) {
            if (next == CODEC_WAITS && k < COUNT) break;
            if (next == CODEC_WAITS) {
                av_usleep(500);
                if (av_gettime_relative() - begin > 10000000) { printf("  the end never came\n"), wrong = 1; break; }
                continue;
            }
            if (number != (uint64_t)s->count) printf("  packet %d has number %d\n", s->count, (int)number), wrong = 1;
            if (kind == BUF_KEYFRAME && (number == 0 || number == 30 || number == 45)) keys++;
            size_t size;
            const void *data = codec_packet(c, &size);
            add(s, data, size);
        }
        spent += av_gettime_relative() - begin;
    }
    if (s->count != COUNT || keys < 3) printf("  %d packets of %d, %d of 3 pictures where the stream can begin\n", s->count, COUNT, keys), wrong = 1;
    *seconds = (double)spent / 1e6;
    snprintf(by, 64, "%s", codec_by(c));
    codec_close(c);
    free(memory);
    return s;
}

static uint64_t sum(uint64_t h, const uint8_t *p, size_t size) {
    for (size_t i = 0; i < size; i++) h = (h ^ p[i]) * 1099511628211u;
    return h;
}

static bool decode(const struct stream *s, bool hardware, struct pictures *out, bool keep) {
    codec_use_hardware(hardware);
    *out = (struct pictures){0};
    struct codec *c = codec_open_decoder(s->coded);
    if (!c) return false;
    uint8_t *memory = NULL;
    size_t room = 0;
    int64_t spent = 0;
    uint64_t number;
    uint32_t kind;
    for (int k = 0; k <= s->count; k++) {
        int64_t begin = av_gettime_relative();
        if (k == s->count) codec_finish(c);
        else codec_decode(c, s->bytes + (k ? s->ends[k - 1] : 0), s->ends[k] - (k ? s->ends[k - 1] : 0), (uint64_t)k);
        for (enum codec_next next; (next = codec_next(c, &number, &kind)) != CODEC_ENDED;) {
            if (next == CODEC_WAITS && k < s->count) break;
            if (next == CODEC_WAITS) {
                av_usleep(500);
                if (av_gettime_relative() - begin > 10000000) { printf("  the end never came\n"), wrong = 1; break; }
                continue;
            }
            struct picture const p = out->is = codec_picture(c);
            if (out->count == 0) snprintf(out->begun, sizeof(out->begun), "%s", codec_by(c));
            struct layout const l = {.pixels = p.depth > 8 ? PIX_P010 : PIX_NV12, .stride = p.width * (p.depth > 8 ? 2 : 1), .lines = p.height};
            size_t const luma = (size_t)l.stride * (size_t)l.lines, size = luma + luma / 2 + (size_t)l.stride;
            if (size > room) memory = realloc(memory, room = size);
            codec_copy_picture(c, memory, l);
            spent += av_gettime_relative() - begin;
            out->sums = realloc(out->sums, (size_t)(out->count + 1) * sizeof(uint64_t));
            out->sums[out->count] = sum(14695981039346656037u + (uint64_t)p.width * 65536 + (uint64_t)p.height, memory, luma + luma / 2);
            if (!keep) {
                if (out->size + luma + luma / 2 > out->room) out->all = realloc(out->all, out->room = (out->size + luma + luma / 2) * 2);
                memcpy(out->all + out->size, memory, luma + luma / 2);
                out->size += luma + luma / 2;
                out->ends = realloc(out->ends, (size_t)(out->count + 1) * sizeof(size_t));
                out->ends[out->count] = out->size;
            }
            if (keep && size <= (size_t)WIDTH * HEIGHT * 2 && out->count < COUNT) {
                if (!out->first) out->first = malloc((size_t)COUNT * WIDTH * HEIGHT);
                memcpy(out->first + (size_t)out->kept++ * WIDTH * HEIGHT, memory, (size_t)WIDTH * HEIGHT);
            }
            out->count++;
            begin = av_gettime_relative();
        }
        spent += av_gettime_relative() - begin;
    }
    out->seconds = (double)spent / 1e6;
    snprintf(out->by, sizeof(out->by), "%s", codec_by(c));
    codec_close(c);
    free(memory);
    return true;
}

// How far a picture is from the same one: the largest difference, and at how many points there is one. -1: it has another size.
static int distance(const struct pictures *a, const struct pictures *b, int k, bool deep, int *points) {
    size_t const from = k ? a->ends[k - 1] : 0, other = k ? b->ends[k - 1] : 0, size = a->ends[k] - from;
    if (size != b->ends[k] - other) return -1;
    int largest = 0;
    *points = 0;
    for (size_t i = 0; i < size; i += deep ? 2 : 1) {
        const uint8_t *p = a->all + from + i, *q = b->all + other + i;
        int const d = deep ? abs((p[0] | p[1] << 8) - (q[0] | q[1] << 8)) >> 6 : abs(*p - *q);
        if (d) ++*points;
        if (d > largest) largest = d;
    }
    return largest;
}

static void compare(const struct stream *s, const char *what) {
    struct pictures with, without;
    bool const has = decode(s, true, &with, false), can = decode(s, false, &without, false);
    if (!has || !can) {
        printf("%s: nothing decodes it\n", what);
        return;
    }
    bool const is_hardware = strcmp(with.by, without.by) != 0 || strcmp(with.begun, without.begun) != 0;
    int others = 0, largest = 0, most = 0;
    for (int i = 0; i < with.count && i < without.count; i++) {
        if (with.sums[i] == without.sums[i]) continue;
        int points = 0;
        int const apart = distance(&with, &without, i, with.is.depth > 8, &points);
        others++;
        largest = apart < 0 || largest < 0 ? -1 : apart > largest ? apart : largest;
        if (points > most) most = points;
    }
    bool const same = with.count == without.count && !others;
    // One less or more is nothing to see: MPEG-2 leaves the last bit to the decoder, and the Raspberry Pi 4 makes everything
    // below 16, which is black already, one less.
    bool const is_close = with.count == without.count && (largest == 1 || (largest > 1 && s->coded == PIX_MPEG2));
    if (!same && !is_close) wrong = 1;
    printf("%s, %dx%d, %d bits: decoded by %s, %d pictures at %.0f/s", what, with.is.width, with.is.height, with.is.depth, with.begun, with.count, with.count / with.seconds);
    if (strcmp(with.begun, with.by) != 0) printf(", taken over by %s", with.by);
    if (!is_hardware) printf(" (no hardware)\n");
    else if (same) printf(", the same as without (%.0f/s): ok\n", without.count / without.seconds);
    else if (is_close) printf(", as without (%.0f/s) but for the last bit, in %d of %d, at %d points at most, by %d: ok\n", without.count / without.seconds, others, without.count, most, largest);
    else if (largest < 0) printf(", %d pictures of %d, and not all of the same size: WRONG\n", with.count, without.count);
    else printf(", %d of %d differ from without, by up to %d: WRONG\n", others + abs(with.count - without.count), without.count, largest);
    free(with.sums), free(with.all), free(with.ends);
    free(without.sums), free(without.all), free(without.ends);
}

static void self_test(uint32_t coded, bool decodes) {
    double seconds, plain;
    char by[64], plain_by[64] = "", what[64];
    struct stream *s = decodes ? encode(coded, false, &plain, plain_by) : NULL;
    if (s) {
        snprintf(what, sizeof(what), "%s", name_of(coded));
        compare(s, what);
        free(s->bytes), free(s->ends), free(s);
    }
    s = encode(coded, true, &seconds, by);
    if (!s) return;
    if (strcmp(by, plain_by) == 0 || strncmp(by, "lib", 3) == 0) {
        printf("%s: encoded by %s (no hardware)\n", name_of(coded), by);
    } else {
        // What the decoder without hardware sees of it, against what was drawn.
        struct pictures p;
        decode(s, false, &p, true);
        uint8_t *memory = malloc(WIDTH * HEIGHT * 3 / 2);
        double least = 99;
        for (int k = 0; k < p.kept; k++) {
            double error = 0;
            draw(memory, k);
            for (int i = 0; i < WIDTH * HEIGHT; i += 3) error += pow((double)memory[i] - p.first[(size_t)k * WIDTH * HEIGHT + (size_t)i], 2);
            double const db = error > 0 ? 10 * log10(255.0 * 255.0 * (WIDTH * HEIGHT / 3) / error) : 99;
            if (db < least) least = db;
        }
        bool const fine = p.count == COUNT && p.is.width == WIDTH && p.is.height == HEIGHT && least > 28;
        if (!fine) wrong = 1;
        printf("%s: encoded by %s at %.0f/s, %.1f Mbit/s, %d pictures back as %dx%d, the worst %.1f dB: %s\n", name_of(coded), by, COUNT / seconds, (double)s->size * 8 * 30 / COUNT / 1e6, p.count, p.is.width,
               p.is.height, least, fine ? "ok" : "WRONG");
        free(memory), free(p.sums), free(p.first);
    }
    free(s->bytes), free(s->ends), free(s);
}

static struct stream *load(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long const size = ftell(f);
    rewind(f);
    uint8_t *all = malloc((size_t)size + 1);
    size_t const has = fread(all, 1, (size_t)size, f);
    fclose(f);
    struct stream *s = calloc(1, sizeof(*s));
    if (has > 32 && memcmp(all, "DKIF", 4) == 0) {
        memcpy(&s->coded, all + 8, 4);
        if (s->coded == FOURCC('m', 'p', 'g', '2') || s->coded == FOURCC('M', 'P', 'G', '2')) s->coded = PIX_MPEG2;
        for (size_t at = 32; at + 12 <= has;) {
            uint32_t const length = all[at] | (uint32_t)all[at + 1] << 8 | (uint32_t)all[at + 2] << 16 | (uint32_t)all[at + 3] << 24;
            if (at + 12 + length > has) break;
            add(s, all + at + 12, length);
            at += 12 + length;
        }
    } else {
        const char *end = strrchr(path, '.');
        bool const hevc = end && (strcmp(end, ".hevc") == 0 || strcmp(end, ".h265") == 0);
        s->coded = hevc ? PIX_HEVC : PIX_H264;
        size_t begin = 0;
        for (size_t at = 0; at + 5 <= has; at++) {
            bool const delimits = all[at] == 0 && all[at + 1] == 0 && all[at + 2] == 1 && (hevc ? (all[at + 3] >> 1 & 63) == 35 : (all[at + 3] & 31) == 9);
            size_t const here = delimits && at > 0 && all[at - 1] == 0 ? at - 1 : at;
            if (!delimits || here <= begin) continue;
            add(s, all + begin, here - begin);
            begin = here;
        }
        add(s, all + begin, has - begin);
    }
    free(all);
    return s;
}

// What there is, for whoever reads the rest.
static void say_cards(void) {
#if defined(_WIN32)
    HMODULE const library = LoadLibraryA("dxgi.dll");
    HRESULT (WINAPI *create)(REFIID, void **) = library ? (HRESULT (WINAPI *)(REFIID, void **))(void (*)(void))GetProcAddress(library, "CreateDXGIFactory1") : NULL;
    IDXGIFactory1 *factory;
    if (!create || FAILED(create(&IID_IDXGIFactory1, (void **)&factory))) return;
    IDXGIAdapter1 *card;
    for (UINT i = 0; IDXGIFactory1_EnumAdapters1(factory, i, &card) == S_OK; i++) {
        DXGI_ADAPTER_DESC1 is;
        LARGE_INTEGER driver = {0};
        if (SUCCEEDED(IDXGIAdapter1_GetDesc1(card, &is))) {
            IDXGIAdapter1_CheckInterfaceSupport(card, &IID_IDXGIDevice, &driver);
            printf("card %u: %ls (%04x:%04x), driver %u.%u.%u.%u%s\n", i, is.Description, is.VendorId, is.DeviceId, HIWORD(driver.HighPart), LOWORD(driver.HighPart), HIWORD(driver.LowPart),
                   LOWORD(driver.LowPart), is.Flags & DXGI_ADAPTER_FLAG_SOFTWARE ? ", software" : "");
        }
        IDXGIAdapter1_Release(card);
    }
    IDXGIFactory1_Release(factory);
#elif defined(__linux__) && !defined(__ANDROID__)
    for (int i = 128; i < 136; i++) {
        char path[64], line[128], driver[64] = "?", id[64] = "?";
        snprintf(path, sizeof(path), "/sys/class/drm/renderD%d/device/uevent", i);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        while (fgets(line, sizeof(line), f)) sscanf(line, "DRIVER=%63s", driver), sscanf(line, "PCI_ID=%63s", id);
        fclose(f);
        snprintf(path, sizeof(path), "/dev/dri/renderD%d", i);
        f = fopen(path, "r+");
        printf("card %s: %s, driver %s%s\n", path, id, driver, f ? "" : ", which this user may not open");
        if (f) fclose(f);
    }
    char line[256];
    FILE *f = fopen("/proc/driver/nvidia/version", "r");
    if (f && fgets(line, sizeof(line), f)) printf("%s", line);
    if (f) fclose(f);
    // Cameras are among them, too.
    for (int i = 0; i < 64; i++) {
        char path[64];
        snprintf(path, sizeof(path), "/sys/class/video4linux/video%d/name", i);
        if (!(f = fopen(path, "r"))) continue;
        bool const has = fgets(line, sizeof(line), f) != NULL;
        fclose(f);
        line[strcspn(line, "\n")] = 0;
        snprintf(path, sizeof(path), "/dev/video%d", i);
        f = fopen(path, "r+");
        printf("card %s: %s%s\n", path, has ? line : "?", f ? "" : ", which this user may not open");
        if (f) fclose(f);
    }
#endif
}

int main(int count, char **names) {
    setvbuf(stdout, NULL, _IONBF, 0);
#ifdef _WIN32
    setlocale(LC_CTYPE, ".UTF-8");  // Intel's encoder has a (R) in its name, and FFmpeg says it with %ls
#endif
    const char *log = getenv("INDIUM_VIDEO_LOG");
    if (log && atoi(log) > 1) av_log_set_level(AV_LOG_VERBOSE);
#if defined(_WIN32) || (defined(__linux__) && !defined(__ANDROID__))
    if (count == 3 && strcmp(names[1], "--try-video") == 0) indium_media_video_trial(names[2]);
    indium_media_video_guard(getenv("INDIUM_VIDEO_KEEP"), "videotest", getenv("INDIUM_VIDEO_UNTRIED") ? NULL : "--try-video", getenv("INDIUM_VIDEO_CRASHED") != NULL);
#endif
    say_cards();
    bool const only_encodes = count == 2 && strcmp(names[1], "encode") == 0;
    for (int i = 1; i < count && !only_encodes; i++) {
        struct stream *s = load(names[i]);
        const char *slash = strrchr(names[i], '/');
        if (!s) printf("%s cannot be read\n", names[i]), wrong = 1;
        else compare(s, slash ? slash + 1 : names[i]), free(s->bytes), free(s->ends), free(s);
    }
    static const uint32_t all[] = {PIX_H264, PIX_HEVC, PIX_VP8, PIX_VP9};
    for (int i = 0; (count == 1 || only_encodes) && i < 4; i++) self_test(all[i], !only_encodes);
    printf(wrong ? "something is WRONG\n" : "fine\n");
    return wrong;
}
