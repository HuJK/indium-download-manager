#define _GNU_SOURCE // dlfcn.h: RTLD_NEXT
#include "CWebKitSupport.h"

#include <X11/extensions/shape.h>
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <gdk/gdkx.h>
#include <math.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// ==== The processes that WebKit starts ====

/// WebKit hands over all that is open in the app. Its pages would be on the network, which they are kept from, by the app's connections; and
/// who is at the other end of one would never hear that the app has closed it. What WebKit means to hand over are pipes, sockets inside of
/// this computer and files in memory.
static void keep_what_is_the_apps(void) {
    DIR *all = opendir("/proc/self/fd");
    if (all == NULL)
        return;
    for (struct dirent *one; (one = readdir(all)) != NULL;) {
        int fd = atoi(one->d_name), flags;
        struct stat what;
        if (fd <= STDERR_FILENO || (flags = fcntl(fd, F_GETFD)) < 0 || (flags & FD_CLOEXEC) != 0 || fstat(fd, &what) != 0)
            continue;
        bool is_ours = false;
        if (S_ISSOCK(what.st_mode)) {
            struct sockaddr_storage address = {0};
            socklen_t size = sizeof address;
            is_ours = getsockname(fd, (struct sockaddr *) &address, &size) == 0 && (address.ss_family == AF_INET || address.ss_family == AF_INET6);
        } else if (S_ISREG(what.st_mode) || S_ISDIR(what.st_mode)) {
            char path[16] = "";
            is_ours = readlinkat(dirfd(all), one->d_name, path, sizeof path - 1) < 0 || (strncmp(path, "/memfd:", 7) != 0 && strncmp(path, "/dmabuf:", 8) != 0);
        }
        if (is_ours)
            fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
    closedir(all);
}

/// GLib's, by which WebKit starts all of them: the program's own is found before the library's.
GSubprocess *g_subprocess_launcher_spawnv(GSubprocessLauncher *launcher, const gchar *const *words, GError **error) {
    static GSubprocess *(*spawn)(GSubprocessLauncher *, const gchar *const *, GError **);
    if (spawn == NULL)
        spawn = (GSubprocess * (*) (GSubprocessLauncher *, const gchar *const *, GError **) ) dlsym(RTLD_NEXT, "g_subprocess_launcher_spawnv");
    keep_what_is_the_apps();
    return spawn(launcher, words, error);
}

// ==== What Swift cannot call ====

WebKitWebsiteDataManager *indium_data_manager(const char *data, const char *cache) {
    return webkit_website_data_manager_new("base-data-directory", data, "base-cache-directory", cache, NULL);
}

WebKitWebView *indium_web_view(WebKitWebContext *context, WebKitUserContentManager *content, WebKitWebView *opener) {
    GObject *view = opener != NULL ? g_object_new(WEBKIT_TYPE_WEB_VIEW, "related-view", opener, "user-content-manager", content, NULL)
                                   : g_object_new(WEBKIT_TYPE_WEB_VIEW, "web-context", context, "user-content-manager", content, NULL);
    return WEBKIT_WEB_VIEW(g_object_ref_sink(view));
}

GTlsCertificate *indium_certificate(const void *der, size_t size) {
    // From DER there is only a property, which not every backend has.
    char *text = g_base64_encode(der, size), *pem = g_strconcat("-----BEGIN CERTIFICATE-----\n", text, "\n-----END CERTIFICATE-----\n", NULL);
    GTlsCertificate *certificate = g_tls_certificate_new_from_pem(pem, -1, NULL);
    g_free(pem);
    g_free(text);
    return certificate;
}

GByteArray *indium_certificate_der(GTlsCertificate *certificate) {
    GByteArray *der = NULL;
    g_object_get(certificate, "certificate", &der, NULL);
    return der;
}

void indium_run_unseen(WebKitSettings *settings) {
    static const char *const names[] = {"HiddenPageDOMTimerThrottlingEnabled", "HiddenPageCSSAnimationSuspensionEnabled", "PageVisibilityBasedProcessSuppressionEnabled"};
    WebKitFeatureList *all = webkit_settings_get_all_features();
    for (gsize i = 0; i < webkit_feature_list_get_length(all); i++) {
        WebKitFeature *feature = webkit_feature_list_get(all, i);
        for (gsize j = 0; j < G_N_ELEMENTS(names); j++)
            if (strcmp(webkit_feature_get_identifier(feature), names[j]) == 0)
                webkit_settings_set_feature_enabled(settings, feature, FALSE);
    }
    webkit_feature_list_unref(all);
}

static gboolean is_on_x11(GtkWidget *frame) { return strcmp(G_OBJECT_TYPE_NAME(gtk_widget_get_display(frame)), "GdkX11Display") == 0; }

static void frame_realized(GtkWidget *frame, gpointer none) {
    (void) none;
    if (is_on_x11(frame))
        gdk_window_ensure_native(gtk_widget_get_window(frame));
}

/// Gives the window its shape: `cover` (a region; none: all of it). To X itself: GDK gives such a window the shape of what can be seen
/// of it, and leaves it at nothing at all when it gets its place later.
static gboolean shape_frame(gpointer frame) {
    GdkWindow *window = gtk_widget_get_window(frame);
    if (window == NULL || !gdk_window_has_native(window))
        return G_SOURCE_REMOVE;
    Display *display = GDK_WINDOW_XDISPLAY(window);
    cairo_region_t *cover = g_object_get_data(frame, "cover");
    // What the screens' library lays over a view to hear of the pointer first is above it only where it lets something through.
    GtkWidget *place = gtk_widget_get_parent(frame);
    if (GTK_IS_OVERLAY(place)) {
        gtk_overlay_reorder_overlay(GTK_OVERLAY(place), frame, -1);
        gtk_overlay_set_overlay_pass_through(GTK_OVERLAY(place), frame, TRUE);
    }
    gdk_window_input_shape_combine_region(window, cover, 0, 0);
    if (cover == NULL)
        XShapeCombineMask(display, GDK_WINDOW_XID(window), ShapeBounding, 0, 0, None, ShapeSet);
    else {
        int count = cairo_region_num_rectangles(cover), scale = gdk_window_get_scale_factor(window);
        XRectangle *all = g_new0(XRectangle, count + 1);
        for (int i = 0; i < count; i++) {
            cairo_rectangle_int_t one;
            cairo_region_get_rectangle(cover, i, &one);
            all[i] = (XRectangle) {(short) (one.x * scale), (short) (one.y * scale), (unsigned short) (one.width * scale), (unsigned short) (one.height * scale)};
        }
        XShapeCombineRectangles(display, GDK_WINDOW_XID(window), ShapeBounding, 0, 0, all, count, ShapeSet, Unsorted);
        g_free(all);
    }
    return G_SOURCE_REMOVE;
}

static void frame_placed(GtkWidget *frame, gpointer none) {
    (void) none;
    // After GDK did.
    if (is_on_x11(frame))
        g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, shape_frame, g_object_ref(frame), g_object_unref);
}

