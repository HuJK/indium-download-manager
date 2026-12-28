// libIndiumPlaces.so, only in the AppImage: WebKitGTK is in it, but knows its helpers and what they load only by the folder of the
// system it was built for (WEBKIT_PLACE). This stands before the few functions of GLib and C by which it reaches them, and names the
// folder that they are in (INDIUM_WEBKIT). The program is started with it (LD_PRELOAD); what the program starts is not.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <gio/gio.h>
#include <gio/gdesktopappinfo.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static const char *place, *root;
static char **before; // the variables as they were before those of the AppImage: NAME=VALUE, or NAME alone

__attribute__((constructor)) static void begin(void) {
    place = g_strdup(g_getenv("INDIUM_WEBKIT"));
    root = g_strdup(g_getenv("APPDIR"));
    before = g_strsplit(g_getenv("INDIUM_BEFORE") ? g_getenv("INDIUM_BEFORE") : "", "\n", -1);
    g_unsetenv("LD_PRELOAD");
    g_unsetenv("INDIUM_WEBKIT");
    g_unsetenv("INDIUM_BEFORE");
}

// NULL: it is no path of WebKit's own.
static char *here(const char *path) {
    // What it confines pages with is the system's, if it has it: that may be allowed what another may not.
    if (root && path && (strcmp(path, "/usr/bin/bwrap") == 0 || strcmp(path, "/usr/bin/xdg-dbus-proxy") == 0)) {
        if (faccessat(AT_FDCWD, path, X_OK, 0) == 0) return NULL; // (not `access`, which is ours)
        return g_strconcat(root, "/bin/", strrchr(path, '/') + 1, NULL);
    }
    size_t length = strlen(WEBKIT_PLACE);
    return place && path && strncmp(path, WEBKIT_PLACE, length) == 0 && (path[length] == '/' || path[length] == 0) ? g_strconcat(place, path + length, NULL) : NULL;
}

// Most of its words WebKit hands to bubblewrap in a file (`--args`), which nobody can write to anymore: if any is a path of WebKit's own,
// another file takes its place, by the same number.
static void again(int file) {
    off_t size = lseek(file, 0, SEEK_END);
    if (size <= 0) return;
    GString *mine = g_string_new(NULL);
    char *all = g_malloc0(size + 1);
    bool other = false;
    if (pread(file, all, size, 0) == size) {
        for (char *word = all; word < all + size; word += strlen(word) + 1) {
            char *path = here(word);
            g_string_append(mine, path ? path : word);
            g_string_append_c(mine, 0);
            other = other || path;
            g_free(path);
        }
    }
    int fresh = other ? memfd_create("indium-bwrap", MFD_CLOEXEC) : -1;
    if (fresh >= 0) {
        if (write(fresh, mine->str, mine->len) == (ssize_t) mine->len) dup3(fresh, file, O_CLOEXEC);
        close(fresh);
    }
    lseek(file, 0, SEEK_SET);
    g_free(all);
    g_string_free(mine, TRUE);
}

GSubprocess *g_subprocess_launcher_spawnv(GSubprocessLauncher *self, const gchar *const *words, GError **error) {
    static GSubprocess *(*real)(GSubprocessLauncher *, const gchar *const *, GError **);
    if (!real) real = dlsym(RTLD_NEXT, "g_subprocess_launcher_spawnv");
    GPtrArray *mine = g_ptr_array_new_with_free_func(g_free);
    char *name = g_path_get_basename(words[0]);
    bool confines = place && strcmp(name, "bwrap") == 0;
    g_free(name);
    for (; *words; words++) {
        // Who runs a web page sees nothing of the user's files; of the AppImage it has to. Last, so that nothing is put over it.
        if (confines && strcmp(*words, "--") == 0) {
            for (const char *const *one = (const char *const[]) {"--ro-bind", root, root, NULL}; *one; one++) g_ptr_array_add(mine, g_strdup(*one));
            confines = false;
        }
        if (confines && strcmp(*words, "--args") == 0 && words[1]) again(atoi(words[1]));
        char *other = here(*words);
        g_ptr_array_add(mine, other ? other : g_strdup(*words));
    }
    g_ptr_array_add(mine, NULL);
    GSubprocess *process = real(self, (const gchar *const *) mine->pdata, error);
    g_ptr_array_unref(mine);
    return process;
}

gchar *g_build_filename(const gchar *first, ...) {
    GPtrArray *parts = g_ptr_array_new();
    va_list more;
    va_start(more, first);
    for (const gchar *part = first; part; part = va_arg(more, const gchar *)) g_ptr_array_add(parts, (gpointer) part);
    va_end(more);
    g_ptr_array_add(parts, NULL);
    char *path = g_build_filenamev((gchar **) parts->pdata), *other = here(path);
    g_ptr_array_unref(parts);
    if (other) g_free(path);
    return other ? other : path;
}

int access(const char *path, int how) {
    static int (*real)(const char *, int);
    if (!real) real = dlsym(RTLD_NEXT, "access");
    char *other = here(path);
    int result = real(other ? other : path, how);
    if (other) g_free(other);
    return result;
}

// Other programs get none of the AppImage's variables: they have libraries and plug-ins of their own.
gboolean g_app_info_launch_default_for_uri(const char *address, GAppLaunchContext *context, GError **error) {
    static gboolean (*real)(const char *, GAppLaunchContext *, GError **);
    if (!real) real = dlsym(RTLD_NEXT, "g_app_info_launch_default_for_uri");
    GAppLaunchContext *clean = context ? g_object_ref(context) : g_app_launch_context_new();
    for (char **one = before; one && *one; one++) {
        char *value = strchr(*one, '=');
        if (!**one) continue;
        if (!value) { g_app_launch_context_unsetenv(clean, *one); continue; }
        char *name = g_strndup(*one, value - *one);
        g_app_launch_context_setenv(clean, name, value + 1);
        g_free(name);
    }
    gboolean done = real(address, clean, error);
    g_object_unref(clean);
    return done;
}
