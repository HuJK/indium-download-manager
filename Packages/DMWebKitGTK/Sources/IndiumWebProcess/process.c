// What runs beside a page, in WebKit's web process: the half of the web port that WebKitGTK does not offer to the app.
//
// - `window.webkit.messageHandlers` that say which frame a message is from (WebKitGTK's own do not), in the worlds that have
//   listeners.
// - Calls into a frame (WebKitGTK's own reach the main one only).
// - Whose navigation a policy question is about, and whether it is a download. The page's `navigate` events tell when a script
//   goes somewhere, and come before the question. For a link or a refresh they come after it: the click and the document tell.
//
// The app is ../DMWebKitGTK/WebProcess.swift: it sends and gets `WebKitUserMessage`s. A web process has the pages of one
// content only (a page and the windows it opened), so listeners are the process's.
#include <string.h>
#include <webkit2/webkit-web-extension.h>

#define NAVIGATIONS 32

typedef struct {
    char *address;
    gboolean is_main, is_download;
    gint64 at;
} Navigation;

typedef struct {
    WebKitWebPage *page; // not kept
    GHashTable *frames;  // id -> GWeakRef *
    GQueue navigations;  // the latest first
} Page;

typedef struct {
    char *world, *name;
    gboolean answers;
} Listener;

/// A call into a frame that is not over.
typedef struct {
    WebKitUserMessage *message;
    guint64 frame;
    char *world;
} Call;

static GHashTable *pages;     // WebKitWebPage * -> Page *
static GHashTable *worlds;    // name -> WebKitScriptWorld *; "" is the page's
static GPtrArray *listeners;
static GPtrArray *calls;
static WebKitScriptWorld *own;

// MARK: Scripts. Each is an expression that gives a function; what it needs of the page's world it takes before the page's own
// scripts run.

static const char kit_source[] =
    "((post, ask) => {"
    "  const { stringify, parse } = JSON, { apply } = Reflect, { then } = Promise.prototype, Promises = Promise, Errors = Error, Texts = String;"
    "  const json = (value) => { const text = stringify(value); return text === undefined ? 'null' : text; };"
    "  const why = (error) => { try { return Texts(error); } catch { return 'Error'; } };"
    "  return {"
    "    listener: (name, answers) => ({ postMessage: answers"
    "      ? (body) => new Promises((done, fail) => ask(name, json(body), done, (text) => fail(new Errors(text))))"
    "      : (body) => { post(name, json(body)); } }),"
    "    run: (body, values, done) => {"
    "      const fail = (error) => done(false, why(error));"
    "      try { apply(then, apply(body, undefined, parse(values)), [(value) => { try { done(true, json(value)); } catch (error) { fail(error); } }, fail]); }"
    "      catch (error) { fail(error); }"
    "    },"
    "  };"
    "})";

static const char watch_source[] =
    "((went) => {"
    "  if (window.navigation)"
    "    navigation.addEventListener('navigate', (event) => went(String(event.destination.url), window === top, event.downloadRequest !== null && event.downloadRequest !== undefined));"
    "  window.addEventListener('click', (event) => {"
    "    const link = event.composedPath().find((node) => (node.localName === 'a' || node.localName === 'area') && node.href);"
    "    if (!link) return;"
    "    const name = link.target || document.querySelector('base[target]')?.target || '_self';"
    "    const goal = name === '_top' ? top : name === '_parent' ? parent : name === '_self' || name === window.name ? window : null;"
    "    went(String(link.href), goal === top, link.hasAttribute('download'));"
    "  }, true);"
    "})";

/// Whether a document has a frame with this address, or goes there by itself: 1, 2; else 0.
static const char search_source[] =
    "((address) => {"
    "  if ([...document.querySelectorAll('meta[http-equiv=refresh i]')].some((meta) => {"
    "    const text = /url\\s*=\\s*(.*)/i.exec(meta.content)?.[1].trim().replace(/^(['\"])(.*)\\1.*/, '$2');"
    "    try { return text !== undefined && new URL(text, document.baseURI).href === address; } catch { return false; }"
    "  })) return 2;"
    "  return [...document.querySelectorAll('iframe, frame')].some((frame) => frame.src === address) ? 1 : 0;"
    "})";

// MARK: Frames

static void free_weak(gpointer data) {
    g_weak_ref_clear(data);
    g_free(data);
}

