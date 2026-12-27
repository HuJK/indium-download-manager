// The same steps in any folder, and what each call answers: run in a plain folder of the app's and in one the user picked, and
// compared (FileTests.swift). Only in builds for tests.
#ifdef INDIUM_TESTS
#undef _FORTIFY_SOURCE
#define _GNU_SOURCE
#include "CIndiumAndroid.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <unistd.h>

static char out[60000]; static int n;
#define SAY(...) (n += snprintf(out + n, sizeof out - n, __VA_ARGS__))
#define R(what, call) ({ errno = 0; long r_ = (long) (call); if (r_ == -1) SAY("%s: %s\n", what, strerror(errno)); else SAY("%s: ok\n", what); r_; })
#define P(name) ({ static __thread char p_[8][600]; static __thread int k_; k_ = (k_ + 1) % 8; snprintf(p_[k_], 600, "%s/%s", dir, name); p_[k_]; })
static void put(const char *p, const char *text) { int f = open(p, O_CREAT | O_TRUNC | O_WRONLY, 0644); if (f >= 0) { write(f, text, strlen(text)); close(f); } }
static const char *get(const char *p) { static char b[200]; int f = open(p, O_RDONLY); if (f < 0) return strerror(errno); ssize_t k = read(f, b, 199); close(f); b[k < 0 ? 0 : k] = 0; return b; }
static int by_name(const void *a, const void *b) { return strcmp(*(char **) a, *(char **) b); }
static void list(const char *what, DIR *d) {
    char *all[300]; int k = 0; if (!d) { SAY("%s: %s\n", what, strerror(errno)); return; }
    for (struct dirent *e; (e = readdir(d));) { char t[300]; snprintf(t, 300, "%s%s%s", e->d_name, e->d_type == DT_DIR ? "/" : e->d_type == DT_REG ? "" : "?", e->d_ino ? "" : "!"); all[k++] = strdup(t); }
    qsort(all, k, sizeof *all, by_name); SAY("%s:", what); for (int i = 0; i < k; i++) { SAY(" %s", all[i]); free(all[i]); } SAY("\n");
}
static const char *place; static int won, lost;
static void *race(void *x) { const char *dir = place; for (int i = 0; i < 20; i++) { char a[60]; snprintf(a, 60, "race%d", i); int f = open(P(a), O_CREAT | O_EXCL | O_RDWR, 0600); if (f >= 0) { __sync_fetch_and_add(&won, 1); close(f); } else if (errno == EEXIST) __sync_fetch_and_add(&lost, 1); } return 0; }
static int troubles;
static void *busy(void *x) { const char *dir = place; long t = (long) x;
    for (int i = 0; i < 12; i++) { char a[60], b[60]; snprintf(a, 60, "busy%ld-%d", t, i); snprintf(b, 60, "done%ld-%d", t, i); char s[60]; int k = snprintf(s, 60, "%ld %d", t, i);
        int f = open(P(a), O_CREAT | O_RDWR, 0600); if (f < 0 || write(f, s, k) != k) __sync_fetch_and_add(&troubles, 1); if (f >= 0) close(f);
        if (rename(P(a), P(b))) __sync_fetch_and_add(&troubles, 1); char c[60] = ""; f = open(P(b), O_RDONLY); if (f < 0 || read(f, c, 59) != k || strcmp(c, s)) __sync_fetch_and_add(&troubles, 1); if (f >= 0) close(f);
        if (unlink(P(b))) __sync_fetch_and_add(&troubles, 1); } return 0; }

