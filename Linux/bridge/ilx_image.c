// Makes EROFS images out of archives (../include/indium_linux.h, ilx_make_image): the read-only layers under a container's
// root. Only the host's side: nothing here needs the kernel to run.
//
// An image is written in one pass over the archive: the first block is left for the superblock, the content of files follows
// as it comes, then folders, and last the inodes, each with what fits behind it (small files, links, small folders). Content
// that is not behind its inode begins at a block, so that it can be mapped from the image.

#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#include "fs/erofs.h"
#include "kernel/errno.h"
#include "../include/indium_linux.h"

#define BLOCK 4096
#define INODE 64
// The most that is kept behind an inode, and of that in memory for the whole image.
#define INLINE_MAX 2048
#define INLINE_TOTAL (32 << 20)
#define PATH_LIMIT 4096

struct item {
    uint32_t mode, uid, gid, nlink;
    int64_t mtime;
    uint64_t size, block;       // 0: behind the inode
    char *content;
    struct entry *entries;      // of a folder, in the order of their names
    size_t count, room;
    uint64_t nid;
    struct item *next;          // all of them
};

struct entry {
    char *name;
    struct item *item;
};

struct image {
    int fd;
    uint64_t end;               // where the next content goes
    struct item *root, *items;
    size_t in_memory;
    char *error;
    size_t error_size;
    uint8_t *chunk;             // CHUNK bytes
};
#define CHUNK (1 << 18)

static void put16(uint8_t *p, unsigned v) { p[0] = (uint8_t) v; p[1] = (uint8_t) (v >> 8); }
static void put32(uint8_t *p, uint32_t v) { put16(p, v & 0xffff); put16(p + 2, v >> 16); }
static void put64(uint8_t *p, uint64_t v) { put32(p, (uint32_t) v); put32(p + 4, (uint32_t) (v >> 32)); }
static uint32_t get32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t) p[3] << 24; }
static uint16_t get16(const uint8_t *p) { return (uint16_t) (p[0] | p[1] << 8); }

#define SAY(image, ...) snprintf((image)->error, (image)->error_size, __VA_ARGS__)

// ==== The tree ====

static struct item *item_new(struct image *image, uint32_t mode) {
    struct item *item = calloc(1, sizeof(struct item));
    if (item == NULL)
        return NULL;
    item->mode = mode;
    item->nlink = 1;
    item->next = image->items;
    image->items = item;
    return item;
}

// Where a name is in a folder, or belongs.
static bool find(const struct item *folder, const char *name, size_t length, size_t *at) {
    size_t from = 0, to = folder->count;
    while (from < to) {
        size_t middle = from + (to - from) / 2;
        const char *other = folder->entries[middle].name;
        int order = strncmp(other, name, length);
        if (order == 0 && other[length] != '\0')
            order = 1;
        if (order == 0) {
            *at = middle;
            return true;
        }
        if (order < 0)
            from = middle + 1;
        else
            to = middle;
    }
    *at = from;
    return false;
}

static int insert(struct item *folder, size_t at, const char *name, size_t length, struct item *item) {
    if (folder->count == folder->room) {
        size_t room = folder->room ? folder->room * 2 : 8;
        struct entry *more = realloc(folder->entries, room * sizeof(*more));
        if (more == NULL)
            return _ENOMEM;
        folder->entries = more;
        folder->room = room;
    }
    char *copy = strndup(name, length);
    if (copy == NULL)
        return _ENOMEM;
    memmove(&folder->entries[at + 1], &folder->entries[at], (folder->count - at) * sizeof(struct entry));
    folder->entries[at] = (struct entry) {.name = copy, .item = item};
    folder->count++;
    return 0;
}

// The next part of a path, "." and doubled slashes left out; NULL at its end.
static const char *part(const char **path, size_t *length) {
    for (;;) {
        while (**path == '/')
            (*path)++;
        if (**path == '\0')
            return NULL;
        const char *start = *path;
        while (**path != '/' && **path != '\0')
            (*path)++;
        *length = (size_t) (*path - start);
        if (*length != 1 || *start != '.')
            return start;
    }
}

