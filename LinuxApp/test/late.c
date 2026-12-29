// late BACKING MOUNT: a folder like one on a server or a card: every write goes well, and only closing the file says that there was no room.
// BACKING.quota: how many bytes there may be in it. What is over that is lost. BACKING.lies, if it is there: the system is told of much more room.
#define FUSE_USE_VERSION 31
#include <fuse3/fuse.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
static char root[4097];
static char lost[1 << 20];
static long long quota(void) { char p[4200]; snprintf(p, sizeof p, "%s.quota", root); FILE *f = fopen(p, "r"); long long n = 0; if (f) { if (fscanf(f, "%lld", &n) != 1) n = 0; fclose(f); } return n; }
static long long used_in(const char *d) { long long n = 0; DIR *dir = opendir(d); struct dirent *e; if (!dir) return 0;
    while ((e = readdir(dir))) { if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue; char p[8300]; snprintf(p, sizeof p, "%s/%s", d, e->d_name); struct stat s; if (lstat(p, &s)) continue; n += S_ISDIR(s.st_mode) ? used_in(p) : s.st_size; }
    closedir(dir); return n; }
#define AT(path) char at[8300]; snprintf(at, sizeof at, "%s%s", root, path)
#define R(x) return (x) < 0 ? -errno : 0
static int l_getattr(const char *p, struct stat *s, struct fuse_file_info *f) { (void)f; AT(p); R(lstat(at, s)); }
static int l_readdir(const char *p, void *b, fuse_fill_dir_t fill, off_t o, struct fuse_file_info *f, enum fuse_readdir_flags g) { (void)o; (void)f; (void)g; AT(p); DIR *d = opendir(at); if (!d) return -errno; struct dirent *e; while ((e = readdir(d))) fill(b, e->d_name, 0, 0, 0); closedir(d); return 0; }
static int l_mkdir(const char *p, mode_t m) { AT(p); R(mkdir(at, m)); }
static int l_unlink(const char *p) { AT(p); R(unlink(at)); }
static int l_rmdir(const char *p) { AT(p); R(rmdir(at)); }
static int l_rename(const char *a, const char *b, unsigned g) { AT(a); char to[8300]; snprintf(to, sizeof to, "%s%s", root, b); R(renameat2(AT_FDCWD, at, AT_FDCWD, to, g)); }
static int l_chmod(const char *p, mode_t m, struct fuse_file_info *f) { (void)f; AT(p); R(chmod(at, m)); }
static int l_truncate(const char *p, off_t n, struct fuse_file_info *f) { (void)f; AT(p); R(truncate(at, n)); }
static int l_utimens(const char *p, const struct timespec t[2], struct fuse_file_info *f) { (void)f; AT(p); R(utimensat(AT_FDCWD, at, t, AT_SYMLINK_NOFOLLOW)); }
static int l_open(const char *p, struct fuse_file_info *f) { AT(p); int d = open(at, f->flags & ~O_APPEND); if (d < 0) return -errno; f->fh = d; lost[d] = 0; return 0; }
static int l_create(const char *p, mode_t m, struct fuse_file_info *f) { AT(p); int d = open(at, (f->flags & ~O_APPEND) | O_CREAT, m); if (d < 0) return -errno; f->fh = d; lost[d] = 0; return 0; }
static int l_read(const char *p, char *b, size_t n, off_t o, struct fuse_file_info *f) { (void)p; ssize_t r = pread(f->fh, b, n, o); return r < 0 ? -errno : (int)r; }
static int l_write(const char *p, const char *b, size_t n, off_t o, struct fuse_file_info *f) { (void)p; struct stat s; fstat(f->fh, &s); long long more = o + (long long)n - s.st_size;
    if (more > 0 && used_in(root) + more > quota()) { lost[f->fh] = 1; return n; }
    ssize_t r = pwrite(f->fh, b, n, o); return r < 0 ? -errno : (int)r; }
static int l_flush(const char *p, struct fuse_file_info *f) { if (!lost[f->fh]) return 0; lost[f->fh] = 0; fprintf(stderr, "refused at close: %s\n", p); return -ENOSPC; }
static int l_release(const char *p, struct fuse_file_info *f) { (void)p; close(f->fh); return 0; }
static int l_fsync(const char *p, int d, struct fuse_file_info *f) { (void)d; return l_flush(p, f); }
static int l_statfs(const char *p, struct statvfs *v) { AT(p); if (statvfs(at, v)) return -errno; long long left = quota() - used_in(root); if (left < 0) left = 0; v->f_bavail = v->f_bfree = left / v->f_frsize; v->f_blocks = quota() / v->f_frsize; char lies[4200]; snprintf(lies, sizeof lies, "%s.lies", root); if (!access(lies, F_OK)) v->f_bavail = v->f_bfree = v->f_blocks = (100LL << 30) / v->f_frsize; return 0; }
static const struct fuse_operations ops = { .getattr = l_getattr, .readdir = l_readdir, .mkdir = l_mkdir, .unlink = l_unlink, .rmdir = l_rmdir, .rename = l_rename, .chmod = l_chmod, .truncate = l_truncate, .utimens = l_utimens,
    .open = l_open, .create = l_create, .read = l_read, .write = l_write, .flush = l_flush, .release = l_release, .fsync = l_fsync, .statfs = l_statfs };
int main(int argc, char **argv) { if (argc < 3 || !realpath(argv[1], root)) return 2; char *a[] = { argv[0], argv[2], "-f", "-o", "allow_other", NULL }; return fuse_main(5, a, &ops, NULL); }
