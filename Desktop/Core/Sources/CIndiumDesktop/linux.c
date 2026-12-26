#ifdef __linux__
#include "CIndiumDesktop.h"

#include <fcntl.h>
#include <gdk/gdkwayland.h>
#include <gio/gio.h>
#include <gio/gunixfdlist.h>
#include <gtk/gtk.h>
#include <libsecret/secret.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <pthread.h>
#include <semaphore.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// The desktop is asked over D-Bus and through GIO, which knows what the user chose (xdg). None of it waits for a window.

static char *taken(char *text) {
    char *copy = text != NULL ? strdup(text) : NULL;
    g_free(text);
    return copy;
}

static char *address_of(const char *what) { return what[0] == '/' ? g_filename_to_uri(what, NULL, NULL) : g_strdup(what); }

bool indium_open(const char *what) {
    char *address = address_of(what);
    bool done = address != NULL && g_app_info_launch_default_for_uri(address, NULL, NULL);
    g_free(address);
    return done;
}

bool indium_reveal(const char *const *files, int count) {
    if (count <= 0)
        return false;
    GVariantBuilder list;
    g_variant_builder_init(&list, G_VARIANT_TYPE("as"));
    for (int i = 0; i < count; i++) {
        char *address = address_of(files[i]);
        if (address != NULL)
            g_variant_builder_add(&list, "s", address);
        g_free(address);
    }
    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    GVariant *arguments = g_variant_ref_sink(g_variant_new("(ass)", &list, ""));
    GVariant *answer = bus == NULL ? NULL : g_dbus_connection_call_sync(bus, "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1", "org.freedesktop.FileManager1",
                                                                       "ShowItems", arguments, NULL, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL);
    g_variant_unref(arguments);
    g_clear_object(&bus);
    if (answer != NULL) {
        g_variant_unref(answer);
        return true;
    }
    // Not every file manager can pick files: the folder, at least.
    char *folder = g_path_get_dirname(files[0]);
    bool done = indium_open(folder);
    g_free(folder);
    return done;
}

// The window to pick files is GTK's, on the thread that has the windows; whoever asked waits.
struct picking { const char *start, *endings; GString *paths; sem_t done; };

static void picked(GtkNativeDialog *dialog, int answer, gpointer context) {
    struct picking *picking = context;
    GSList *files = answer == GTK_RESPONSE_ACCEPT ? gtk_file_chooser_get_filenames(GTK_FILE_CHOOSER(dialog)) : NULL;
    for (GSList *at = files; at != NULL; at = at->next)
        g_string_append_printf(picking->paths, "%s\n", (const char *) at->data);
    g_slist_free_full(files, g_free);
    g_object_unref(dialog);
    sem_post(&picking->done);
}

static gboolean pick_now(gpointer context) {
    struct picking *picking = context;
    // Over the app's window, where the user is.
    GtkWindow *front = NULL;
    GList *windows = gtk_window_list_toplevels();
    for (GList *at = windows; at != NULL && front == NULL; at = at->next)
        if (gtk_window_is_active(at->data))
            front = at->data;
    g_list_free(windows);
    GtkFileChooserNative *dialog = gtk_file_chooser_native_new(NULL, front, picking->endings != NULL ? GTK_FILE_CHOOSER_ACTION_OPEN : GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER, NULL, NULL);
    GtkFileChooser *chooser = GTK_FILE_CHOOSER(dialog);
    gtk_file_chooser_set_select_multiple(chooser, picking->endings != NULL);
    gtk_file_chooser_set_create_folders(chooser, TRUE);
    if (picking->start != NULL)
        gtk_file_chooser_set_current_folder(chooser, picking->start);
    if (picking->endings != NULL) {
        GtkFileFilter *filter = gtk_file_filter_new();
        gtk_file_filter_set_name(filter, picking->endings);
        char **patterns = g_strsplit(picking->endings, ";", -1);
        for (char **at = patterns; *at != NULL; at++) {
            char *large = g_ascii_strup(*at, -1);
            gtk_file_filter_add_pattern(filter, *at);
            gtk_file_filter_add_pattern(filter, large);
            g_free(large);
        }
        g_strfreev(patterns);
        gtk_file_chooser_add_filter(chooser, filter);
    }
    g_signal_connect(dialog, "response", G_CALLBACK(picked), picking);
    gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(dialog), TRUE);
    gtk_native_dialog_show(GTK_NATIVE_DIALOG(dialog));
    return G_SOURCE_REMOVE;
}