// The folder a path is in, made when it is missing, and the path's last name (length 0: the root itself). 1: the entry is to be
// left out, and *image says why.
static int place(struct image *image, const char *path, bool makes, struct item **folder, const char **name, size_t *length) {
    const char *all = path;
    *folder = image->root;
    *length = 0;
    size_t n;
    for (const char *look = path, *p = part(&look, &n); p != NULL; p = part(&look, &n)) {
        if ((n == 2 && p[0] == '.' && p[1] == '.') || n > 255) {
            SAY(image, "skipped %s: %s", all, n > 255 ? "its name is too long" : "outside the folder");
            return 1;
        }
    }
    for (const char *p = part(&path, &n); p != NULL; ) {
        size_t after_length;
        const char *after = part(&path, &after_length);
        if (after == NULL) {
            *name = p;
            *length = n;
            return 0;
        }
        size_t at;
        if (!find(*folder, p, n, &at)) {
            if (!makes)
                return 1;
            struct item *item = item_new(image, S_IFDIR | 0755);
            if (item == NULL || insert(*folder, at, p, n, item) < 0)
                return _ENOMEM;
        }
        *folder = (*folder)->entries[at].item;
        if (!S_ISDIR((*folder)->mode)) {
            SAY(image, "skipped %s: %s", all, S_ISLNK((*folder)->mode) ? "inside a symbolic link" : "inside a file");
            return 1;
        }
        p = after;
        n = after_length;
    }
    return 0;
}

// Puts an item under a path. What was there goes, but a folder stays one.
static int put(struct image *image, const char *path, struct item *item) {
    struct item *folder;
    const char *name;
    size_t length, at;
    int err = place(image, path, true, &folder, &name, &length);
    if (err != 0)
        return err < 0 ? err : 0;
    struct item *old = length == 0 ? image->root : find(folder, name, length, &at) ? folder->entries[at].item : NULL;
    if (old != NULL && S_ISDIR(old->mode)) {
        if (!S_ISDIR(item->mode)) {
            SAY(image, "skipped %s: a folder has its name", path);
            return 0;
        }
        old->mode = item->mode;
        old->uid = item->uid;
        old->gid = item->gid;
        old->mtime = item->mtime;
        return 0;
    }
    if (old == NULL)
        return insert(folder, at, name, length, item);
    old->nlink--;
    folder->entries[at].item = item;
    return 0;
}

// ==== Content ====

static int write_at(struct image *image, const void *data, size_t size, uint64_t at) {
    for (size_t done = 0; done < size; ) {
        ssize_t n = pwrite(image->fd, (const char *) data + done, size - done, (off_t) (at + done));
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return n < 0 ? errno_map() : _EIO;
        done += (size_t) n;
    }
    return 0;
}

// Reads the next bytes of a file in the archive; false when they are not there.
typedef bool (*next_fn)(void *from, void *buf, size_t size);

static int take(struct image *image, struct item *item, uint64_t size, next_fn next, void *from) {
    item->size = size;
    if (size == 0)
        return 0;
    if (size <= INLINE_MAX && image->in_memory + size <= INLINE_TOTAL) {
        if ((item->content = malloc(size)) == NULL)
            return _ENOMEM;
        image->in_memory += size;
        return next(from, item->content, size) ? 0 : _EIO;
    }
    item->block = image->end / BLOCK;
    for (uint64_t done = 0; done < size; ) {
        size_t n = size - done < CHUNK ? (size_t) (size - done) : CHUNK;
        if (!next(from, image->chunk, n))
            return _EIO;
        int err = write_at(image, image->chunk, n, image->end + done);
        if (err < 0)
            return err;
        done += n;
    }
    image->end = (image->end + size + BLOCK - 1) / BLOCK * BLOCK;
    return 0;
}

static bool next_text(void *from, void *buf, size_t size) {
    const char **text = from;
    memcpy(buf, *text, size);
    *text += size;
    return true;
}

// ==== Tar ====

struct tar {
    gzFile file;
};

static gzFile open_archive(const char *path) {
#if defined(_WIN32)
    wchar_t *wide = px_wide_path(path);
    gzFile file = wide != NULL ? gzopen_w(wide, "rb") : NULL;
    free(wide);
    return file;
#else
    return gzopen(path, "rb");
#endif
}

static bool tar_read(void *from, void *buf, size_t size) {
    struct tar *tar = from;
    for (char *p = buf; size > 0; ) {
        int n = gzread(tar->file, p, size > (1 << 30) ? (1 << 30) : (unsigned) size);
        if (n <= 0)
            return false;
        p += n;
        size -= (size_t) n;
    }
    return true;
}