static void frame_sized(GtkWidget *frame, GdkRectangle *place, gpointer none) {
    (void) place;
    frame_placed(frame, none);
}

/// The library hands on what it heard of the pointer to the widget it knows.
static gboolean frame_event(GtkWidget *frame, GdkEvent *event, gpointer none) {
    (void) none;
    GtkWidget *view = gtk_bin_get_child(GTK_BIN(frame));
    switch (event->type) {
    case GDK_BUTTON_PRESS: case GDK_2BUTTON_PRESS: case GDK_3BUTTON_PRESS: case GDK_BUTTON_RELEASE: case GDK_MOTION_NOTIFY: case GDK_SCROLL: break;
    default: return FALSE;
    }
    if (view == NULL || !gtk_widget_get_realized(view) || event->any.window != gtk_widget_get_window(frame))
        return FALSE;
    GdkEvent *same = gdk_event_copy(event);
    g_set_object(&same->any.window, gtk_widget_get_window(view));
    gtk_widget_event(view, same);
    gdk_event_free(same);
    return TRUE;
}

/// The window had each key before the page did. What the page does not use WebKit hands on, a moment later, as the same event, to the
/// window again: a shortcut would count twice, and Ctrl as held if it comes back after it was let go. Such a key is only for the page
/// (which wants it back), and so is one that an input method hands on again.
static gboolean is_kept;

static gboolean window_event(GtkWidget *window, GdkEvent *event, gpointer none) {
    (void) none;
    is_kept = FALSE;
    static struct { guint32 time; guint16 code; GdkEventType type; } known[32];
    static unsigned next;
    if (event->type != GDK_KEY_PRESS && event->type != GDK_KEY_RELEASE)
        return FALSE;
    for (unsigned i = 0; i < G_N_ELEMENTS(known); i++)
        if (known[i].time == event->key.time && known[i].code == event->key.hardware_keycode && known[i].type == event->type) {
            gtk_window_propagate_key_event(GTK_WINDOW(window), &event->key);
            return TRUE;
        }
    is_kept = WEBKIT_IS_WEB_VIEW(gtk_window_get_focus(GTK_WINDOW(window)));
    if (is_kept) {
        known[next].time = event->key.time;
        known[next].code = event->key.hardware_keycode;
        known[next].type = event->type;
        next = (next + 1) % G_N_ELEMENTS(known);
    }
    return FALSE;
}

