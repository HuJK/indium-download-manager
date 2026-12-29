// The Linux environment interface (../include/indium_linux.h) from the app's side, in plain C so that it
// runs on every platform the backend is built for.
//
//   ilx_test ARCHIVE FOLDER
//       ARCHIVE: a root file system with a shell (Alpine's minirootfs); FOLDER: a new one.
//   ilx_test seeds BASE OVER FOLDER FIRST LAST
//       What /bin/files of the archive BASE says to the operations of each seed, on files of two layers, and to the pipes
//       and the hashes: written to FOLDER/said-<seed>, -pipes, -hashes. The same as a real Linux says
//       (Packages/DMKit/Tests/DMLinuxTests/files/record.sh, linux.txt and pipes.txt there).
//   ilx_test sh ARCHIVE FOLDER COMMAND [SHARED]
//       Runs a shell command in a root of FOLDER that stays, with the folder SHARED at /sync. ILX_MEDIA in the environment:
//       the library that is behind /dev/video0 and /dev/video1 then (Packages/DMMedia/build-platform.sh).
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include "indium_linux.h"
#if defined(_WIN32)
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <io.h>
#define make_pipe(fds) _pipe(fds, 1 << 16, _O_BINARY | _O_NOINHERIT)
#define wait_ms(ms) Sleep(ms)
#define close_socket(s) closesocket(s)
#else
#include <dirent.h>
#include <dlfcn.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#define make_pipe(fds) pipe(fds)
#define wait_ms(ms) usleep((ms) * 1000)
#define close_socket(s) close(s)
#endif

#define EXIST 17
#define BUSY 16

static int passed, failed;
static void check(int ok, const char *what, const char *detail) {
    ok ? passed++ : failed++;
    printf("%s %s%s%s\n", ok ? "ok  " : "FAIL", what, ok ? "" : ": ", ok ? "" : detail);
}
static void check_number(long got, long want, const char *what) {
    char detail[64];
    snprintf(detail, sizeof(detail), "got %ld, want %ld", got, want);
    check(got == want, what, detail);
}

// ---- The host's files, with UTF-8 paths