static bool tar_skip(struct tar *tar, uint64_t size) {
    char buf[8192];
    for (; size > 0; size -= size < sizeof(buf) ? size : sizeof(buf)) {
        if (!tar_read(tar, buf, size < sizeof(buf) ? (size_t) size : sizeof(buf)))
            return false;
    }
    return true;
}

static uint64_t tar_padding(uint64_t size) { return (512 - size % 512) % 512; }

static uint64_t tar_number(const uint8_t *field, size_t size) {
    uint64_t value = 0;
    if (field[0] & 0x80) { // base 256, for what octal has no room for
        value = field[0] & 0x7f;
        for (size_t i = 1; i < size; i++)
            value = value << 8 | field[i];
        return value;
    }
    size_t i = 0;
    while (i < size && (field[i] == ' ' || field[i] == '\0'))
        i++;
    for (; i < size && field[i] >= '0' && field[i] <= '7'; i++)
        value = value * 8 + (field[i] - '0');
    return value;
}

// What the headers in front of an entry say about it.
struct tar_extra {
    char *path, *link;
    bool has_size, has_mtime, has_uid, has_gid;
    uint64_t size;
    int64_t mtime;
    uint32_t uid, gid;
};

static void tar_forget(struct tar_extra *extra) {
    free(extra->path);
    free(extra->link);
    *extra = (struct tar_extra) {0};
}

static void tar_pax(const char *p, size_t size, struct tar_extra *extra) {
    const char *end = p + size;
    while (p < end) {
        char *after;
        unsigned long length = strtoul(p, &after, 10);
        if (length == 0 || after >= end || *after != ' ' || length > (unsigned long) (end - p))
            break;
        const char *key = after + 1, *stop = p + length - 1; // without the newline
        const char *equals = key < stop ? memchr(key, '=', (size_t) (stop - key)) : NULL;
        if (equals != NULL) {
            size_t n = (size_t) (equals - key);
            const char *value = equals + 1;
#define KEY(text) (n == strlen(text) && memcmp(key, text, n) == 0)
            if (KEY("path")) {
                free(extra->path);
                extra->path = strndup(value, (size_t) (stop - value));
            } else if (KEY("linkpath")) {
                free(extra->link);
                extra->link = strndup(value, (size_t) (stop - value));
            } else if (KEY("size")) {
                extra->has_size = true;
                extra->size = strtoull(value, NULL, 10);
            } else if (KEY("mtime")) {
                extra->has_mtime = true;
                extra->mtime = strtoll(value, NULL, 10);
            } else if (KEY("uid")) {
                extra->has_uid = true;
                extra->uid = (uint32_t) strtoul(value, NULL, 10);
            } else if (KEY("gid")) {
                extra->has_gid = true;
                extra->gid = (uint32_t) strtoul(value, NULL, 10);
            }
#undef KEY
        }
        p += length;
    }
}

static int tar_entry(struct image *image, struct tar *tar, const uint8_t *header, char type, uint64_t size, const char *path, const char *link,
                     const struct tar_extra *extra) {
    if (type == '1') {
        struct item *folder;
        const char *name;
        size_t length, at;
        // A second name of a file that came before.
        if (place(image, link, false, &folder, &name, &length) == 0 && length > 0 && find(folder, name, length, &at) &&
                !S_ISDIR(folder->entries[at].item->mode)) {
            struct item *item = folder->entries[at].item;
            item->nlink++;
            return put(image, path, item);
        }
        SAY(image, "skipped %s: a link to nothing", path);
        return 0;
    }
    uint32_t kind = type == '5' ? S_IFDIR : type == '2' ? S_IFLNK : type == '0' || type == '\0' || type == '7' ? S_IFREG : 0;
    if (kind == 0) // devices and pipes: not in a container's image
        return tar_skip(tar, size + tar_padding(size)) ? 0 : _EIO;
    struct item *item = item_new(image, kind | (type == '2' ? 0777 : (uint32_t) tar_number(header + 100, 8) & 07777));
    if (item == NULL)
        return _ENOMEM;
    item->uid = extra->has_uid ? extra->uid : (uint32_t) tar_number(header + 108, 8);
    item->gid = extra->has_gid ? extra->gid : (uint32_t) tar_number(header + 116, 8);
    item->mtime = extra->has_mtime ? extra->mtime : (int64_t) tar_number(header + 136, 12);
    int err = 0;
    if (kind == S_IFLNK) {
        const char *text = link;
        err = take(image, item, strlen(link), next_text, &text);
    } else if (kind == S_IFREG) {
        err = take(image, item, size, tar_read, tar);
        size = tar_padding(size);
    }
    if (err == 0 && kind != S_IFLNK && !tar_skip(tar, kind == S_IFREG ? size : size + tar_padding(size)))
        err = _EIO;
    return err == 0 ? put(image, path, item) : err;
}