static WebKitFrame *frame_of(Page *page, guint64 id) {
    GWeakRef *ref = g_hash_table_lookup(page->frames, &id);
    return ref != NULL ? g_weak_ref_get(ref) : NULL;
}

static void remember_frame(Page *page, WebKitFrame *frame) {
    guint64 id = webkit_frame_get_id(frame);
    if (g_hash_table_contains(page->frames, &id))
        return;
    GWeakRef *ref = g_new0(GWeakRef, 1);
    g_weak_ref_init(ref, frame);
    g_hash_table_insert(page->frames, g_memdup2(&id, sizeof id), ref);
}

static JSCValue *function_from(JSCContext *context, const char *source) {
    JSCValue *value = jsc_context_evaluate(context, source, -1);
    if (jsc_context_get_exception(context) != NULL) {
        jsc_context_clear_exception(context);
        g_clear_object(&value);
    }
    return value;
}

/// What a frame itself says its origin is: "null" for one that has none.
static char *origin_of(WebKitFrame *frame) {
    JSCContext *context = webkit_frame_get_js_context_for_script_world(frame, own);
    JSCValue *value = function_from(context, "self.origin");
    char *text = value != NULL ? jsc_value_to_string(value) : g_strdup("null");
    g_clear_object(&value);
    g_object_unref(context);
    return text;
}

// MARK: Messages of a page's scripts

typedef struct {
    WebKitWebPage *page; // not kept
    GWeakRef frame;
    char *world;
} Place;

static Place *new_place(WebKitWebPage *page, WebKitFrame *frame, const char *world) {
    Place *place = g_new0(Place, 1);
    place->page = page;
    place->world = g_strdup(world);
    g_weak_ref_init(&place->frame, frame);
    return place;
}

static void free_place(gpointer data) {
    Place *place = data;
    g_weak_ref_clear(&place->frame);
    g_free(place->world);
    g_free(place);
}

static WebKitUserMessage *message_from(Place *place, const char *kind, const char *name, const char *body) {
    WebKitFrame *frame = g_weak_ref_get(&place->frame);
    if (frame == NULL)
        return NULL;
    const char *address = webkit_frame_get_uri(frame);
    char *origin = origin_of(frame);
    WebKitUserMessage *message = webkit_user_message_new(kind, g_variant_new("(sssxbss)", place->world, name, body, (gint64) webkit_frame_get_id(frame),
        webkit_frame_is_main_frame(frame), address != NULL ? address : "", origin));
    g_free(origin);
    g_object_unref(frame);
    return message;
}

static void post(const char *name, const char *body, gpointer data) {
    Place *place = data;
    WebKitUserMessage *message = g_hash_table_contains(pages, place->page) ? message_from(place, "said", name, body) : NULL;
    if (message != NULL)
        webkit_web_page_send_message_to_view(place->page, message, NULL, NULL, NULL);
}

typedef struct { JSCValue *done, *fail; } Waiting;

static void answered(GObject *page, GAsyncResult *result, gpointer data) {
    Waiting *waiting = data;
    WebKitUserMessage *answer = webkit_web_page_send_message_to_view_finish(WEBKIT_WEB_PAGE(page), result, NULL);
    const char *text = NULL;
    GVariant *values = answer != NULL ? webkit_user_message_get_parameters(answer) : NULL;
    if (values != NULL && g_variant_is_of_type(values, G_VARIANT_TYPE("s")))
        text = g_variant_get_string(values, NULL);
    JSCValue *nothing;
    if (text != NULL && strcmp(webkit_user_message_get_name(answer), "ok") == 0) {
        JSCValue *value = jsc_value_new_from_json(jsc_value_get_context(waiting->done), text);
        nothing = jsc_value_function_call(waiting->done, JSC_TYPE_VALUE, value, G_TYPE_NONE);
        g_clear_object(&value);
    } else
        nothing = jsc_value_function_call(waiting->fail, G_TYPE_STRING, text != NULL ? text : "nobody answers", G_TYPE_NONE);
    g_clear_object(&nothing);
    g_clear_object(&answer);
    g_object_unref(waiting->done);
    g_object_unref(waiting->fail);
    g_free(waiting);
}