char *indium_pick(const char *start, const char *endings) {
    struct picking picking = {.start = start, .endings = endings, .paths = g_string_new(NULL)};
    sem_init(&picking.done, 0, 0);
    g_idle_add(pick_now, &picking);
    while (sem_wait(&picking.done) != 0) {}
    sem_destroy(&picking.done);
    if (picking.paths->len == 0) {
        g_string_free(picking.paths, TRUE);
        return NULL;
    }
    return taken(g_string_free(picking.paths, FALSE));
}

// The clipboard is GTK's, on the thread that has the windows.
struct copied { char *text, *html; };
enum { AS_TEXT, AS_HTML };

static void give_copied(GtkClipboard *board, GtkSelectionData *data, guint kind, gpointer context) {
    (void) board;
    struct copied *copied = context;
    if (kind == AS_HTML)
        gtk_selection_data_set(data, gtk_selection_data_get_target(data), 8, (const guchar *) copied->html, (gint) strlen(copied->html));
    else
        gtk_selection_data_set_text(data, copied->text, -1);
}

static void drop_copied(GtkClipboard *board, gpointer context) {
    (void) board;
    struct copied *copied = context;
    g_free(copied->text);
    g_free(copied->html);
    g_free(copied);
}

static gboolean copy_now(gpointer context) {
    struct copied *copied = context;
    if (gdk_display_get_default() == NULL) {
        drop_copied(NULL, copied);
        return G_SOURCE_REMOVE;
    }
    GtkTargetList *list = gtk_target_list_new(NULL, 0);
    if (copied->html != NULL)
        gtk_target_list_add(list, gdk_atom_intern_static_string("text/html"), 0, AS_HTML);
    gtk_target_list_add_text_targets(list, AS_TEXT);
    int count = 0;
    GtkTargetEntry *kinds = gtk_target_table_new_from_list(list, &count);
    GtkClipboard *board = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
    if (gtk_clipboard_set_with_data(board, kinds, (guint) count, give_copied, drop_copied, copied))
        gtk_clipboard_set_can_store(board, NULL, 0); // it stays when the app ends
    else
        drop_copied(NULL, copied);
    gtk_target_table_free(kinds, count);
    gtk_target_list_unref(list);
    return G_SOURCE_REMOVE;
}

bool indium_copy(const char *text, const char *html) {
    struct copied *copied = g_new0(struct copied, 1);
    copied->text = g_strdup(text);
    copied->html = g_strdup(html);
    g_idle_add(copy_now, copied);
    return true;
}

char *indium_downloads_folder(void) {
    const char *folder = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
    // Without a setting it is the home folder itself, which is no place for downloads.
    if (folder != NULL && strcmp(folder, g_get_home_dir()) != 0)
        return strdup(folder);
    return taken(g_build_filename(g_get_home_dir(), "Downloads", NULL));
}

char *indium_media_type(const char *ending) {
    char *name = g_strconcat("a", ending, NULL);
    gboolean is_uncertain = TRUE;
    char *kind = g_content_type_guess(name, NULL, 0, &is_uncertain);
    char *type = kind != NULL && !g_content_type_is_unknown(kind) ? g_content_type_get_mime_type(kind) : NULL;
    g_free(kind);
    g_free(name);
    return taken(type);
}

static const char *variable(const char *small, const char *large) {
    const char *value = getenv(small);
    if (value == NULL || value[0] == 0)
        value = getenv(large);
    return value != NULL && value[0] != 0 ? value : NULL;
}