static int read_tar(struct image *image, const char *archive) {
    struct tar tar = {.file = open_archive(archive)};
    if (tar.file == NULL)
        return errno ? errno_map() : _ENOMEM;
    gzbuffer(tar.file, 1 << 17);
    struct tar_extra extra = {0};
    int err = 0;
    while (err == 0) {
        uint8_t header[513] = {0};
        if (!tar_read(&tar, header, 512)) {
            SAY(image, "the archive ends early");
            err = _EIO;
            break;
        }
        unsigned sum = 0, any = 0;
        for (int i = 0; i < 512; i++) {
            any |= header[i];
            sum += i >= 148 && i < 156 ? ' ' : header[i];
        }
        if (any == 0)
            break;
        if (sum != tar_number(header + 148, 8)) {
            SAY(image, "not a tar archive");
            err = _EINVAL;
            break;
        }
        char type = (char) header[156];
        uint64_t size = tar_number(header + 124, 12);
        if (type == 'L' || type == 'K' || type == 'x' || type == 'g') {
            char *text = size <= 1 << 20 ? calloc(1, size + 1) : NULL;
            if (text == NULL || !tar_read(&tar, text, size) || !tar_skip(&tar, tar_padding(size))) {
                SAY(image, "bad extended header");
                free(text);
                err = _EIO;
                break;
            }
            if (type == 'x') {
                tar_pax(text, size, &extra);
            } else if (type != 'g') {
                char **to = type == 'L' ? &extra.path : &extra.link;
                free(*to);
                *to = text;
                text = NULL;
            }
            free(text);
            continue;
        }
        if (extra.has_size)
            size = extra.size;
        char path[PATH_LIMIT], link[101];
        snprintf(link, sizeof(link), "%.100s", (char *) header + 157);
        bool has_prefix = memcmp(header + 257, "ustar", 5) == 0 && header[345] != '\0';
        snprintf(path, sizeof(path), "%.155s%s%.100s", has_prefix ? (char *) header + 345 : "", has_prefix ? "/" : "", (char *) header);
        err = tar_entry(image, &tar, header, type, size, extra.path != NULL ? extra.path : path, extra.link != NULL ? extra.link : link, &extra);
        if (err < 0 && image->error[0] == '\0')
            SAY(image, "%s: error %d", path, err);
        tar_forget(&extra);
    }
    tar_forget(&extra);
    gzclose(tar.file);
    return err;
}

// ==== Zip ====

struct stored { const uint8_t *at; };

static bool next_stored(void *from, void *buf, size_t size) {
    struct stored *stored = from;
    memcpy(buf, stored->at, size);
    stored->at += size;
    return true;
}

static bool next_inflated(void *from, void *buf, size_t size) {
    z_stream *z = from;
    z->next_out = buf;
    z->avail_out = (uInt) size;
    while (z->avail_out > 0) {
        int result = inflate(z, Z_NO_FLUSH);
        if (result != Z_OK && !(result == Z_STREAM_END && z->avail_out == 0))
            return false;
    }
    return true;
}