#if defined(_WIN32)
static const WCHAR *wide(const char *path) {
    static WCHAR to[2][2048];
    static int which;
    which ^= 1;
    MultiByteToWideChar(CP_UTF8, 0, path, -1, to[which], 2048);
    return to[which];
}
static void make_folder(const char *path) { CreateDirectoryW(wide(path), NULL); }
static FILE *open_file(const char *path, const char *mode) { return _wfopen(wide(path), wide(mode)); }
static int each_file(const char *folder, long long *bytes) {
    char all[2100];
    snprintf(all, sizeof(all), "%s/*", folder);
    WIN32_FIND_DATAW found;
    HANDLE h = FindFirstFileW(wide(all), &found);
    int n = 0;
    *bytes = 0;
    if (h == INVALID_HANDLE_VALUE)
        return 0;
    do {
        if (found.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
            continue;
        n++;
        // The folder's own numbers are late while a file is open.
        char one[2400], name[600];
        WideCharToMultiByte(CP_UTF8, 0, found.cFileName, -1, name, sizeof(name), NULL, NULL);
        snprintf(one, sizeof(one), "%s/%s", folder, name);
        HANDLE f = CreateFileW(wide(one), FILE_READ_ATTRIBUTES, 7, NULL, OPEN_EXISTING, 0, NULL);
        LARGE_INTEGER size = {0};
        if (f != INVALID_HANDLE_VALUE) {
            GetFileSizeEx(f, &size);
            CloseHandle(f);
        }
        *bytes += size.QuadPart;
    } while (FindNextFileW(h, &found));
    FindClose(h);
    return n;
}
#else
static void make_folder(const char *path) { mkdir(path, 0755); }
static FILE *open_file(const char *path, const char *mode) { return fopen(path, mode); }
static int each_file(const char *folder, long long *bytes) {
    DIR *dir = opendir(folder);
    int n = 0;
    *bytes = 0;
    for (struct dirent *entry; dir != NULL && (entry = readdir(dir)) != NULL; ) {
        char one[2400];
        struct stat st;
        snprintf(one, sizeof(one), "%s/%s", folder, entry->d_name);
        if (entry->d_name[0] != '.' && stat(one, &st) == 0) {
            n++;
            *bytes += st.st_size;
        }
    }
    if (dir != NULL)
        closedir(dir);
    return n;
}
#endif
static char work[1024];
static const char *in_work(const char *name) {
    static char paths[8][2100];
    static int next;
    next = (next + 1) % 8;
    snprintf(paths[next], sizeof(paths[next]), "%s/%s", work, name);
    return paths[next];
}

// ---- Containers

static volatile int ended[ILX_MAX_CONTAINERS + 1], statuses[ILX_MAX_CONTAINERS + 1];
static void on_exit_of(void *context, int container, int pid, int status) {
    (void) context, (void) pid;
    statuses[container] = status;
    ended[container] = 1;
}

static volatile int asked, asked_family, refuse;
static int firewall(int container, uint32_t mark, int outbound, int protocol, const struct sockaddr *peer, int fd) {
    (void) container, (void) mark, (void) protocol, (void) fd;
    if (outbound) {
        asked++;
        asked_family = peer->sa_family;
    }
    return !refuse;
}

static const char *const environment[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/root", "GOMAXPROCS=1", NULL};
static char output[4 << 20];
static int read_end = -1;

static int begin(int container, unsigned flags, const char *root, const char *const *argv) {
    int fds[2];
    if (make_pipe(fds) != 0)
        return -1;
    ended[container] = 0;
    int pid = ilx_start(container, flags, root, "/", argv, environment, fds[1], fds[1]);
    close(fds[1]);
    read_end = fds[0];
    return pid;
}
// Its wait status; `output` has what it printed.
static int finish(int container, int pid) {
    size_t size = 0;
    int n;
    while (pid > 0 && size < sizeof(output) - 1 && (n = (int) read(read_end, output + size, (unsigned) (sizeof(output) - 1 - size))) > 0)
        size += (size_t) n;
    output[size] = '\0';
    close(read_end);
    if (pid < 0)
        return pid;
    for (int i = 0; i < 1000 && !ended[container]; i++)
        wait_ms(10);
    return ended[container] ? statuses[container] : -1;
}
static int run_program(int container, unsigned flags, const char *root, const char *const *argv) { return finish(container, begin(container, flags, root, argv)); }
static int run(int container, unsigned flags, const char *command) {
    const char *argv[] = {"/bin/sh", "-c", command, NULL};
    return run_program(container, flags, "/c/one", argv);
}

static const struct ilx_folder direct = {
#if defined(_WIN32)
    .type = "ntfs", .case_sensitive = 0, .forbidden = "\\:*?\"<>|", .reserved = 1, .max_name = 255,
#elif defined(__APPLE__)
    .type = "apfs", .case_sensitive = 0, .normalized = 1, .forbidden = "", .max_name = 255,
#else
    .type = "ext4", .case_sensitive = 1, .any_bytes = 1, .forbidden = "", .max_name = 255,
#endif
    .sparse = 1, .permissions = 1,
};
static struct ilx_folder read_only;

// A container's `mount -t indium`: it has one folder for it, "notes".
static int find_handle(int container, const char *id, void *answer, void (*tell)(void *answer, const char *host_dir, const struct ilx_folder *folder)) {
    if (container != 1 || strcmp(id, "notes") != 0)
        return -2;
    tell(answer, in_work("notes"), &direct);
    return 0;
}

static int seen;
static bool count_file(void *context, const char *path) { (void) context, (void) path; return ++seen < 100000; }

// ---- A decoder that never has anything

static const uint32_t *video_coded(bool encoder) {
    static const uint32_t some[] = {0x34363248, 0}, none[] = {0}; // H264
    return encoder ? none : some;
}
static void *video_open(uint32_t coded) { return coded == 0x34363248 ? calloc(1, 1) : NULL; }
static const struct ilx_video video = {.coded = video_coded, .open_decoder = video_open, .close = free};

// ---- The checks

static int make_image(const char *archive, const char *name) {
    char error[256] = "";
    int err = ilx_make_image(archive, in_work(name), error, sizeof(error));
    if (error[0])
        printf("     %s\n", error);
    return err;
}
static int open_root(const char *root, const char *store, const char *upper, const char *lower) {
    make_folder(in_work(store));
    const char *images[3] = {in_work(upper), lower ? in_work(lower) : NULL, NULL};
    return ilx_root_open(root, in_work(store), images);
}
static void prepare(const char *folder) {
    snprintf(work, sizeof(work), "%s", folder);
    make_folder(work);
    make_folder(in_work("tmp"));
}
static int on_disk(const char *store, long long *bytes) {
    char data[1100];
    snprintf(data, sizeof(data), "%s/data", store);
    return each_file(in_work(data), bytes);
}

static int interface_test(const char *archive, const char *folder) {
    long long bytes;
    char text[256];
    prepare(folder);
    make_folder(in_work("shared \xe4\xb8\xad"));
    make_folder(in_work("notes"));

    // An archive by a name that is not ASCII
    FILE *from = open_file(archive, "rb"), *to = open_file(in_work("\xe6\xa0\xb9.tar.gz"), "wb");
    if (from == NULL || to == NULL)
        return 2;
    static char copy[1 << 16];
    for (size_t n; (n = fread(copy, 1, sizeof(copy), from)) > 0; )
        fwrite(copy, 1, n, to);
    fclose(from);
    fclose(to);
    check_number(make_image(in_work("\xe6\xa0\xb9.tar.gz"), "base.erofs"), 0, "an image out of an archive");
    if ((to = open_file(in_work("text"), "wb")) != NULL) {
        for (int i = 0; i < 100; i++)
            fputs("this is no archive\n", to);
        fclose(to);
    }
    check(ilx_make_image(in_work("text"), in_work("no.erofs"), text, sizeof(text)) < 0 && text[0] != '\0', "not out of what is no archive", text);

    ilx_set_handles(find_handle);
    ilx_set_video(&video);
    check_number(ilx_boot(in_work("tmp"), on_exit_of, NULL), 0, "boot");
    check_number(open_root("/c/one", "store", "base.erofs", NULL), 0, "open a root");

    check_number(run(1, 0, "uname -m; id -u; echo to-stderr >&2; exit 3"), 3 << 8, "exit status");
    check(strcmp(output, "aarch64\n0\nto-stderr\n") == 0, "output", output);
    run(1, 0, "echo a > /tmp/x && ln /tmp/x /tmp/y && ln -s x /tmp/z && stat -c %h /tmp/y && cat /tmp/z; ls -d /c 2>&1; grep -c nameserver /etc/resolv.conf");
    check(strncmp(output, "2\na\n", 4) == 0 && strstr(output, "No such file") != NULL, "links, and the root is the container's", output);

    // What the store has on the disk
    run(1, 0, "mkdir /w; cd /w; echo 1 > Foo; echo 2 > foo; echo 3 > CON; echo 4 > a:b; echo 5 > 'x. '; echo 6 > \"$(printf 'bad\\377')\"; ls | wc -l; cat Foo foo CON a:b 'x. ' | tr -d '\\n'");
    check(strcmp(output, "6\n12345") == 0, "names no other system takes", output);
    check_number(on_disk("store", &bytes), 0, "small files are in the database only");
    run(1, 0, "cd /w; dd if=/dev/zero bs=1k count=300 2>/dev/null | tr '\\0' A > big; exec 3<big; mkdir d; mv big d/n; mv d d2; rm d2/n; ls d2 | wc -l; wc -c <&3; ls -l /proc/self/fd/3 | grep -c n");
    check(strncmp(output, "0\n307200\n", 9) == 0, "renamed with its folder and removed while it is open", output);
    check_number(on_disk("store", &bytes), 0, "then nothing of it stays");
    run(1, 0, "cd /w; dd if=/dev/zero bs=1k count=100 2>/dev/null | tr '\\0' O > t; dd if=/dev/zero bs=1k count=100 2>/dev/null | tr '\\0' N > u; exec 4<t; mv u t; head -c 2 <&4; head -c 2 t; exec 4<&-");
    check(strcmp(output, "OONN") == 0, "an open one replaced", output);
    snprintf(text, sizeof(text), "%d files, %lld bytes", on_disk("store", &bytes), bytes);
    check(on_disk("store", &bytes) == 1 && bytes == 102400, "only the new one stays", text);
    run(1, 0, "cd /w; cp /bin/busybox busybox; ./busybox sleep 1 & sleep 0.3; rm /w/busybox; echo $?; mkdir n; cp /bin/busybox n; wait; echo $?; n/busybox echo runs; rm -r n t");
    check(strcmp(output, "0\n0\nruns\n") == 0, "a program removed while it runs", output);
    check_number(on_disk("store", &bytes), 0, "gone when it ended");
    run(1, 0, "cd /w; mkfifo p; (echo through > p &); cat p; mv p q; stat -c %F q; rm q");
    check(strcmp(output, "through\nfifo\n") == 0, "a named pipe", output);

    run(1, 0, "cd /w; exec 9>lock; flock 9 && echo locked; flock -n lock -c 'echo no'; echo $?; exec 9>&-; flock -n lock -c 'echo free'; rm lock");
    check(strcmp(output, "locked\n1\nfree\n") == 0, "a lock of a whole file", output);

    // Closed and opened again
    check_number(ilx_root_close("/c/one"), 0, "close it");
    seen = 0;
    check(ilx_store_list(in_work("store"), true, count_file, NULL) == 0 && seen >= 7, "what its store has", "");
    check_number(open_root("/c/one", "store", "base.erofs", NULL), 0, "open it again");
    run(1, 0, "cd /w; ls | wc -l; cat Foo foo CON; stat -c %h /tmp/y 2>/dev/null");
    check(strncmp(output, "7\n1\n2\n3\n", 8) == 0, "all is there", output);

    // Volumes
    make_folder(in_work("volume"));
    check_number(ilx_volume_fill("/c/one", "/w", in_work("volume")), 0, "fill a volume");
    check_number(ilx_volume_open("/c/one", "/v", in_work("volume")), 0, "open it");
    run(1, 0, "cat /v/foo /v/a:b; echo kept > /v/new; df /v | tail -1 | wc -l");
    check(strcmp(output, "2\n4\n1\n") == 0, "it has the copies", output);

    // What the app tells
    check_number(ilx_setting("/c/one", "theme", "dark", 4), 0, "a setting");
    run(1, 0, "cat /indium/settings/theme; (echo x > /indium/settings/theme) 2>&1 | grep -c Read-only");
    check(strcmp(output, "dark1\n") == 0, "read, not written", output);
    check_number(ilx_setting("/c/one", "theme", "light", 5), 0, "another value");
    check_number(ilx_setting("/c/one", "../x", "y", 1), -22, "no path for a name");
    run(1, 0, "cat /indium/settings/theme; ls -A /indium/settings");
    check(strcmp(output, "lighttheme\n") == 0, "it is there", output);
    check_number(ilx_setting("/c/one", "theme", NULL, 0), 0, "none");

    // Folders of the host's
    const char *shared = in_work("shared \xe4\xb8\xad");
    char shared_path[2100];
    snprintf(shared_path, sizeof(shared_path), "%s", shared);
    check_number(ilx_mount("/c/one", "/indium/task", shared_path, &direct), 0, "mount");
    check_number(ilx_mount("/c/one", "/indium/task", shared_path, &direct), -BUSY, "mount again");
    run(1, 0, "cd /indium/task && echo written inside > 'a file' && mkdir sub && echo x > sub/y && pwd && (ln -s /etc l) 2>&1; mv sub moved && cat moved/y; ls");
    check(strstr(output, "/indium/task\n") == output && strstr(output, "not permitted") != NULL && strstr(output, "x\na file\nmoved\n") != NULL, "use it", output);
    char file[2200];
    snprintf(file, sizeof(file), "%s/a file", shared_path);
    FILE *f = open_file(file, "rb");
    memset(text, 0, sizeof(text));
    if (f != NULL) {
        text[fread(text, 1, sizeof(text) - 1, f)] = '\0';
        fclose(f);
    }
    check(strcmp(text, "written inside\n") == 0, "the app sees it", text);
    run(1, 0, "cd /indium/task && truncate -s 3G big && printf end | dd of=big bs=1 seek=3221225469 conv=notrunc 2>/dev/null && stat -c %s big && tail -c 3 big && rm big");
    check(strcmp(output, "3221225472\nend") == 0, "a large file written at its end", output);
    run(1, 0, "cd /indium/task; exec 3<'a file'; mv 'a file' b; rm b; cat <&3; ls; f=$(ls /sys/fs/indium | head -1); cat /sys/fs/indium/$(stat -c '%d' . | awk '{printf \"%d:%d\", $1/256, $1%256}')/mode 2>/dev/null");
    check(strncmp(output, "written inside\nmoved\n", 21) == 0, "renamed and removed while it is open", output);
#if defined(_WIN32)
    run(1, 0, "cd /indium/task; for n in a:b CON 'x.'; do (echo > \"$n\") 2>&1 | sed 's/.*: //'; done; ls");
    check(strcmp(output, "Invalid argument\nInvalid argument\nInvalid argument\nmoved\n") == 0, "a name NTFS does not take is refused", output);
#endif
    check_number(ilx_umount("/c/one", "/indium/task"), 0, "unmount");
    read_only = direct;
    read_only.read_only = 1;
    check_number(ilx_mount("/c/one", "/indium/ro", shared_path, &read_only), 0, "mount to read only");
    run(1, 0, "cat /indium/ro/moved/y; (echo > /indium/ro/z) 2>&1 | grep -c Read-only");
    check(strcmp(output, "x\n1\n") == 0, "nothing can be changed there", output);

    // One the container mounts itself
    run(1, 0, "mkdir -p /m; mount -t indium other /m 2>&1 | wc -l; mount -t indium notes /m && echo mine > /m/n && grep -c ' /m ' /proc/mounts; (sleep 2; cat /m/n 2>&1 | tail -c 40) & wait; umount /m; ls /m | wc -l");
    check(strcmp(output, "1\n1\nmine\n0\n") == 0, "a folder it asks for by name", output);
    const char *taken[] = {"/bin/sh", "-c", "mount -t indium notes /m; echo there; sleep 1.5; ls /m 2>&1 | wc -l; ls /m 2>/dev/null | grep -c n", NULL};
    int pid = begin(1, 0, "/c/one", taken);
    wait_ms(700);
    ilx_unmount_handle(1, "notes");
    finish(1, pid);
    check(strcmp(output, "there\n0\n0\n") == 0, "and what the app takes back", output);

    // Streams between the app and a container. BusyBox has no AF_VSOCK: `seeds` tries more of it.
    check_number(ilx_connect(1, 5000), -111, "nobody listens");

    run(1, 0, "ls /dev/video0 2>&1 | grep -c 'No such'");
    check(strcmp(output, "1\n") == 0, "no video without the permission", output);
    run(1, ILX_VIDEO, "ls /dev/video0 /dev/video1 | wc -l; exec 3<>/dev/video0 && echo opened");
    check(strcmp(output, "2\nopened\n") == 0, "with it, what the app has", output);

    // The network: nothing without the flags; with them, what the firewall lets through
    ilx_set_firewall(firewall);
    const char *fetch = "wget -T 5 -qO- http://1.1.1.1/ 2>&1 | head -c 200";
    run(1, 0, fetch);
    check(strstr(output, "not permitted") != NULL, "no network without the permission", output);
    int before = asked;
    refuse = 1;
    run(1, ILX_NET_TCP | ILX_NET_UDP | ILX_NET_ANY_HOST, fetch);
    check(asked > before && asked_family == AF_INET && strstr(output, "not permitted") != NULL, "the firewall is asked, and refuses", output);
    refuse = 0;
    run(1, 0, "nc -l -p 7778 2>&1");
    check(strstr(output, "not permitted") != NULL, "no listening without the permission", output);
    run(1, 0, "(echo hello | nc -l -s 127.0.0.1 -p 7777 >/dev/null) & sleep 0.5; nc -w 2 127.0.0.1 7777 </dev/null");
    check(strcmp(output, "hello\n") == 0, "loopback is the container's own", output);

    // Terminals
    run(1, 0, "exec 3<>/dev/ptmx && ls /dev/pts; ls -l /dev/tty | cut -c1; exec 4<>/dev/tty; echo no");
    check(strncmp(output, "0\nptmx\nc\n", 9) == 0 && strstr(output, "no\n") == NULL, "a terminal", output);
    check_number(open_root("/c/two", "store-two", "base.erofs", NULL), 0, "another root");
    const char *with_terminal[] = {"/bin/sh", "-c", "exec 3<>/dev/ptmx; sleep 100", NULL};
    ended[2] = 0;
    check(ilx_start(2, 0, "/c/two", "/", with_terminal, environment, 1, 2) > 0, "a container with a terminal", "");
    wait_ms(500);
    run(1, 0, "ls /dev/pts; ps | wc -l; ls -d /c /~* 2>/dev/null; hostname other; echo end");
    check(strncmp(output, "ptmx\n4\nend\n", 12) == 0, "no other container sees it, nor its processes", output);
    check(ilx_start(3, 0, "/c/two", "/", with_terminal, environment, 1, 2) == -BUSY, "one container at a time in a root", "");
    ilx_signal(2, 9);
    for (int i = 0; i < 300 && !ended[2]; i++)
        wait_ms(10);
    wait_ms(200);
    check_number(ilx_root_close("/c/two"), 0, "close it");

    // The output is at its end a little before the program is: what comes next does not find the root busy
    int busy = 0;
    for (int i = 0; i < 40 && busy == 0; i++) {
        busy = open_root("/c/two", "store-two", "base.erofs", NULL);
        for (int k = 0; k < 3 && busy == 0; k++) {
            const char *last[] = {"/bin/sh", "-c", "sleep 100 & echo $$ > /last; echo x", NULL};
            int pid = begin(1 + k, 0, "/c/two", last);
            char byte;
            while (pid > 0 && read(read_end, &byte, 1) == 1) {}
            close(read_end);
            busy = pid < 0 ? pid : 0;
        }
        if (busy == 0)
            busy = ilx_root_close("/c/two");
    }
    check_number(busy, 0, "one after the other, without a pause");

    // It is root of what is its own, and of no more
    run(1, 0, "mknod /tmp/d c 1 3 2>&1 | grep -c 'not permitted'; mkdir -p /m; for t in real erofs dbfs; do mount -t $t / /m 2>&1 | grep -c 'permi'; done; mount -t tmpfs none /m && echo x > /m/x && umount /m && echo mounted; "
              "umount /indium/settings 2>/dev/null; ls -d /indium/settings; umount /proc 2>/dev/null; ls /proc/self >/dev/null && echo proc; chown 5:6 /m && stat -c %u:%g /m; cat /proc/self/cgroup; hostname");
    check(strcmp(output, "1\n1\n1\n1\nmounted\n/indium/settings\nproc\n5:6\n0::/\nlocalhost\n") == 0, "root of its own only", output);

    // Signals
    const char *sleeper[] = {"/bin/sh", "-c", "sleep 100 & sleep 100", NULL};
    ended[2] = 0;
    check(ilx_start(2, 0, "/c/one", "/", sleeper, environment, 1, 2) > 0, "start another container", "");
    wait_ms(500);
    check_number(ilx_count(2), 2, "its processes");
    check_number(ilx_root_close("/c/one"), -BUSY, "its root stays");
    check_number(ilx_signal(2, 9), 2, "signal them");
    for (int i = 0; i < 300 && !ended[2]; i++)
        wait_ms(10);
    check_number(ended[2] ? statuses[2] : -1, 9, "it was killed");
    wait_ms(200);
    check_number(ilx_count(2), 0, "none left");

    ilx_sync();
    check_number(ilx_root_close("/c/one"), 0, "close the root, with all that is mounted in it");
    check(ilx_start(1, 0, "/c/one", "/", sleeper, environment, 1, 2) < 0, "and it is gone", "");
    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}

static void save(const char *name, const char *mode) {
    FILE *f = open_file(in_work(name), mode);
    fwrite(output, 1, strlen(output), f);
    fclose(f);
}

static int seeds(char **argv) {
    prepare(argv[4]);
    int first = atoi(argv[5]), last = atoi(argv[6]);
    if (make_image(argv[2], "base.erofs") < 0 || make_image(argv[3], "over.erofs") < 0 || ilx_boot(in_work("tmp"), on_exit_of, NULL) < 0)
        return 2;
    for (int seed = first; seed <= last; seed++) {
        char number[16], store[32], said[32];
        snprintf(number, sizeof(number), "%d", seed);
        snprintf(store, sizeof(store), "seed-%d", seed);
        snprintf(said, sizeof(said), "said-%d", seed);
        const char *operations[] = {"/bin/files", "run", "/w", number, "2000", NULL}, *state[] = {"/bin/files", "state", "/w", NULL};
        for (int i = 0; i < 2; i++) {
            int err = open_root("/c/seed", store, "over.erofs", "base.erofs");
            int status = err < 0 ? err : run_program(1, 0, "/c/seed", i == 0 ? operations : state);
            save(said, i == 0 ? "wb" : "ab");
            int closed = ilx_root_close("/c/seed");
            if (status != 0 || closed != 0)
                printf("seed %d, part %d: status %d, closed %d\n", seed, i, status, closed);
        }
    }
    if (first == 1) {
        const char *pipes[] = {"/bin/files", "pipes", "/p", NULL}, *hashes[] = {"/bin/files", "hashes", NULL};
        open_root("/c/seed", "seed-pipes", "base.erofs", NULL);
        printf("pipes: status %d\n", run_program(1, 0, "/c/seed", pipes));
        save("said-pipes", "wb");
        printf("hashes: status %d\n", run_program(1, 0, "/c/seed", hashes));
        save("said-hashes", "wb");
        // A program that listens with AF_VSOCK, and the app that connects.
        const char *greet[] = {"/bin/files", "greet", "4000", "guest", NULL};
        int pid = begin(1, 0, "/c/seed", greet), s = -1;
        for (int i = 0; i < 200 && (s = ilx_connect(1, 4000)) < 0; i++)
            wait_ms(20);
        char answer[300] = "";
        int n = s < 0 ? s : (int) send(s, "the app", 7, 0), got = 0;
        while (n > 0 && got < 299 && (n = (int) recv(s, answer + got, (size_t) (299 - got), 0)) > 0)
            got += n;
        if (s >= 0)
            close_socket(s);
        finish(1, pid);
        printf("vsock: %s\n", answer);
        printf("closed: %d\n", ilx_root_close("/c/seed"));
    }
    return 0;
}

// The app's part: the library is its own, and gives the backend what it calls.
static unsigned with_media(void) {
    const char *path = getenv("ILX_MEDIA");
    if (path == NULL)
        return 0;
    const void *(*devices)(void) = NULL;
#if defined(_WIN32)
    HMODULE library = LoadLibraryW(wide(path));
    if (library != NULL)
        devices = (const void *(*)(void)) (void *) GetProcAddress(library, "indium_media_video");
    if (devices == NULL)
        printf("no video: error %lu\n", GetLastError());
#else
    void *library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (library != NULL)
        devices = (const void *(*)(void)) dlsym(library, "indium_media_video");
    if (devices == NULL)
        printf("no video: %s\n", dlerror());
#endif
    if (devices != NULL)
        ilx_set_video(devices());
    return devices != NULL ? ILX_VIDEO : 0;
}

static int shell(int argc, char **argv) {
    prepare(argv[3]);
    unsigned flags = ILX_NET_TCP | ILX_NET_UDP | ILX_NET_LISTEN | ILX_NET_ANY_HOST | with_media();
    FILE *there = open_file(in_work("base.erofs"), "rb");
    if (there != NULL)
        fclose(there);
    else if (make_image(argv[2], "base.erofs") < 0)
        return 2;
    int err = ilx_boot(in_work("tmp"), on_exit_of, NULL);
    if (err == 0)
        err = open_root("/c/one", "store", "base.erofs", NULL);
    if (err == 0 && argc > 5)
        err = ilx_mount("/c/one", "/sync", argv[5], &direct);
    if (err < 0) {
        printf("error %d\n", err);
        return 2;
    }
    const char *words[] = {"/bin/sh", "-c", argv[4], NULL};
    ended[1] = 0;
    err = ilx_start(1, flags, "/c/one", "/root", words, environment, 1, 1);
    while (err > 0 && !ended[1])
        wait_ms(20);
    int closed = ilx_root_close("/c/one"), left = ilx_count(1), waited = 0;
    for (; closed == -BUSY && waited < 50; waited++) {
        wait_ms(100);
        closed = ilx_root_close("/c/one");
    }
    printf("status %d, closed %d", err > 0 ? statuses[1] : err, closed);
    printf(waited || left ? " after %d ms, %d processes were left\n" : "\n", waited * 100, left);
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
#if !defined(_WIN32)
    unsetenv("TMPDIR");     // an app need not have one
#endif
    if (argc == 7 && strcmp(argv[1], "seeds") == 0)
        return seeds(argv);
    if (argc >= 5 && strcmp(argv[1], "sh") == 0)
        return shell(argc, argv);
    return argc == 3 ? interface_test(argv[1], argv[2]) : 2;
}
