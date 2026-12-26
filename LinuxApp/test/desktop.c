// What the app asks of a Linux desktop (Desktop/Core/Sources/CIndiumDesktop/linux.c), against stand-ins on buses of its own
// (../scripts/desktop.sh). desktop PART [...]: each part is a process of its own, since most of it remembers.
#include "CIndiumDesktop.h"

#include <gio/gio.h>
#include <gtk/gtk.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failures;
#define CHECK(condition) do { if (!(condition)) { printf("  FAILED %s:%d: %s\n", __FILE__, __LINE__, #condition); failures++; } } while (0)

static void same(char *found, const char *wanted, int line) {
    if (g_strcmp0(found, wanted) != 0) {
        printf("  FAILED line %d: \"%s\", not \"%s\"\n", line, found ? found : "(null)", wanted ? wanted : "(null)");
        failures++;
    }
    free(found);
}
#define SAME(found, wanted) same(found, wanted, __LINE__)

static void proxies(void) {
    setenv("https_proxy", "http://one:8080", 1);
    setenv("http_proxy", "http://two:8080", 1);
    setenv("no_proxy", "localhost, .inner.test,*.other.test,exact.test", 1);
    SAME(indium_system_proxy("https://example.com/a"), "http://one:8080");
    SAME(indium_system_proxy("http://example.com/a"), "http://two:8080");
    SAME(indium_system_proxy("https://a.inner.test/"), "");
    SAME(indium_system_proxy("https://notinner.test/"), "http://one:8080");
    SAME(indium_system_proxy("https://a.other.test/"), "");
    SAME(indium_system_proxy("https://EXACT.test/"), "");
    SAME(indium_system_proxy("https://sub.exact.test/"), "");
    unsetenv("https_proxy");
    setenv("ALL_PROXY", "socks5h://three:1080", 1);
    SAME(indium_system_proxy("https://example.com/"), "socks5h://three:1080");
    unsetenv("ALL_PROXY");
    unsetenv("http_proxy");
    unsetenv("no_proxy");
    SAME(indium_system_proxy("https://example.com/"), "");
}

static void languages(void) {
    setenv("LC_ALL", "", 1);
    setenv("LANG", "zh_TW.UTF-8", 1);
    setenv("LANGUAGE", "zh_TW:en_US:sr_RS@latin", 1);
    char *all = indium_languages();
    printf("  %s\n", all);
    CHECK(g_str_has_prefix(all, "zh-TW,zh,en-US,en,sr-Latn-RS"));
    free(all);
}

static void folders(void) {
    char *folder = indium_downloads_folder();
    printf("  %s\n", folder);
    CHECK(g_str_has_suffix(folder, getenv("WANTED_DOWNLOADS")));
    free(folder);
    SAME(indium_media_type(".mp4"), "video/mp4");
    SAME(indium_media_type(".zip"), "application/zip");
    SAME(indium_media_type(".no-such-ending"), NULL);
}

static void secrets(const char *step) {
    char *path = g_build_filename(getenv("XDG_DATA_HOME"), "secret", NULL);
    const char text[] = "a secret \xe5\xaf\x86";
    size_t size = 0;
    if (strcmp(step, "write") == 0) {
        void *made = indium_protect(text, sizeof text, false, &size);
        CHECK(made != NULL && size == sizeof text + 28);
        CHECK(made != NULL && memmem(made, size, "secret", 6) == NULL);
        if (made != NULL)
            g_file_set_contents(path, made, (gssize) size, NULL);
        // The same text is not the same twice; what was changed is refused.
        size_t again = 0, length = 0;
        unsigned char *other = indium_protect(text, sizeof text, false, &again);
        CHECK(other != NULL && made != NULL && memcmp(made, other, size) != 0);
        if (other != NULL) {
            other[14] ^= 1;
            CHECK(indium_protect(other, again, true, &length) == NULL);
        }
        CHECK(indium_protect("short", 5, true, &length) == NULL);
        void *empty = indium_protect(NULL, 0, false, &length);
        CHECK(empty != NULL && length == 28);
    } else {
        char *made = NULL;
        gsize length = 0;
        CHECK(g_file_get_contents(path, &made, &length, NULL));
        char *read = made != NULL ? indium_protect(made, length, true, &size) : NULL;
        if (strcmp(step, "read") == 0)
            CHECK(read != NULL && size == sizeof text && memcmp(read, text, size) == 0);
        else
            CHECK(read == NULL);
    }
    char *file = g_build_filename(getenv("XDG_DATA_HOME"), "Indium", "key", NULL);
    CHECK((access(file, F_OK) == 0) == (getenv("KEY_IN_FILE") != NULL));
}