// Stored or deflated entries; no zip64.
static int read_zip(struct image *image, const uint8_t *zip, size_t size) {
    size_t end = size;
    for (size_t i = size - 22; i + 22 + 65535 >= size; i--) {
        if (get32(zip + i) == 0x06054b50) {
            end = i;
            break;
        }
        if (i == 0)
            break;
    }
    if (end == size) {
        SAY(image, "not a zip archive");
        return _EINVAL;
    }
    unsigned count = get16(zip + end + 10);
    uint64_t at = get32(zip + end + 16);
    int err = 0;
    for (unsigned i = 0; err == 0 && i < count; i++) {
        const uint8_t *h = zip + at;
        if (at + 46 > size || get32(h) != 0x02014b50 || at + 46 + get16(h + 28) > size || get16(h + 28) >= PATH_LIMIT) {
            SAY(image, "bad zip directory");
            return _EINVAL;
        }
        unsigned length = get16(h + 28), method = get16(h + 10);
        uint32_t packed = get32(h + 20), whole = get32(h + 24), mode = get16(h + 4) >> 8 == 3 ? get32(h + 38) >> 16 : 0;
        uint64_t local = get32(h + 42);
        char name[PATH_LIMIT];
        memcpy(name, h + 46, length);
        name[length] = '\0';
        at += 46 + length + get16(h + 30) + get16(h + 32);
        uint64_t data = local + 30 <= size && get32(zip + local) == 0x04034b50 ? local + 30 + get16(zip + local + 26) + get16(zip + local + 28) : size + 1;
        if (packed == UINT32_MAX || whole == UINT32_MAX || data > size || packed > size - data || (method != 0 && method != 8) || (method == 0 && packed != whole)) {
            SAY(image, "%s: zip64, or something else this cannot read", name);
            return _EINVAL;
        }
        bool is_folder = S_ISDIR(mode) || (length > 0 && name[length - 1] == '/');
        if ((mode & S_IFMT) == 0 || is_folder)
            mode = is_folder ? S_IFDIR | (mode & 07777 ? mode & 07777 : 0755) : S_IFREG | (mode & 07777 ? mode & 07777 : 0644);
        if (!S_ISDIR(mode) && !S_ISREG(mode) && !S_ISLNK(mode))
            continue;
        struct item *item = item_new(image, S_ISLNK(mode) ? S_IFLNK | 0777 : mode);
        if (item == NULL)
            return _ENOMEM;
        unsigned date = get16(h + 14), hour = get16(h + 12);
        struct tm time = {.tm_year = (int) (date >> 9) + 80, .tm_mon = (int) (date >> 5 & 15) - 1, .tm_mday = (int) (date & 31),
                          .tm_hour = (int) (hour >> 11), .tm_min = (int) (hour >> 5 & 63), .tm_sec = (int) (hour & 31) * 2};
        item->mtime = timegm(&time);
        if (!is_folder && method == 0) {
            struct stored stored = {zip + data};
            err = take(image, item, whole, next_stored, &stored);
        } else if (!is_folder) {
            z_stream z = {.next_in = (Bytef *) zip + data, .avail_in = packed};
            if (inflateInit2(&z, -MAX_WBITS) != Z_OK)
                return _ENOMEM;
            err = take(image, item, whole, next_inflated, &z);
            inflateEnd(&z);
        }
        if (err == 0)
            err = put(image, name, item);
        if (err < 0)
            SAY(image, "%s: error %d", name, err);
    }
    return err;
}

// ==== Writing it out ====

static unsigned kind_of(uint32_t mode) { return S_ISREG(mode) ? 1 : S_ISDIR(mode) ? 2 : 7; }

// A folder's names with "." and "..", which belong where their order puts them.
struct walk {
    const struct item *folder, *parent;
    size_t at;
    int dots;   // how many of the two went by
};

static bool walk_next(struct walk *walk, const char **name, const struct item **item) {
    const char *dots = walk->dots == 0 ? "." : "..";
    bool more = walk->at < walk->folder->count;
    if (walk->dots < 2 && (!more || strcmp(dots, walk->folder->entries[walk->at].name) < 0)) {
        *name = dots;
        *item = walk->dots++ == 0 ? walk->folder : walk->parent;
        return true;
    }
    if (!more)
        return false;
    *name = walk->folder->entries[walk->at].name;
    *item = walk->folder->entries[walk->at++].item;
    return true;
}