static void ask(const char *name, const char *body, JSCValue *done, JSCValue *fail, gpointer data) {
    Place *place = data;
    WebKitUserMessage *message = g_hash_table_contains(pages, place->page) ? message_from(place, "asked", name, body) : NULL;
    if (message == NULL)
        return;
    Waiting *waiting = g_new0(Waiting, 1);
    waiting->done = g_object_ref(done);
    waiting->fail = g_object_ref(fail);
    webkit_web_page_send_message_to_view(place->page, message, NULL, answered, waiting);
}

/// Our functions in a world of a frame's document (`kit_source`), new each time: what kept them would keep the document, too.
static JSCValue *make_kit(WebKitWebPage *page, WebKitFrame *frame, const char *world, JSCContext *context) {
    JSCValue *make = function_from(context, kit_source);
    if (make == NULL)
        return NULL;
    JSCValue *post_function = jsc_value_new_function(context, "post", G_CALLBACK(post), new_place(page, frame, world), free_place, G_TYPE_NONE, 2, G_TYPE_STRING, G_TYPE_STRING);
    JSCValue *ask_function = jsc_value_new_function(context, "ask", G_CALLBACK(ask), new_place(page, frame, world), free_place, G_TYPE_NONE, 4, G_TYPE_STRING, G_TYPE_STRING, JSC_TYPE_VALUE, JSC_TYPE_VALUE);
    JSCValue *kit = jsc_value_function_call(make, JSC_TYPE_VALUE, post_function, JSC_TYPE_VALUE, ask_function, G_TYPE_NONE);
    g_object_unref(post_function);
    g_object_unref(ask_function);
    g_object_unref(make);
    return kit;
}

static JSCValue *member(JSCContext *context, JSCValue *object, const char *name) {
    JSCValue *value = jsc_value_object_get_property(object, name);
    if (value == NULL || !jsc_value_is_object(value)) {
        g_clear_object(&value);
        value = jsc_value_new_object(context, NULL, NULL);
        jsc_value_object_define_property_data(object, name, JSC_VALUE_PROPERTY_CONFIGURABLE | JSC_VALUE_PROPERTY_ENUMERABLE | JSC_VALUE_PROPERTY_WRITABLE, value);
    }
    return value;
}

static void add_listener_to(WebKitWebPage *page, WebKitFrame *frame, JSCContext *context, const Listener *listener) {
    JSCValue *kit = make_kit(page, frame, listener->world, context);
    if (kit == NULL)
        return;
    JSCValue *made = jsc_value_object_invoke_method(kit, "listener", G_TYPE_STRING, listener->name, G_TYPE_BOOLEAN, listener->answers, G_TYPE_NONE);
    JSCValue *global = jsc_context_get_global_object(context), *webkit = member(context, global, "webkit"), *handlers = member(context, webkit, "messageHandlers");
    jsc_value_object_set_property(handlers, listener->name, made);
    jsc_context_clear_exception(context);
    g_object_unref(handlers);
    g_object_unref(webkit);
    g_object_unref(global);
    g_clear_object(&made);
    g_object_unref(kit);
}

// MARK: Navigations

static void free_navigation(gpointer data) {
    Navigation *navigation = data;
    g_free(navigation->address);
    g_free(navigation);
}

static void went(const char *address, gboolean is_main, gboolean is_download, gpointer data) {
    Page *page = g_hash_table_lookup(pages, ((Place *) data)->page);
    if (page != NULL) {
        Navigation *navigation = g_new0(Navigation, 1);
        *navigation = (Navigation) {g_strdup(address), is_main, is_download, g_get_monotonic_time()};
        g_queue_push_head(&page->navigations, navigation);
        while (page->navigations.length > NAVIGATIONS)
            free_navigation(g_queue_pop_tail(&page->navigations));
    }
}

static char *origin_part(const char *address) {
    GUri *uri = g_uri_parse(address, G_URI_FLAGS_NONE, NULL);
    char *origin = uri != NULL && g_uri_get_host(uri) != NULL ? g_strdup_printf("%s://%s:%d", g_uri_get_scheme(uri), g_uri_get_host(uri), g_uri_get_port(uri)) : NULL;
    g_clear_pointer(&uri, g_uri_unref);
    return origin;
}