/// The screens let the key go on: GTK gives it to the page.
static gboolean window_key(GtkWidget *window, GdkEventKey *event, gpointer none) {
    (void) window, (void) event, (void) none;
    is_kept = FALSE;
    return FALSE;
}

/// They kept it. Their library asks its own input method first, whoever has the focus, and that takes every key that writes something.
static void window_event_after(GtkWidget *window, GdkEvent *event, gpointer none) {
    (void) none;
    if (is_kept && (event->type == GDK_KEY_PRESS || event->type == GDK_KEY_RELEASE)) {
        is_kept = FALSE;
        gtk_window_propagate_key_event(GTK_WINDOW(window), &event->key);
    }
}

/// The page's input method has put that of the screens off, and their library puts it on only when the window comes to the front.
static void window_focus(GtkWidget *window, GtkWidget *focus, gpointer none) {
    (void) none;
    static gboolean was_page;
    gboolean is_page = WEBKIT_IS_WEB_VIEW(focus), was = was_page;
    was_page = is_page;
    if (is_page || !was || !gtk_window_is_active(GTK_WINDOW(window)))
        return;
    GdkEvent *event = gdk_event_new(GDK_FOCUS_CHANGE);
    event->focus_change.window = g_object_ref(gtk_widget_get_window(window));
    event->focus_change.in = TRUE;
    gtk_widget_event(window, event);
    gdk_event_free(event);
}

void indium_frame_keys(GtkWidget *frame, bool on) {
    g_object_set_data(G_OBJECT(frame), "keys", on ? frame : NULL);
    GtkWidget *window = gtk_widget_get_toplevel(frame), *view = gtk_bin_get_child(GTK_BIN(frame));
    if (!GTK_IS_WINDOW(window) || view == NULL)
        return;
    if (on)
        gtk_widget_grab_focus(view);
    else if (gtk_window_get_focus(GTK_WINDOW(window)) == view)
        gtk_window_set_focus(GTK_WINDOW(window), NULL);
}

static void frame_moved(GtkWidget *frame, GtkWidget *before, gpointer none) {
    (void) before, (void) none;
    GtkWidget *window = gtk_widget_get_toplevel(frame);
    if (!GTK_IS_WINDOW(window))
        return;
    if (g_object_get_data(G_OBJECT(frame), "keys") != NULL)
        indium_frame_keys(frame, true);
    if (g_object_get_data(G_OBJECT(window), "indium-keys") != NULL)
        return;
    g_object_set_data(G_OBJECT(window), "indium-keys", window);
    g_signal_connect(window, "event", G_CALLBACK(window_event), NULL);
    // After the library's own.
    g_signal_connect(window, "key-press-event", G_CALLBACK(window_key), NULL);
    g_signal_connect(window, "key-release-event", G_CALLBACK(window_key), NULL);
    g_signal_connect(window, "event-after", G_CALLBACK(window_event_after), NULL);
    g_signal_connect_after(window, "set-focus", G_CALLBACK(window_focus), NULL);
}

GtkWidget *indium_view_frame(void) {
    GtkWidget *frame = gtk_event_box_new();
    g_signal_connect_after(frame, "realize", G_CALLBACK(frame_realized), NULL);
    g_signal_connect_after(frame, "map", G_CALLBACK(frame_placed), NULL);
    g_signal_connect(frame, "event", G_CALLBACK(frame_event), NULL);
    g_signal_connect_after(frame, "size-allocate", G_CALLBACK(frame_sized), NULL);
    g_signal_connect(frame, "hierarchy-changed", G_CALLBACK(frame_moved), NULL);
    return g_object_ref_sink(frame);
}