// Lays a folder out in blocks: its size, and with `out` (zeroed) its bytes.
static uint64_t lay_out(const struct item *folder, const struct item *parent, uint8_t *out) {
    struct walk walk = {.folder = folder, .parent = parent}, start = walk;
    uint64_t block = 0;
    const char *name;
    const struct item *item;
    for (;;) {
        // How many fit into this one?
        size_t used = 0, count = 0;
        struct walk after = start;
        for (struct walk look = start; walk_next(&look, &name, &item); after = look) {
            size_t need = 12 + strlen(name);
            if (used + need > BLOCK)
                break;
            used += need;
            count++;
        }
        if (out != NULL) {
            uint8_t *base = out + block * BLOCK;
            size_t text = count * 12;
            walk = start;
            for (size_t i = 0; i < count; i++) {
                walk_next(&walk, &name, &item);
                put64(base + i * 12, item->nid);
                put16(base + i * 12 + 8, (unsigned) text);
                base[i * 12 + 10] = (uint8_t) kind_of(item->mode);
                memcpy(base + text, name, strlen(name));
                text += strlen(name);
            }
        }
        start = after;
        if (!walk_next(&after, &name, &item))
            return block * BLOCK + used;
        block++;
    }
}

// Gives every inode its place, folders first theirs, then what is in them. `at` is counted from where the inodes begin.
static void number(struct image *image, struct item *item, const struct item *parent, uint64_t *at) {
    if (item->nid != 0)
        return;
    if (S_ISDIR(item->mode)) {
        item->size = lay_out(item, parent, NULL);
        if (item->size > INLINE_MAX) {
            item->block = image->end / BLOCK;
            image->end += (item->size + BLOCK - 1) / BLOCK * BLOCK;
        }
    }
    size_t need = INODE + (item->block == 0 ? item->size : 0);
    if (*at % BLOCK + need > BLOCK)
        *at = (*at + BLOCK - 1) / BLOCK * BLOCK;
    item->nid = *at / 32;
    *at += (need + 31) / 32 * 32;
    for (size_t i = 0; i < item->count; i++)
        number(image, item->entries[i].item, item, at);
}

static int write_inodes(struct image *image, const struct item *item, const struct item *parent, uint8_t *inodes, uint64_t *count) {
    uint8_t *p = inodes + item->nid * 32;
    if (get16(p + 4) != 0) // by another name
        return 0;
    (*count)++;
    uint32_t links = item->nlink;
    bool is_folder = S_ISDIR(item->mode);
    if (is_folder) {
        links = 2;
        for (size_t i = 0; i < item->count; i++)
            links += S_ISDIR(item->entries[i].item->mode);
    }
    bool behind = item->block == 0 && item->size > 0;
    put16(p, 1 | (behind ? 2 << 1 : 0));
    put16(p + 4, item->mode);
    put64(p + 8, item->size);
    put32(p + 16, (uint32_t) item->block);
    put32(p + 20, (uint32_t) *count);
    put32(p + 24, item->uid);
    put32(p + 28, item->gid);
    put64(p + 32, (uint64_t) item->mtime);
    put32(p + 44, links);
    if (is_folder && behind) {
        lay_out(item, parent, p + INODE);
    } else if (is_folder) {
        size_t size = (item->size + BLOCK - 1) / BLOCK * BLOCK;
        uint8_t *blocks = calloc(1, size);
        if (blocks == NULL)
            return _ENOMEM;
        lay_out(item, parent, blocks);
        int err = write_at(image, blocks, size, item->block * BLOCK);
        free(blocks);
        if (err < 0)
            return err;
    } else if (behind) {
        memcpy(p + INODE, item->content, item->size);
    }
    for (size_t i = 0; i < item->count; i++) {
        int err = write_inodes(image, item->entries[i].item, item, inodes, count);
        if (err < 0)
            return err;
    }
    return 0;
}

static int finish(struct image *image) {
    // Nid 0 stands for nothing.
    uint64_t size = INODE, count = 0;
    number(image, image->root, image->root, &size);
    size = (size + BLOCK - 1) / BLOCK * BLOCK;
    uint64_t start = image->end;
    if ((start + size) / BLOCK > UINT32_MAX)
        return _EFBIG;
    uint8_t *inodes = calloc(1, size);
    if (inodes == NULL)
        return _ENOMEM;
    int err = write_inodes(image, image->root, image->root, inodes, &count);
    if (err == 0)
        err = write_at(image, inodes, size, start);
    free(inodes);
    if (err < 0)
        return err;
    uint8_t first[BLOCK] = {0}, *super = first + 1024;
    put32(super, 0xe0f5e1e2);
    super[12] = 12; // the block's size, as a power of two
    put16(super + 14, (unsigned) image->root->nid);
    put64(super + 16, count);
    put32(super + 36, (uint32_t) ((start + size) / BLOCK));
    put32(super + 40, (uint32_t) (start / BLOCK));
    return write_at(image, first, sizeof(first), 0);
}