/// `no_proxy`: names and what is under them, "*" for all.
static bool goes_directly(const char *host) {
    const char *list = variable("no_proxy", "NO_PROXY");
    if (list == NULL || host == NULL)
        return false;
    char **names = g_strsplit_set(list, ", ", -1);
    bool found = false;
    for (char **at = names; *at != NULL && !found; at++) {
        const char *name = (*at)[0] == '*' && (*at)[1] == '.' ? *at + 2 : (*at)[0] == '.' ? *at + 1 : *at;
        size_t size = strlen(name), all = strlen(host);
        if (size == 0)
            continue;
        found = strcmp(name, "*") == 0 || (all >= size && g_ascii_strcasecmp(host + all - size, name) == 0 && (all == size || host[all - size - 1] == '.'));
    }
    g_strfreev(names);
    return found;
}

char *indium_system_proxy(const char *url) {
    // What the user set for programs like this one comes first.
    GUri *parts = g_uri_parse(url, G_URI_FLAGS_NONE, NULL);
    const char *host = parts != NULL ? g_uri_get_host(parts) : NULL;
    const char *mine = NULL;
    if (parts != NULL && strcmp(g_uri_get_scheme(parts), "https") == 0)
        mine = variable("https_proxy", "HTTPS_PROXY");
    else if (parts != NULL)
        mine = getenv("http_proxy"); // only small: elsewhere it may be a request's header (CGI)
    if (mine == NULL || mine[0] == 0)
        mine = variable("all_proxy", "ALL_PROXY");
    char *answer = NULL;
    if (mine != NULL)
        answer = strdup(goes_directly(host) ? "" : mine);
    if (parts != NULL)
        g_uri_unref(parts);
    if (answer != NULL)
        return answer;
    // Else the desktop's settings.
    char **found = g_proxy_resolver_lookup(g_proxy_resolver_get_default(), url, NULL, NULL);
    const char *first = found != NULL ? found[0] : NULL;
    if (first == NULL || g_str_has_prefix(first, "direct:"))
        answer = strdup("");
    else if (g_str_has_prefix(first, "socks://"))
        answer = taken(g_strconcat("socks5h://", first + 8, NULL));
    else if (g_str_has_prefix(first, "socks5://"))
        answer = taken(g_strconcat("socks5h://", first + 9, NULL)); // names are the proxy's to look up
    else
        answer = strdup(first);
    g_strfreev(found);
    return answer;
}

char *indium_languages(void) {
    GString *all = g_string_new(NULL);
    for (const char *const *at = g_get_language_names(); *at != NULL; at++) {
        // "zh_TW.UTF-8", "zh_TW", "zh", "sr_RS@latin", "C"
        if (strcmp(*at, "C") == 0 || strcmp(*at, "POSIX") == 0 || strchr(*at, '.') != NULL)
            continue;
        const char *variant = strchr(*at, '@');
        char *name = g_strndup(*at, variant != NULL ? (gsize) (variant - *at) : strlen(*at));
        char *region = strchr(name, '_');
        if (region != NULL)
            *region++ = 0;
        const char *script = variant == NULL ? NULL : strcmp(variant, "@latin") == 0 ? "Latn" : strcmp(variant, "@cyrillic") == 0 ? "Cyrl" : NULL;
        if (all->len > 0)
            g_string_append_c(all, ',');
        g_string_append(all, name);
        if (script != NULL)
            g_string_append_printf(all, "-%s", script);
        if (region != NULL)
            g_string_append_printf(all, "-%s", region);
        g_free(name);
    }
    return taken(g_string_free(all, FALSE));
}

// Two ask for it: logind for the computer, and the desktop's session, which has its own clock for falling asleep.
static int awake = -1;
static guint32 awake_session;