/// Whose a navigation is. What nothing tells of: a frame of another site that its parent sends elsewhere, the main one that a
/// frame of another site sends away, and a frame deep in the document. Then it is a guess, by who sent it.
static void whose(Page *page, const char *address, const char *referrer, gboolean *is_main, gboolean *is_download, gboolean *is_guess) {
    *is_main = TRUE;
    *is_download = *is_guess = FALSE;
    // An event that came after its question is not about the next one.
    gint64 oldest = g_get_monotonic_time() - 2 * G_USEC_PER_SEC;
    for (GList *link = page->navigations.head; link != NULL; link = link->next) {
        Navigation *navigation = link->data;
        if (strcmp(navigation->address, address) != 0 || navigation->at < oldest)
            continue;
        *is_main = navigation->is_main;
        *is_download = navigation->is_download;
        g_queue_delete_link(&page->navigations, link);
        free_navigation(navigation);
        return;
    }
    char *main_address = NULL;
    int found = 0;
    GHashTableIter all;
    gpointer id, ref;
    g_hash_table_iter_init(&all, page->frames);
    while (g_hash_table_iter_next(&all, &id, &ref)) {
        WebKitFrame *frame = g_weak_ref_get(ref);
        if (frame == NULL) {
            g_hash_table_iter_remove(&all);
            continue;
        }
        if (webkit_frame_is_main_frame(frame)) {
            g_free(main_address);
            main_address = g_strdup(webkit_frame_get_uri(frame));
        }
        JSCContext *context = webkit_frame_get_js_context_for_script_world(frame, own);
        JSCValue *search = function_from(context, search_source);
        JSCValue *value = search != NULL ? jsc_value_function_call(search, G_TYPE_STRING, address, G_TYPE_NONE) : NULL;
        int here = value != NULL ? jsc_value_to_int32(value) : 0;
        if (here == 1)
            found = 1;
        else if (here == 2 && found == 0)
            found = webkit_frame_is_main_frame(frame) ? 2 : 1;
        g_clear_object(&value);
        g_clear_object(&search);
        g_object_unref(context);
        g_object_unref(frame);
    }
    char *from = origin_part(referrer), *main_origin = main_address != NULL ? origin_part(main_address) : NULL;
    if (found != 0)
        *is_main = found == 2;
    else {
        *is_guess = TRUE;
        *is_main = from == NULL || g_strcmp0(from, main_origin) != 0;
    }
    g_free(from);
    g_free(main_origin);
    g_free(main_address);
}

// MARK: Calls into a frame

static void free_call(gpointer data) {
    Call *call = data;
    if (call->message != NULL) {
        webkit_user_message_send_reply(call->message, webkit_user_message_new("error", g_variant_new_string("the page is closed")));
        g_object_unref(call->message);
    }
    g_free(call->world);
    g_free(call);
}

static void finish_call(WebKitUserMessage *message, const char *kind, const char *text) {
    for (guint i = 0; i < calls->len; i++) {
        Call *call = calls->pdata[i];
        if (call->message != message)
            continue;
        webkit_user_message_send_reply(message, webkit_user_message_new(kind, g_variant_new_string(text)));
        g_clear_object(&call->message);
        g_ptr_array_remove_index_fast(calls, i);
        return;
    }
}

static void done(gboolean is_well, const char *text, gpointer message) { finish_call(message, is_well ? "ok" : "error", text); }

/// The document is another one: what ran in the last one never comes to an end.
static void drop_calls(guint64 frame, const char *world) {
    for (guint i = calls->len; i > 0; i--) {
        Call *call = calls->pdata[i - 1];
        if (call->frame == frame && strcmp(call->world, world) == 0)
            g_ptr_array_remove_index_fast(calls, i - 1);
    }
}

static WebKitScriptWorld *world_named(const char *name);

static void call_in_frame(Page *page, WebKitUserMessage *message, guint64 id, const char *world, const char *body, const char *values) {
    WebKitFrame *frame = frame_of(page, id);
    if (frame == NULL) {
        webkit_user_message_send_reply(message, webkit_user_message_new("error", g_variant_new_string("the frame is gone")));
        return;
    }
    JSCContext *context = webkit_frame_get_js_context_for_script_world(frame, world_named(world));
    Call *call = g_new0(Call, 1);
    *call = (Call) {g_object_ref(message), id, g_strdup(world)};
    g_ptr_array_add(calls, call);
    JSCValue *kit = make_kit(page->page, frame, world, context), *function = jsc_context_evaluate(context, body, -1);
    JSCException *exception = jsc_context_get_exception(context);
    if (exception != NULL || kit == NULL) {
        char *text = exception != NULL ? jsc_exception_to_string(exception) : g_strdup("the page is closed");
        finish_call(message, "error", text);
        g_free(text);
        jsc_context_clear_exception(context);
    } else {
        JSCValue *end = jsc_value_new_function(context, "done", G_CALLBACK(done), g_object_ref(message), g_object_unref, G_TYPE_NONE, 2, G_TYPE_BOOLEAN, G_TYPE_STRING);
        JSCValue *nothing = jsc_value_object_invoke_method(kit, "run", JSC_TYPE_VALUE, function, G_TYPE_STRING, values, JSC_TYPE_VALUE, end, G_TYPE_NONE);
        g_clear_object(&nothing);
        g_object_unref(end);
    }
    g_clear_object(&function);
    g_clear_object(&kit);
    g_object_unref(context);
    g_object_unref(frame);
}