static void got(GtkClipboard *board, GtkSelectionData *data, gpointer place) {
    (void) board;
    int length = gtk_selection_data_get_length(data); // -1: not as this
    *(char **) place = length > 0 ? g_strndup((const char *) gtk_selection_data_get_data(data), (gsize) length) : g_strdup("");
}

/// What is on the clipboard as this; the answer may come at once.
static char *pasted(const char *kind) {
    char *found = NULL;
    gtk_clipboard_request_contents(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), gdk_atom_intern(kind, FALSE), got, &found);
    while (found == NULL) gtk_main_iteration();
    return found;
}

static void *copy_elsewhere(void *html) { indium_copy("<b>text</b>", html); return NULL; }

static void copies(void) {
    CHECK(gtk_init_check(NULL, NULL));
    for (int i = 0; i < 2; i++) {
        pthread_t thread;
        pthread_create(&thread, NULL, copy_elsewhere, i == 0 ? "<b>text</b>" : NULL);
        pthread_join(thread, NULL);
        for (int turn = 0; turn < 50; turn++) gtk_main_iteration_do(FALSE);
        SAME(pasted("UTF8_STRING"), "<b>text</b>");
        SAME(pasted("text/html"), i == 0 ? "<b>text</b>" : "");
    }
}

// The stand-in for logind, the session, the file manager and the notifications: writes what it is asked.
static const char *described =
    "<node><interface name='org.freedesktop.login1.Manager'><method name='Inhibit'><arg type='s'/><arg type='s'/><arg type='s'/><arg type='s'/>"
    "<arg type='h' direction='out'/></method><signal name='PrepareForSleep'><arg type='b'/></signal></interface>"
    "<interface name='org.gnome.SessionManager'><method name='Inhibit'><arg type='s'/><arg type='u'/><arg type='s'/><arg type='u'/><arg type='u' direction='out'/></method>"
    "<method name='Uninhibit'><arg type='u'/></method></interface>"
    "<interface name='org.freedesktop.FileManager1'><method name='ShowItems'><arg type='as'/><arg type='s'/></method></interface>"
    "<interface name='org.freedesktop.Notifications'><method name='Notify'><arg type='s'/><arg type='u'/><arg type='s'/><arg type='s'/><arg type='s'/><arg type='as'/>"
    "<arg type='a{sv}'/><arg type='i'/><arg type='u' direction='out'/></method>"
    "<signal name='ActivationToken'><arg type='u'/><arg type='s'/></signal><signal name='ActionInvoked'><arg type='u'/><arg type='s'/></signal></interface></node>";
static int pipes[2];

static gboolean is_released(GIOChannel *channel, GIOCondition condition, gpointer none) {
    (void) channel, (void) condition, (void) none;
    printf("released\n");
    return FALSE;
}

static void asked(GDBusConnection *bus, const char *sender, const char *path, const char *interface, const char *method, GVariant *values,
                  GDBusMethodInvocation *call, gpointer none) {
    (void) sender, (void) none;
    char *text = g_variant_print(values, FALSE);
    printf("%s.%s %s\n", interface, method, text);
    g_free(text);
    if (strcmp(interface, "org.freedesktop.login1.Manager") == 0) {
        CHECK(pipe(pipes) == 0);
        GUnixFDList *files = g_unix_fd_list_new();
        g_unix_fd_list_append(files, pipes[1], NULL);
        close(pipes[1]);
        g_io_add_watch(g_io_channel_unix_new(pipes[0]), G_IO_HUP, is_released, NULL);
        g_dbus_method_invocation_return_value_with_unix_fd_list(call, g_variant_new("(h)", 0), files);
        for (int i = 1; i >= 0; i--)
            g_dbus_connection_emit_signal(bus, NULL, path, interface, "PrepareForSleep", g_variant_new("(b)", i), NULL);
    } else if (strcmp(method, "Inhibit") == 0 || strcmp(method, "Notify") == 0) {
        g_dbus_method_invocation_return_value(call, g_variant_new("(u)", 7u));
        // The user clicks it at once.
        if (strcmp(method, "Notify") == 0)
            for (int i = 0; i < 2; i++)
                g_dbus_connection_emit_signal(bus, NULL, path, interface, i == 0 ? "ActivationToken" : "ActionInvoked", g_variant_new("(us)", 7u, i == 0 ? "token" : "default"), NULL);
    }
    else
        g_dbus_method_invocation_return_value(call, NULL);
}

static gboolean ends(gpointer loop) { g_main_loop_quit(loop); return FALSE; }