void indium_stay_awake(bool on) {
    if (!on) {
        if (awake >= 0)
            close(awake);
        awake = -1;
        if (awake_session != 0) {
            GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
            if (bus != NULL)
                g_dbus_connection_call(bus, "org.gnome.SessionManager", "/org/gnome/SessionManager", "org.gnome.SessionManager", "Uninhibit",
                                       g_variant_new("(u)", awake_session), NULL, G_DBUS_CALL_FLAGS_NO_AUTO_START, 1000, NULL, NULL, NULL);
            g_clear_object(&bus);
        }
        awake_session = 0;
        return;
    }
    if (awake < 0) {
        GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, NULL, NULL);
        GUnixFDList *files = NULL;
        GVariant *answer = bus == NULL ? NULL : g_dbus_connection_call_with_unix_fd_list_sync(
            bus, "org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "Inhibit",
            g_variant_new("(ssss)", "idle", "Indium", "Downloading", "block"), G_VARIANT_TYPE("(h)"), G_DBUS_CALL_FLAGS_NONE, 2000, NULL, &files, NULL, NULL);
        if (answer != NULL) {
            gint32 at = -1;
            g_variant_get(answer, "(h)", &at);
            if (files != NULL)
                awake = g_unix_fd_list_get(files, at, NULL);
            g_variant_unref(answer);
        }
        g_clear_object(&files);
        g_clear_object(&bus);
    }
    if (awake_session == 0) {
        GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
        // 4: the session may not fall asleep. (KDE's answers to the same name.)
        GVariant *answer = bus == NULL ? NULL : g_dbus_connection_call_sync(
            bus, "org.gnome.SessionManager", "/org/gnome/SessionManager", "org.gnome.SessionManager", "Inhibit",
            g_variant_new("(susu)", "org.hujk.indium", 0u, "Downloading", 4u), G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 2000, NULL, NULL);
        if (answer != NULL) {
            g_variant_get(answer, "(u)", &awake_session);
            g_variant_unref(answer);
        }
        g_clear_object(&bus);
    }
}

static void (*on_wake)(void);

static void sleeps_or_wakes(GDBusConnection *bus, const char *sender, const char *path, const char *interface, const char *signal, GVariant *values, gpointer context) {
    (void) bus, (void) sender, (void) path, (void) interface, (void) signal, (void) context;
    gboolean is_going_to_sleep = TRUE;
    g_variant_get(values, "(b)", &is_going_to_sleep);
    if (!is_going_to_sleep)
        on_wake();
}

static void *listen_for_waking(void *unused) {
    (void) unused;
    // A loop of its own: the windows' may not be there yet, or any more.
    GMainContext *context = g_main_context_new();
    g_main_context_push_thread_default(context);
    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, NULL, NULL);
    if (bus != NULL) {
        g_dbus_connection_signal_subscribe(bus, "org.freedesktop.login1", "org.freedesktop.login1.Manager", "PrepareForSleep", "/org/freedesktop/login1", NULL,
                                           G_DBUS_SIGNAL_FLAGS_NONE, sleeps_or_wakes, NULL, NULL);
        g_main_loop_run(g_main_loop_new(context, FALSE));
    }
    return NULL;
}

void indium_on_wake(void (*woke)(void)) {
    on_wake = woke;
    pthread_t thread;
    if (pthread_create(&thread, NULL, listen_for_waking, NULL) == 0)
        pthread_detach(thread);
}

// MARK: Secrets. The user's keyring has one key; what is encrypted with it is in files.

enum { KEY = 32, NONCE = 12, TAG = 16 };

static const SecretSchema *schema(void) {
    static const SecretSchema schema = {.name = "org.hujk.indium.key", .flags = SECRET_SCHEMA_NONE, .attributes = {{"use", SECRET_SCHEMA_ATTRIBUTE_STRING}}};
    return &schema;
}

/// Where there is no keyring: a file only this user can read.
static bool key_from_file(unsigned char *key) {
    char *path = g_build_filename(g_get_user_data_dir(), "Indium", "key", NULL), *folder = g_path_get_dirname(path);
    g_mkdir_with_parents(folder, 0700);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    bool done = fd >= 0 && read(fd, key, KEY) == KEY;
    if (fd < 0 && RAND_bytes(key, KEY) == 1) {
        fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        done = fd >= 0 && write(fd, key, KEY) == KEY && fsync(fd) == 0;
        if (fd >= 0 && !done)
            unlink(path);
    }
    if (fd >= 0)
        close(fd);
    g_free(folder);
    g_free(path);
    return done;
}