// MARK: Films and sounds

static gboolean in_all_frames(Page *page, const char *source) {
    gboolean is_any = FALSE;
    GHashTableIter all;
    gpointer ref;
    g_hash_table_iter_init(&all, page->frames);
    while (g_hash_table_iter_next(&all, NULL, &ref)) {
        WebKitFrame *frame = g_weak_ref_get(ref);
        if (frame == NULL)
            continue;
        JSCContext *context = webkit_frame_get_js_context_for_script_world(frame, own);
        JSCValue *value = function_from(context, source);
        is_any = is_any || (value != NULL && jsc_value_to_boolean(value));
        g_clear_object(&value);
        g_object_unref(context);
        g_object_unref(frame);
    }
    return is_any;
}

// MARK: Worlds and documents

static void cleared(WebKitScriptWorld *world, WebKitWebPage *web_page, WebKitFrame *frame, gpointer data) {
    const char *name = data;
    Page *page = g_hash_table_lookup(pages, web_page);
    if (page == NULL)
        return;
    remember_frame(page, frame);
    JSCContext *context = webkit_frame_get_js_context_for_script_world(frame, world);
    if (world == own) {
        JSCValue *watch = function_from(context, watch_source);
        if (watch != NULL) {
            JSCValue *tell = jsc_value_new_function(context, "went", G_CALLBACK(went), new_place(web_page, frame, ""), free_place, G_TYPE_NONE, 3, G_TYPE_STRING, G_TYPE_BOOLEAN, G_TYPE_BOOLEAN);
            JSCValue *nothing = jsc_value_function_call(watch, JSC_TYPE_VALUE, tell, G_TYPE_NONE);
            jsc_context_clear_exception(context);
            g_clear_object(&nothing);
            g_object_unref(tell);
            g_object_unref(watch);
        }
    } else {
        drop_calls(webkit_frame_get_id(frame), name);
        for (guint i = 0; i < listeners->len; i++) {
            const Listener *listener = listeners->pdata[i];
            if (strcmp(listener->world, name) == 0)
                add_listener_to(web_page, frame, context, listener);
        }
    }
    g_object_unref(context);
}

/// WebKit takes a world by its name from here when a script for it comes, so it has to be here first.
static WebKitScriptWorld *world_named(const char *name) {
    WebKitScriptWorld *world = g_hash_table_lookup(worlds, name);
    if (world != NULL)
        return world;
    world = name[0] == 0 ? g_object_ref(webkit_script_world_get_default()) : webkit_script_world_new_with_name(name);
    char *key = g_strdup(name);
    g_hash_table_insert(worlds, key, world);
    g_signal_connect(world, "window-object-cleared", G_CALLBACK(cleared), key);
    return world;
}

static void free_listener(gpointer data) {
    Listener *listener = data;
    g_free(listener->world);
    g_free(listener->name);
    g_free(listener);
}

static void listen(const char *world, const char *name, gboolean answers) {
    Listener *listener = g_new0(Listener, 1);
    *listener = (Listener) {g_strdup(world), g_strdup(name), answers};
    g_ptr_array_add(listeners, listener);
    WebKitScriptWorld *place = world_named(world);
    // Also in what is open already.
    GHashTableIter all, inside;
    gpointer web_page, page, ref;
    g_hash_table_iter_init(&all, pages);
    while (g_hash_table_iter_next(&all, &web_page, &page)) {
        g_hash_table_iter_init(&inside, ((Page *) page)->frames);
        while (g_hash_table_iter_next(&inside, NULL, &ref)) {
            WebKitFrame *frame = g_weak_ref_get(ref);
            if (frame == NULL)
                continue;
            JSCContext *context = webkit_frame_get_js_context_for_script_world(frame, place);
            add_listener_to(web_page, frame, context, listener);
            g_object_unref(context);
            g_object_unref(frame);
        }
    }
}