static void forget(struct image *image) {
    while (image->items != NULL) {
        struct item *item = image->items;
        image->items = item->next;
        for (size_t i = 0; i < item->count; i++)
            free(item->entries[i].name);
        free(item->entries);
        free(item->content);
        free(item);
    }
    free(image->chunk);
}

int ilx_make_image(const char *archive, const char *path, char *error, size_t error_size) {
    char unused[2];
    if (error == NULL || error_size == 0) {
        error = unused;
        error_size = sizeof(unused);
    }
    error[0] = '\0';
    int source = open(archive, O_RDONLY | O_CLOEXEC);
    struct stat st;
    if (source < 0 || fstat(source, &st) < 0) {
        int err = errno_map();
        if (source >= 0)
            close(source);
        return err;
    }
    struct image image = {.fd = open(path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0600), .end = BLOCK, .error = error, .error_size = error_size};
    int err = 0;
    if (image.fd < 0)
        err = errno_map();
    else if ((image.chunk = malloc(CHUNK)) == NULL || (image.root = item_new(&image, S_IFDIR | 0755)) == NULL)
        err = _ENOMEM;
    const uint8_t *zip = err == 0 && st.st_size >= 22 ? mmap(NULL, (size_t) st.st_size, PROT_READ, MAP_PRIVATE, source, 0) : MAP_FAILED;
    // A zip begins with an entry's header.
    if (err == 0)
        err = zip != MAP_FAILED && get32(zip) == 0x04034b50 ? read_zip(&image, zip, (size_t) st.st_size) : read_tar(&image, archive);
    if (zip != MAP_FAILED)
        munmap((void *) zip, (size_t) st.st_size);
    close(source);
    if (err == 0)
        err = finish(&image);
    if (image.fd >= 0 && close(image.fd) < 0 && err == 0)
        err = errno_map();
    forget(&image);
    if (err < 0)
        unlink(path);
    return err;
}

// ==== Two layers ====

struct pair {
    const struct erofs *upper, *lower;
    uint64_t under;         // the folder below, 0 for none
    char path[PATH_LIMIT];
    size_t length;
    char *error;
    size_t error_size;
    int result;
};

static bool compare(void *context, const struct erofs_entry *entry) {
    struct pair *pair = context;
    struct erofs_node node, other;
    if (erofs_stat(pair->upper, entry->nid, &node) < 0 || !S_ISDIR(node.mode))
        return true;
    uint64_t below = erofs_lookup(pair->lower, pair->under, entry->name, entry->length);
    if (below == 0 || erofs_stat(pair->lower, below, &other) < 0 || pair->length + entry->length + 2 > sizeof(pair->path))
        return true;
    size_t length = pair->length;
    pair->length += (size_t) snprintf(pair->path + length, sizeof(pair->path) - length, "/%.*s", (int) entry->length, entry->name);
    if (S_ISLNK(other.mode)) {
        char target[256] = {0};
        erofs_read(pair->lower, &other, target, sizeof(target) - 1, 0);
        snprintf(pair->error, pair->error_size, "%s is a folder, but in the image a link to %s", pair->path, target);
        pair->result = _EEXIST;
        return false;
    }
    if (S_ISDIR(other.mode)) {
        uint64_t under = pair->under;
        pair->under = below;
        erofs_list(pair->upper, entry->nid, compare, pair);
        pair->under = under;
    }
    pair->length = length;
    pair->path[length] = '\0';
    return pair->result == 0;
}

int ilx_check_layers(const char *upper, const char *lower, char *error, size_t error_size) {
    struct erofs a, b;
    int err = erofs_open(&a, upper);
    if (err < 0)
        return err;
    if ((err = erofs_open(&b, lower)) == 0) {
        struct pair pair = {.upper = &a, .lower = &b, .under = b.root, .error = error, .error_size = error_size};
        erofs_list(&a, a.root, compare, &pair);
        err = pair.result;
        erofs_close(&b);
    }
    erofs_close(&a);
    return err;
}