/// The keyring's key, made when it has none. Returns whether there is no keyring to have one; `is_known` stays false, too, when it
/// has one and does not give it (the user did not unlock it): a new one would make everything encrypted with it unreadable.
static bool from_keyring(unsigned char *key, bool *is_known) {
    SecretService *service = secret_service_get_sync(SECRET_SERVICE_OPEN_SESSION, NULL, NULL);
    if (service == NULL)
        return true;
    GHashTable *use = secret_attributes_build(schema(), "use", "settings", NULL);
    GError *error = NULL;
    GList *items = secret_service_search_sync(service, schema(), use, SECRET_SEARCH_ALL | SECRET_SEARCH_UNLOCK | SECRET_SEARCH_LOAD_SECRETS, NULL, &error);
    bool is_missing = false;
    if (error != NULL)
        is_missing = error->domain != SECRET_ERROR;
    else if (items != NULL) {
        SecretValue *value = secret_item_get_secret(items->data);
        gsize size = 0;
        guchar *bytes = value != NULL && secret_value_get_text(value) != NULL ? g_base64_decode(secret_value_get_text(value), &size) : NULL;
        if (bytes != NULL && size == KEY) {
            memcpy(key, bytes, KEY);
            *is_known = true;
        }
        g_free(bytes);
        if (value != NULL)
            secret_value_unref(value);
    } else if (RAND_bytes(key, KEY) == 1) {
        char *made = g_base64_encode(key, KEY);
        *is_known = secret_password_store_sync(schema(), SECRET_COLLECTION_DEFAULT, "Indium", made, NULL, NULL, "use", "settings", NULL);
        g_free(made);
        is_missing = !*is_known;
    }
    g_clear_error(&error);
    g_list_free_full(items, g_object_unref);
    g_hash_table_unref(use);
    g_object_unref(service);
    return is_missing;
}

static bool find_key(unsigned char *key) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static unsigned char known[KEY];
    static bool is_known;
    pthread_mutex_lock(&lock);
    if (!is_known) {
        // A key in a file stays the key: a keyring that is there today may not have been when it was made.
        char *path = g_build_filename(g_get_user_data_dir(), "Indium", "key", NULL);
        bool has_file = access(path, F_OK) == 0;
        g_free(path);
        // No keyring at all, or none that keeps something.
        if (has_file || from_keyring(known, &is_known))
            is_known = key_from_file(known);
    }
    if (is_known)
        memcpy(key, known, KEY);
    pthread_mutex_unlock(&lock);
    return is_known;
}

void *indium_protect(const void *data, size_t size, bool decrypt, size_t *made) {
    unsigned char key[KEY];
    if (size > INT32_MAX - 64 || (decrypt && size < NONCE + TAG) || !find_key(key))
        return NULL;
    size_t length = decrypt ? size - NONCE - TAG : size + NONCE + TAG;
    unsigned char *out = malloc(length + 1);
    EVP_CIPHER_CTX *cipher = EVP_CIPHER_CTX_new();
    int count = 0, rest = 0;
    bool done = false;
    if (out != NULL && cipher != NULL) {
        // The nonce, what is encrypted, the tag.
        if (decrypt) {
            const unsigned char *in = data;
            done = EVP_DecryptInit_ex(cipher, EVP_aes_256_gcm(), NULL, key, in) == 1
                && EVP_DecryptUpdate(cipher, out, &count, in + NONCE, (int) length) == 1
                && EVP_CIPHER_CTX_ctrl(cipher, EVP_CTRL_GCM_SET_TAG, TAG, (void *) (in + NONCE + length)) == 1
                && EVP_DecryptFinal_ex(cipher, out + count, &rest) == 1;
        } else {
            done = RAND_bytes(out, NONCE) == 1 && EVP_EncryptInit_ex(cipher, EVP_aes_256_gcm(), NULL, key, out) == 1
                && EVP_EncryptUpdate(cipher, out + NONCE, &count, data != NULL ? data : (const void *) "", (int) size) == 1
                && EVP_EncryptFinal_ex(cipher, out + NONCE + count, &rest) == 1
                && EVP_CIPHER_CTX_ctrl(cipher, EVP_CTRL_GCM_GET_TAG, TAG, out + NONCE + size) == 1;
        }
    }
    EVP_CIPHER_CTX_free(cipher);
    OPENSSL_cleanse(key, sizeof key);
    if (!done) {
        free(out);
        return NULL;
    }
    *made = length;
    return out;
}