// MARK: What the app says

static gboolean told(WebKitWebPage *web_page, WebKitUserMessage *message, gpointer data) {
    (void) data;
    Page *page = g_hash_table_lookup(pages, web_page);
    const char *name = webkit_user_message_get_name(message);
    GVariant *values = webkit_user_message_get_parameters(message);
    if (page == NULL)
        return FALSE;
    if (strcmp(name, "world") == 0) {
        const char *world;
        g_variant_get(values, "(&s)", &world);
        world_named(world);
    } else if (strcmp(name, "listen") == 0) {
        const char *world, *what;
        gboolean answers;
        g_variant_get(values, "(&s&sb)", &world, &what, &answers);
        listen(world, what, answers);
    } else if (strcmp(name, "silence") == 0) {
        g_ptr_array_set_size(listeners, 0);
    } else if (strcmp(name, "whose") == 0) {
        const char *address, *referrer;
        gboolean is_main, is_download, is_guess;
        g_variant_get(values, "(&s&s)", &address, &referrer);
        whose(page, address, referrer, &is_main, &is_download, &is_guess);
        webkit_user_message_send_reply(message, webkit_user_message_new("ok", g_variant_new("(bbb)", is_main, is_download, is_guess)));
    } else if (strcmp(name, "call") == 0) {
        gint64 frame;
        const char *world, *body, *arguments;
        g_variant_get(values, "(x&s&s&s)", &frame, &world, &body, &arguments);
        call_in_frame(page, message, (guint64) frame, world, body, arguments);
    } else if (strcmp(name, "playing") == 0) {
        gboolean is_playing = in_all_frames(page, "[...document.querySelectorAll('video, audio')].some((film) => !film.paused && !film.ended && film.readyState > 2)");
        webkit_user_message_send_reply(message, webkit_user_message_new("ok", g_variant_new("(b)", is_playing)));
    } else if (strcmp(name, "pause") == 0) {
        in_all_frames(page, "document.querySelectorAll('video, audio').forEach((film) => film.pause())");
    }
    return TRUE;
}

static void free_page(gpointer data) {
    Page *page = data;
    g_hash_table_unref(page->frames);
    g_queue_clear_full(&page->navigations, free_navigation);
    g_free(page);
}

static void page_ended(gpointer data, GObject *page) {
    (void) data;
    g_hash_table_remove(pages, page);
}

static void page_made(WebKitWebExtension *extension, WebKitWebPage *web_page, gpointer data) {
    (void) extension, (void) data;
    Page *page = g_new0(Page, 1);
    page->page = web_page;
    page->frames = g_hash_table_new_full(g_int64_hash, g_int64_equal, g_free, free_weak);
    g_queue_init(&page->navigations);
    g_hash_table_insert(pages, web_page, page);
    g_object_weak_ref(G_OBJECT(web_page), page_ended, NULL);
    g_signal_connect(web_page, "user-message-received", G_CALLBACK(told), NULL);
}

/// - Parameter values: the worlds there are, and who listens: (as a(ssb)), the latter as in "listen".
G_MODULE_EXPORT void webkit_web_extension_initialize_with_user_data(WebKitWebExtension *extension, GVariant *values) {
    pages = g_hash_table_new_full(NULL, NULL, NULL, free_page);
    worlds = g_hash_table_new_full(g_str_hash, g_str_equal, NULL, g_object_unref);
    listeners = g_ptr_array_new_with_free_func(free_listener);
    calls = g_ptr_array_new_with_free_func(free_call);
    own = world_named("indium");
    if (values != NULL && g_variant_is_of_type(values, G_VARIANT_TYPE("(asa(ssb))"))) {
        GVariantIter *names, *all;
        const char *world, *name;
        gboolean answers;
        g_variant_get(values, "(asa(ssb))", &names, &all);
        while (g_variant_iter_next(names, "&s", &world))
            world_named(world);
        while (g_variant_iter_next(all, "(&s&sb)", &world, &name, &answers))
            listen(world, name, answers);
        g_variant_iter_free(names);
        g_variant_iter_free(all);
    }
    g_signal_connect(extension, "page-created", G_CALLBACK(page_made), NULL);
}