// One line for each step. Not on two threads at once.
const char *indium_files_test(const char *dir) {
    struct stat st, s2;
    char b[600];
    n = 0;
    int f, d;
    R("open missing", open(P("a.txt"), O_RDONLY));
    f = R("create", open(P("a.txt"), O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0644)) ;
    SAY("cloexec %d\n", fcntl(f, F_GETFD));
    R("write", write(f, "hello", 5));
    R("lseek", lseek(f, 0, SEEK_SET));
    R("fstat", fstat(f, &st));
    R("stat", stat(P("a.txt"), &s2));
    SAY("same file %d, size %d, regular %d\n", st.st_ino == s2.st_ino && st.st_dev == s2.st_dev, (int) s2.st_size, S_ISREG(s2.st_mode));
    R("futimens", futimens(f, NULL));
    R("fchmod", fchmod(f, 0600));
    R("flock", flock(f, LOCK_EX | LOCK_NB));
    R("fsync", fsync(f));
    R("ftruncate", ftruncate(f, 100));
    R("fallocate", fallocate(f, 0, 0, 8192));
    close(f);
    R("create again excl", open(P("a.txt"), O_CREAT | O_EXCL | O_RDWR, 0644));
    f = R("open no cloexec", open(P("a.txt"), O_RDWR | O_CREAT, 0644));
    SAY("cloexec %d\n", fcntl(f, F_GETFD));
    close(f);
    put(P("a.txt"), "one");
    SAY("trunc: %s\n", get(P("a.txt")));
    f = open(P("a.txt"), O_WRONLY | O_APPEND);
    write(f, "two", 3);
    lseek(f, 0, SEEK_SET);
    write(f, "three", 5);
    close(f);
    SAY("append: %s\n", get(P("a.txt")));
    f = open(P("a.txt"), O_RDWR);
    fcntl(f, F_SETFL, fcntl(f, F_GETFL) | O_APPEND);
    write(f, "four", 4);
    close(f);
    SAY("append, said later: %s\n", get(P("a.txt")));
    R("open as folder", open(P("a.txt"), O_RDONLY | O_DIRECTORY));
    R("open folder to write", open(dir, O_RDWR));
    R("under a file", open(P("a.txt/x"), O_CREAT | O_RDWR, 0600));
    R("in a missing folder", open(P("no/x"), O_CREAT | O_RDWR, 0600));
    FILE *o = fopen(P("std.txt"), "w");
    SAY("fopen w %d\n", !!o);
    if (o) { fputs("line", o); fclose(o); } o = fopen(P("std.txt"), "a+");
    if (o) { fputs("more", o); fclose(o); } SAY("fopen a+: %s\n", get(P("std.txt")));
    o = fopen(P("none"), "r");
    SAY("fopen r missing %d %s\n", !!o, strerror(errno));
    o = fopen(P("std.txt"), "wx");
    SAY("fopen wx %d %s\n", !!o, strerror(errno));
    R("access F", access(P("std.txt"), F_OK));
    R("access RW", access(P("std.txt"), R_OK | W_OK));
    R("access X", access(P("std.txt"), X_OK));
    R("access missing", access(P("none"), R_OK));
    R("access folder", access(dir, R_OK | W_OK | X_OK));
    R("truncate", truncate(P("std.txt"), 2));
    SAY("%s\n", get(P("std.txt")));
    R("truncate missing", truncate(P("none"), 2));
    R("mkdir", mkdir(P("box"), 0755));
    R("mkdir again", mkdir(P("box"), 0755));
    R("mkdir over file", mkdir(P("a.txt"), 0755));
    R("mkdir deep", mkdir(P("x/y"), 0755));
    R("mkdir dot", mkdir(P("."), 0755));
    R("mkdir slash", mkdir(P("box2/"), 0755));
    d = R("open folder", open(P("box"), O_RDONLY | O_DIRECTORY));
    f = R("openat create", openat(d, "in.txt", O_CREAT | O_RDWR | O_NOFOLLOW, 0600));
    write(f, "inside", 6);
    close(f);
    R("openat dot dot", openat(d, "../a.txt", O_RDWR));
    R("fstatat", fstatat(d, "in.txt", &st, 0));
    R("mkdirat", mkdirat(d, "deeper", 0700));
    R("faccessat", faccessat(d, "in.txt", R_OK, 0));
    R("renameat", renameat(d, "in.txt", d, "deeper/moved.txt"));
    SAY("%s\n", get(P("box/deeper/moved.txt")));
    int d2 = dup(d);
    R("openat by a dup", close(openat(d2, "deeper/moved.txt", O_RDWR)));
    close(d2);
    list("fdopendir", fdopendir(dup(d)));
    R("unlinkat folder", unlinkat(d, "deeper", 0));
    R("rmdir full", unlinkat(d, "deeper", AT_REMOVEDIR));
    close(d);
    put(P("from"), "new");
    put(P("to"), "old");
    R("rename over", rename(P("from"), P("to")));
    SAY("%s, from %s\n", get(P("to")), get(P("from")));
    put(P("from"), "kept");
    f = open(P("to"), O_RDWR);
    R("rename over an open one", rename(P("from"), P("to")));
    char q[9] = "";
    pread(f, q, 8, 0);
    SAY("open one still reads %s, name reads %s\n", q, get(P("to")));
    close(f);
    f = open(P("to"), O_RDWR);
    R("rename an open one", rename(P("to"), P("box/to2")));
    R("write on", pwrite(f, "KEPT", 4, 0));
    close(f);
    SAY("%s\n", get(P("box/to2")));
    put(P("box2/to2"), "in the way");
    R("rename across folders over", rename(P("box/to2"), P("box2/to2")));
    SAY("%s\n", get(P("box2/to2")));
    put(P("box/same"), "1");
    put(P("box2/other"), "2");
    put(P("box2/same"), "3");
    R("move, its name taken there", rename(P("box/same"), P("box2/new")));
    SAY("%s %s\n", get(P("box2/new")), get(P("box2/same")));
    R("rename missing", rename(P("none"), P("x")));
    R("file over folder", rename(P("a.txt"), P("box2")));
    R("folder over file", rename(P("box"), P("a.txt")));
    R("folder over full folder", rename(P("box"), P("box2")));
    R("folder into itself", rename(P("box"), P("box/deeper/box")));
    R("folder", rename(P("box"), P("chest")));
    SAY("%s\n", get(P("chest/deeper/moved.txt")));
    mkdir(P("hollow"), 0755);
    R("folder over empty folder", rename(P("chest"), P("hollow")));
    SAY("%s\n", get(P("hollow/deeper/moved.txt")));
    R("to itself", rename(P("a.txt"), P("a.txt")));
    R("case", rename(P("a.txt"), P("A.txt")));
    R("noreplace", syscall(__NR_renameat2, AT_FDCWD, P("A.txt"), AT_FDCWD, P("std.txt"), 1));
    R("noreplace free", syscall(__NR_renameat2, AT_FDCWD, P("A.txt"), AT_FDCWD, P("a.txt"), 1));
    list("list", opendir(dir));
    DIR *D = opendir(dir);
    readdir(D);
    long at = telldir(D);
    char x[300];
    strcpy(x, readdir(D)->d_name);
    seekdir(D, at);
    SAY("seekdir %d", !strcmp(x, readdir(D)->d_name));
    put(P("later"), "x");
    rewinddir(D);
    int k = 0, seen = 0;
    for (struct dirent *i; (i = readdir(D)); k++) seen += !strcmp(i->d_name, "later");
    SAY(", rewinddir sees the new one %d of %d, closedir %d\n", seen, k, closedir(D));
    list("opendir missing", opendir(P("none")));
    list("opendir file", opendir(P("a.txt")));
    char *roots[] = {P("hollow"), P("a.txt"), P("none"), 0};
    FTS *w = fts_open(roots, FTS_PHYSICAL | FTS_NOCHDIR, 0);
    char *all[60];
    k = 0;
    if (w) { for (FTSENT *i; (i = fts_read(w));) { snprintf(b, 600, "%s=%d@%d", i->fts_path + strlen(dir), i->fts_info, i->fts_level); all[k++] = strdup(b); } fts_close(w); } qsort(all, k, sizeof *all, by_name);
    SAY("fts:");
    for (int i = 0; i < k; i++) SAY(" %s", all[i]);
    SAY("\n");
    strcpy(b, P("tmpXXXXXX"));
    f = mkstemp(b);
    SAY("mkstemp %d %d\n", f >= 0, !strstr(b, "XXXXXX"));
    close(f);
    R("unlink it", unlink(b));
    strcpy(b, P("dirXXXXXX"));
    SAY("mkdtemp %d\n", !!mkdtemp(b));
    R("rmdir it", rmdir(b));
    struct timeval t[2] = {{1000000000, 0}, {1000000000, 0}};
    R("utimes", utimes(P("a.txt"), t));
    R("utimes missing", utimes(P("none"), t));
    R("utimensat", utimensat(AT_FDCWD, P("a.txt"), 0, 0));
    R("chmod", chmod(P("a.txt"), 0600));
    R("chmod missing", chmod(P("none"), 0600));
    R("lchown", lchown(P("a.txt"), getuid(), getgid()));
    f = open(P("map"), O_CREAT | O_RDWR, 0600);
    ftruncate(f, 8192);
    char *m = mmap(0, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0);
    if (m != MAP_FAILED) { strcpy(m + 4096, "mapped"); msync(m, 8192, MS_SYNC); char v[9] = ""; pread(f, v, 7, 4096); SAY("mmap %s\n", v); munmap(m, 8192); } else SAY("mmap: %s\n", strerror(errno));
    close(f);
    f = R("openat by number", syscall(__NR_openat, AT_FDCWD, P("map"), O_RDWR, 0));
    close(f);
    R("symlink", symlink("a.txt", P("sym")));
    R("link", link(P("a.txt"), P("hard")));
    R("readlink", readlink(P("a.txt"), b, 600));
    R("realpath", realpath(P("hollow/../a.txt"), 0) ? 0 : -1);
    char *names[] = {"what?.txt", "a:b", "tab\there", "back\\slash", "\xe5\xbd\xb1\xe7\x89\x87 [1].mkv", "trailing.", " space ", ".hidden", "100%.txt", "it's #1 & +.zip", "no.ending.", 0};
    for (char **i = names; *i; i++) { snprintf(b, 600, "name %s", *i); f = R(b, open(P(*i), O_CREAT | O_RDWR, 0600)); if (f >= 0) { close(f); SAY("  there %d, gone %d\n", !access(P(*i), F_OK), !unlink(P(*i))); } }
    char l[400];
    memset(l, 'a', 256);
    l[256] = 0;
    R("name of 256", open(P(l), O_CREAT | O_RDWR, 0600));
    l[255] = 0;
    f = R("name of 255", open(P(l), O_CREAT | O_RDWR, 0600));
    close(f);
    R("unlink it", unlink(P(l)));
    R("unlink folder", unlink(P("hollow")));
    R("rmdir full", rmdir(P("hollow")));
    R("rmdir file", rmdir(P("a.txt")));
    R("rmdir missing", rmdir(P("none")));
    R("unlink missing", unlink(P("none")));
    f = open(P("map"), O_RDWR);
    R("unlink an open one", unlink(P("map")));
    R("write on", pwrite(f, "x", 1, 0));
    close(f);
    R("gone", access(P("map"), F_OK));
    R("remove file", remove(P("later")));
    R("remove full", remove(P("hollow")));
    place = dir;
    pthread_t T[8];
    won = lost = troubles = 0;
    for (long i = 0; i < 8; i++) pthread_create(&T[i], 0, race, 0);
    for (int i = 0; i < 8; i++) pthread_join(T[i], 0);
    SAY("race: won %d, lost %d\n", won, lost);
    for (int i = 0; i < 20; i++) { snprintf(b, 60, "race%d", i); unlink(P(b)); }
    for (long i = 0; i < 8; i++) pthread_create(&T[i], 0, busy, (void *) i);
    for (int i = 0; i < 8; i++) pthread_join(T[i], 0);
    SAY("8 threads: troubles %d\n", troubles);
    char *all2[] = {P("hollow"), P("box2"), P("a.txt"), P("std.txt"), 0};
    w = fts_open(all2, FTS_PHYSICAL | FTS_NOCHDIR, 0);
    int bad = 0;
    for (FTSENT *i; (i = fts_read(w));) if (i->fts_info == FTS_DP ? rmdir(i->fts_path) : i->fts_info == FTS_D ? 0 : unlink(i->fts_path)) { bad++; SAY("could not delete %s: %s\n", i->fts_path + strlen(dir), strerror(errno)); } fts_close(w);
    SAY("tree deleted, troubles %d\n", bad);
    list("left", opendir(dir));
    return out;
}
#endif