// MARK: One program, and what the desktop says to it

/// Also what the desktop's file for the app is called (LinuxApp/desktop), and what its windows say they belong to.
#define APP "org.hujk.indium"

static struct {
    GDBusConnection *bus;  // NULL: there is none
    GMainContext *context; // of the thread that answers
    char *name, *path;
    GMutex lock;
    void (*open)(const char *what);
    void (*tap)(const char *id);
    GPtrArray *early;  // what came before anybody listened
    GHashTable *notes; // the desktop's number of a notification, and the app's word for it
    char *token;       // the desktop's permission to come to the front
} desk;

static void came(const char *what) {
    g_mutex_lock(&desk.lock);
    void (*open)(const char *) = desk.open;
    if (open == NULL)
        g_ptr_array_add(desk.early, g_strdup(what));
    g_mutex_unlock(&desk.lock);
    if (open != NULL)
        open(what);
}

static void may_come(const char *token) {
    g_mutex_lock(&desk.lock);
    g_free(desk.token);
    desk.token = token != NULL && token[0] != 0 ? g_strdup(token) : NULL;
    g_mutex_unlock(&desk.lock);
}

static const char application[] = "<node><interface name='org.freedesktop.Application'>"
    "<method name='Activate'><arg type='a{sv}' direction='in'/></method>"
    "<method name='Open'><arg type='as' direction='in'/><arg type='a{sv}' direction='in'/></method>"
    "<method name='ActivateAction'><arg type='s' direction='in'/><arg type='av' direction='in'/><arg type='a{sv}' direction='in'/></method>"
    "</interface></node>";

/// Another start of the program, or the desktop itself.
static void asked(GDBusConnection *bus, const char *sender, const char *path, const char *interface, const char *method, GVariant *values, GDBusMethodInvocation *call, gpointer context) {
    (void) bus, (void) sender, (void) path, (void) interface, (void) context;
    GVariant *about = g_variant_get_child_value(values, g_variant_n_children(values) - 1);
    const char *token = NULL;
    if (g_variant_lookup(about, "activation-token", "&s", &token) || g_variant_lookup(about, "desktop-startup-id", "&s", &token))
        may_come(token);
    came("");
    if (strcmp(method, "Open") == 0) {
        const char **all = NULL;
        g_variant_get(values, "(^a&s@a{sv})", &all, NULL);
        for (int i = 0; all[i] != NULL; i++)
            came(all[i]);
        g_free(all);
    }
    g_variant_unref(about);
    g_dbus_method_invocation_return_value(call, NULL);
}

static void about_note(GDBusConnection *bus, const char *sender, const char *path, const char *interface, const char *signal, GVariant *values, gpointer context) {
    (void) bus, (void) sender, (void) path, (void) interface, (void) context;
    guint32 number = 0;
    const char *word = NULL;
    if (strcmp(signal, "NotificationClosed") == 0) {
        g_variant_get(values, "(uu)", &number, NULL);
        g_hash_table_remove(desk.notes, GUINT_TO_POINTER(number));
        return;
    }
    g_variant_get(values, "(u&s)", &number, &word);
    const char *id = g_hash_table_lookup(desk.notes, GUINT_TO_POINTER(number));
    if (id == NULL)
        return;
    if (strcmp(signal, "ActivationToken") == 0)
        may_come(word);
    else if (desk.tap != NULL)
        desk.tap(id);
}

typedef struct { const char *const *what; int count; bool isFirst, isKnown; GMutex lock; GCond known; } Start;