static void stand_in(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    static const GDBusInterfaceVTable table = {.method_call = asked};
    static const char *const names[][3] = {
        {"org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager"},
        {"org.gnome.SessionManager", "/org/gnome/SessionManager", "org.gnome.SessionManager"},
        {"org.freedesktop.FileManager1", "/org/freedesktop/FileManager1", "org.freedesktop.FileManager1"},
        {"org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications"}};
    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(described, NULL);
    for (int i = 0; i < 4; i++) {
        GDBusConnection *bus = g_bus_get_sync(i == 0 ? G_BUS_TYPE_SYSTEM : G_BUS_TYPE_SESSION, NULL, NULL);
        CHECK(g_dbus_connection_register_object(bus, names[i][1], g_dbus_node_info_lookup_interface(node, names[i][2]), &table, NULL, NULL, NULL) != 0);
        g_bus_own_name_on_connection(bus, names[i][0], G_BUS_NAME_OWNER_FLAGS_NONE, NULL, NULL, NULL, NULL);
    }
    GMainLoop *loop = g_main_loop_new(NULL, FALSE);
    g_timeout_add_seconds(5, ends, loop);
    g_main_loop_run(loop);
}

static volatile int woken;
static void woke(void) { woken++; }

static GString *heard;
static GMutex hearing;
static void hears(const char *what, const char *word) {
    g_mutex_lock(&hearing);
    g_string_append_printf(heard, "%s %s|", what, word);
    g_mutex_unlock(&hearing);
}
static void opens(const char *what) { hears("open", what); }
static void taps(const char *id) { hears("tap", id); }

static void shows(GDBusConnection *bus, const char *sender, const char *path, const char *interface, const char *signal, GVariant *values, gpointer none) {
    (void) bus, (void) sender, (void) path, (void) interface, (void) signal, (void) none;
    char *text = g_variant_print(values, FALSE);
    printf("  %s\n", text);
    g_free(text);
}

/// One program, whoever starts it; and what the desktop tells it.
static void runs(void) {
    heard = g_string_new(NULL);
    CHECK(indium_first("app", NULL, 0));
    CHECK(strcmp(g_get_prgname(), "org.hujk.indium") == 0);
    char *own = g_file_read_link("/proc/self/exe", NULL);
    // Before anybody listens, and after.
    for (int i = 0; i < 2; i++) {
        char *words[] = {own, "again", i == 0 ? "/etc/hostname" : "magnet:?xt=a&dn=b", NULL};
        int code = -1;
        CHECK(g_spawn_sync(NULL, words, NULL, 0, NULL, NULL, NULL, NULL, &code, NULL) && code == 0);
        if (i == 0)
            indium_listen(opens, taps);
    }
    // One with files of its own is another program.
    char *other[] = {own, "again", "-5381", NULL};
    int code = 0;
    CHECK(g_spawn_sync(NULL, other, NULL, 0, NULL, NULL, NULL, NULL, &code, NULL) && code != 0);
    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    g_dbus_connection_signal_subscribe(bus, NULL, "com.canonical.Unity.LauncherEntry", "Update", NULL, NULL, G_DBUS_SIGNAL_FLAGS_NONE, shows, NULL, NULL);
    indium_progress(42, true);
    indium_progress(-1, false);
    indium_notify("A <title>", "Done & well", "the-task");
    for (int i = 0; i < 100; i++) {
        g_main_context_iteration(NULL, FALSE);
        usleep(10000);
    }
    printf("  %s\n", heard->str);
    CHECK(strcmp(heard->str, "open |open file:///etc/hostname|open |open magnet:?xt=a&dn=b|tap the-task|") == 0);
}

static void asks(void) {
    indium_on_wake(woke);
    usleep(300000);
    indium_stay_awake(true);
    indium_stay_awake(true);
    usleep(300000);
    CHECK(woken == 1);
    indium_stay_awake(false);
    const char *files[] = {"/tmp/a b", "/tmp/c#d"};
    CHECK(indium_reveal(files, 2));
    indium_complain("It went wrong");
}

int main(int count, char **words) {
    const char *part = count > 1 ? words[1] : "";
    if (strcmp(part, "proxies") == 0) proxies();
    else if (strcmp(part, "languages") == 0) languages();
    else if (strcmp(part, "folders") == 0) folders();
    else if (strcmp(part, "secrets") == 0 && count > 2) secrets(words[2]);
    else if (strcmp(part, "copies") == 0) copies();
    else if (strcmp(part, "stand-in") == 0) { stand_in(); return failures != 0; }
    else if (strcmp(part, "asks") == 0) asks();
    else if (strcmp(part, "runs") == 0) runs();
    // A second start of the program; with a number, of one that has files of its own.
    else if (strcmp(part, "again") == 0 && words[2][0] == '-') return indium_first(words[2], NULL, 0);
    else if (strcmp(part, "again") == 0) return indium_first("app", (const char *const *) words + 2, 1);
    else failures++;
    printf("%s %s %s\n", failures == 0 ? "ok    " : "FAILED", part, count > 2 ? words[2] : "");
    return failures != 0;
}