void indium_frame_cover(GtkWidget *frame, bool whole, const float *holes, int count) {
    GdkWindow *window = gtk_widget_get_window(frame);
    // Elsewhere the screens are above it anyway.
    if (window == NULL || !is_on_x11(frame) || (!whole && count == 0 && g_object_get_data(G_OBJECT(frame), "cover") == NULL))
        return;
    cairo_region_t *region = NULL;
    if (whole || count > 0) {
        cairo_rectangle_int_t all = {0, 0, whole ? 0 : gdk_window_get_width(window), whole ? 0 : gdk_window_get_height(window)};
        region = cairo_region_create_rectangle(&all);
    }
    for (const float *hole = holes; !whole && hole < holes + 5 * count; hole += 5) {
        double radius = MIN(hole[4], MIN(hole[2], hole[3]) / 2);
        for (int row = 0; row < (int) hole[3]; row++) {
            double inside = MIN(row + 0.5, hole[3] - row - 0.5), up = MAX(0, radius - inside), corner = radius - sqrt(MAX(0, radius * radius - up * up));
            cairo_rectangle_int_t line = {(int) (hole[0] + corner), (int) hole[1] + row, (int) (hole[2] - 2 * corner), 1};
            cairo_region_subtract_rectangle(region, &line);
        }
    }
    g_object_set_data_full(G_OBJECT(frame), "cover", region, region != NULL ? (GDestroyNotify) cairo_region_destroy : NULL);
    shape_frame(frame);
}

void *indium_frame_still(GtkWidget *frame, size_t *size) {
    GdkWindow *window = gtk_widget_get_window(frame);
    // Elsewhere nothing of it needs to go, and it has no window of its own to take a picture of.
    GdkPixbuf *picture = window != NULL && is_on_x11(frame) && gdk_window_is_viewable(window) ? gdk_pixbuf_get_from_window(window, 0, 0, gdk_window_get_width(window), gdk_window_get_height(window)) : NULL;
    if (picture == NULL)
        return NULL;
    gchar *bytes = NULL;
    gsize length = 0;
    // Quick to make and to read; it is thrown away at once.
    gdk_pixbuf_save_to_buffer(picture, &bytes, &length, "bmp", NULL, NULL);
    g_object_unref(picture);
    *size = length;
    return bytes;
}

typedef struct { void (*chosen)(void *); void (*dropped)(void *); void *data; } Entry;

static void entry_chosen(GSimpleAction *action, GVariant *none, gpointer entry) {
    (void) action, (void) none;
    ((Entry *) entry)->chosen(((Entry *) entry)->data);
}

static void entry_dropped(gpointer entry, GClosure *closure) {
    (void) closure;
    ((Entry *) entry)->dropped(((Entry *) entry)->data);
    g_free(entry);
}

WebKitContextMenuItem *indium_menu_item(const char *title, void (*chosen)(void *), void *data, void (*dropped)(void *)) {
    Entry *entry = g_new0(Entry, 1);
    *entry = (Entry) {chosen, dropped, data};
    GSimpleAction *action = g_simple_action_new("entry", NULL);
    g_signal_connect_data(action, "activate", G_CALLBACK(entry_chosen), entry, entry_dropped, 0);
    WebKitContextMenuItem *item = webkit_context_menu_item_new_from_gaction(G_ACTION(action), title, NULL);
    g_object_unref(action);
    return item;
}

// Just before the screens hear of something that is dragged over one of their windows, which take files by their paths alone.
static gboolean window_dragged_over(GSignalInvocationHint *hint, guint count, const GValue *values, gpointer none) {
    (void) hint, (void) count, (void) none;
    GtkWidget *window = g_value_get_object(values);
    GtkTargetList *paths = GTK_IS_WINDOW(window) ? gtk_drag_dest_get_target_list(window) : NULL;
    GdkAtom path = gdk_atom_intern_static_string("text/uri-list"), portal = gdk_atom_intern_static_string("application/vnd.portal.filetransfer");
    guint info;
    if (!paths || gtk_target_list_find(paths, portal, NULL) || !gtk_target_list_find(paths, path, &info)) return TRUE;
    GtkTargetList *all = gtk_target_list_new(NULL, 0);
    // The first that the other side has is taken. (Older programs say it with the second name.) GTK makes paths of what comes.
    gtk_target_list_add(all, portal, 0, info);
    gtk_target_list_add(all, gdk_atom_intern_static_string("application/vnd.portal.files"), 0, info);
    gtk_target_list_add(all, path, 0, info);
    gtk_drag_dest_set_target_list(window, all);
    gtk_target_list_unref(all);
    return TRUE;
}

void indium_drops_by_portal(void) {
    g_type_class_ref(GTK_TYPE_WIDGET);
    g_signal_add_emission_hook(g_signal_lookup("drag-motion", GTK_TYPE_WIDGET), 0, window_dragged_over, NULL, NULL);
}

gulong indium_connect(void *object, const char *signal, void (*handler)(void), void *data) { return g_signal_connect(object, signal, G_CALLBACK(handler), data); }
void indium_disconnect(void *object, void *data) { g_signal_handlers_disconnect_by_data(object, data); }
int indium_is_navigation(void *decision) { return WEBKIT_IS_NAVIGATION_POLICY_DECISION(decision); }