/// To the one that runs.
static void hand_over(const Start *start) {
    GVariantBuilder about, all;
    g_variant_builder_init(&about, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_init(&all, G_VARIANT_TYPE("as"));
    const char *token = g_getenv("XDG_ACTIVATION_TOKEN"), *id = g_getenv("DESKTOP_STARTUP_ID");
    if (token != NULL)
        g_variant_builder_add(&about, "{sv}", "activation-token", g_variant_new_string(token));
    if (id != NULL)
        g_variant_builder_add(&about, "{sv}", "desktop-startup-id", g_variant_new_string(id));
    for (int i = 0; i < start->count; i++) {
        // A file's name is one in the folder this one was started in.
        char *file = g_file_test(start->what[i], G_FILE_TEST_EXISTS) ? g_canonicalize_filename(start->what[i], NULL) : NULL, *address = file != NULL ? g_filename_to_uri(file, NULL, NULL) : NULL;
        g_variant_builder_add(&all, "s", address != NULL ? address : start->what[i]);
        g_free(address);
        g_free(file);
    }
    GVariant *values = start->count > 0 ? g_variant_new("(asa{sv})", &all, &about) : g_variant_new("(a{sv})", &about);
    if (start->count == 0)
        g_variant_builder_clear(&all);
    GVariant *answer = g_dbus_connection_call_sync(desk.bus, desk.name, desk.path, "org.freedesktop.Application", start->count > 0 ? "Open" : "Activate", values, NULL, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL);
    if (answer != NULL)
        g_variant_unref(answer);
}

static gpointer answer_desktop(gpointer given) {
    Start *start = given;
    desk.context = g_main_context_new();
    g_main_context_push_thread_default(desk.context);
    bool isFirst = true;
    desk.bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (desk.bus != NULL) {
        g_dbus_connection_set_exit_on_close(desk.bus, FALSE);
        static const GDBusInterfaceVTable table = {asked, NULL, NULL, {0}};
        GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(application, NULL);
        g_dbus_connection_register_object(desk.bus, desk.path, node->interfaces[0], &table, NULL, NULL, NULL);
        static const char *const signals[] = {"ActionInvoked", "ActivationToken", "NotificationClosed"};
        for (int i = 0; i < 3; i++)
            g_dbus_connection_signal_subscribe(desk.bus, "org.freedesktop.Notifications", "org.freedesktop.Notifications", signals[i], "/org/freedesktop/Notifications", NULL, G_DBUS_SIGNAL_FLAGS_NONE, about_note, NULL, NULL);
        // 4: it does not wait for the name. 3: somebody has it.
        GVariant *answer = g_dbus_connection_call_sync(desk.bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName", g_variant_new("(su)", desk.name, 4u), G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL);
        guint32 result = 1;
        if (answer != NULL) {
            g_variant_get(answer, "(u)", &result);
            g_variant_unref(answer);
        }
        isFirst = result != 3;
        if (!isFirst)
            hand_over(start);
    }
    g_mutex_lock(&start->lock);
    start->isFirst = isFirst;
    start->isKnown = true;
    g_cond_signal(&start->known);
    g_mutex_unlock(&start->lock);
    if (isFirst && desk.bus != NULL)
        g_main_loop_run(g_main_loop_new(desk.context, FALSE));
    return NULL;
}

bool indium_first(const char *name, const char *const *what, int count) {
    g_set_prgname(APP);
    g_set_application_name("Indium");
    desk.name = strcmp(name, "app") == 0 ? g_strdup(APP) : g_strdup_printf(APP ".own%s", name);
    desk.path = g_strdup_printf("/%s", desk.name);
    // As the desktop makes one from the other.
    g_strdelimit(desk.path, ".", '/');
    g_strdelimit(desk.path, "-", '_');
    desk.early = g_ptr_array_new_with_free_func(g_free);
    desk.notes = g_hash_table_new_full(NULL, NULL, NULL, g_free);
    Start start = {.what = what, .count = count};
    g_mutex_init(&start.lock);
    g_cond_init(&start.known);
    g_thread_unref(g_thread_new("indium-desktop", answer_desktop, &start));
    g_mutex_lock(&start.lock);
    while (!start.isKnown)
        g_cond_wait(&start.known, &start.lock);
    g_mutex_unlock(&start.lock);
    return start.isFirst;
}

void indium_listen(void (*open)(const char *what), void (*tap)(const char *id)) {
    g_mutex_lock(&desk.lock);
    desk.open = open;
    desk.tap = tap;
    GPtrArray *early = desk.early;
    desk.early = NULL;
    g_mutex_unlock(&desk.lock);
    for (guint i = 0; early != NULL && i < early->len; i++)
        open(early->pdata[i]);
    if (early != NULL)
        g_ptr_array_unref(early);
}

typedef struct { char *title, *text, *id; } Note;

static gboolean notify_now(gpointer given) {
    Note *note = given;
    GVariantBuilder acts, hints;
    g_variant_builder_init(&acts, G_VARIANT_TYPE("as"));
    // A click on it as a whole; the word is not shown.
    g_variant_builder_add(&acts, "s", "default");
    g_variant_builder_add(&acts, "s", "Indium");
    g_variant_builder_init(&hints, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_add(&hints, "{sv}", "desktop-entry", g_variant_new_string(APP));
    // Some desktops read it as markup.
    char *text = g_markup_escape_text(note->text, -1);
    GVariant *answer = g_dbus_connection_call_sync(desk.bus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify",
        g_variant_new("(susssasa{sv}i)", "Indium", 0u, APP, note->title, text, &acts, &hints, -1), G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL);
    g_free(text);
    if (answer != NULL) {
        guint32 number = 0;
        g_variant_get(answer, "(u)", &number);
        g_hash_table_insert(desk.notes, GUINT_TO_POINTER(number), g_strdup(note->id));
        g_variant_unref(answer);
    }
    return G_SOURCE_REMOVE;
}

static void drop_note(gpointer given) {
    Note *note = given;
    g_free(note->title);
    g_free(note->text);
    g_free(note->id);
    g_free(note);
}

void indium_notify(const char *title, const char *text, const char *id) {
    if (desk.bus == NULL)
        return;
    Note *note = g_new(Note, 1);
    *note = (Note) {g_strdup(title), g_strdup(text), g_strdup(id)};
    g_main_context_invoke_full(desk.context, G_PRIORITY_DEFAULT, notify_now, note, drop_note);
}

/// The docks of Ubuntu and KDE listen to this.
void indium_progress(int percent, bool waits) {
    if (desk.bus == NULL)
        return;
    GVariantBuilder values;
    g_variant_builder_init(&values, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_add(&values, "{sv}", "progress", g_variant_new_double(percent < 0 ? 0 : percent / 100.0));
    g_variant_builder_add(&values, "{sv}", "progress-visible", g_variant_new_boolean(percent >= 0));
    g_variant_builder_add(&values, "{sv}", "urgent", g_variant_new_boolean(waits));
    g_dbus_connection_emit_signal(desk.bus, NULL, "/com/canonical/unity/launcherentry/1", "com.canonical.Unity.LauncherEntry", "Update", g_variant_new("(sa{sv})", "application://" APP ".desktop", &values), NULL);
}

static gboolean front_now(gpointer title) {
    g_mutex_lock(&desk.lock);
    char *token = desk.token;
    desk.token = NULL;
    g_mutex_unlock(&desk.lock);
    GList *all = gtk_window_list_toplevels();
    for (GList *each = all; each != NULL; each = each->next) {
        const char *own = gtk_window_get_title(each->data);
        if (own == NULL || strcmp(own, title) != 0 || !gtk_widget_get_visible(each->data))
            continue;
#ifdef GDK_WINDOWING_WAYLAND
        if (token != NULL && GDK_IS_WAYLAND_DISPLAY(gtk_widget_get_display(each->data)))
            gdk_wayland_display_set_startup_notification_id(gtk_widget_get_display(each->data), token);
#endif
        if (token != NULL)
            gtk_window_set_startup_id(each->data, token);
        gtk_window_present(each->data);
        break;
    }
    g_list_free(all);
    g_free(token);
    return G_SOURCE_REMOVE;
}

void indium_front(const char *title) { g_idle_add_full(G_PRIORITY_DEFAULT, front_now, g_strdup(title), g_free); }

void indium_complain(const char *text) {
    fprintf(stderr, "%s\n", text);
    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (bus == NULL)
        return;
    GVariant *answer = g_dbus_connection_call_sync(
        bus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify",
        g_variant_new("(susssasa{sv}i)", "Indium", 0u, "dialog-error", "Indium", text, NULL, NULL, -1), NULL, G_DBUS_CALL_FLAGS_NONE, 2000, NULL, NULL);
    if (answer != NULL)
        g_variant_unref(answer);
    g_object_unref(bus);
}
#endif
