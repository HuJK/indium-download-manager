// WebView2 (Edge's engine, part of Windows) as far as the web port (DMKit/DMWeb) needs it. Most of what the port asks for goes over the
// engine's DevTools protocol, as JSON; what that does not have is here. The web views have a thread of their own: each of these may be called
// on any thread, comes back at once, and is done in order.
//
// A place is a folder with a plug-in's website data, and the engine's processes for it. Places and pages have numbers of the caller's.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/// Something happened, told on the web views' thread. `a`, `b` and `number`: as `what` has them (webview.cpp says which there are). `wait`, if
/// it is not 0: the engine waits for `indium_web_answer` with it.
typedef void (*indium_web_ear)(int64_t page, const char *_Nonnull what, const char *_Nonnull a, const char *_Nonnull b, int64_t number, int64_t wait);

/// Once, before all others. `loader`: WebView2Loader.dll.
void indium_web_begin(const char *_Nonnull loader, indium_web_ear _Nonnull ear);

/// - schemes: those that pages of this place may load from the app (`own`), with spaces between.
void indium_web_place(int64_t place, const char *_Nonnull folder, const char *_Nonnull arguments, const char *_Nonnull schemes);
/// Its pages have to be closed. `placeEnded` when nothing uses its folder any more.
void indium_web_place_end(int64_t place);

/// - agent: instead of the engine's User-Agent, or ""; suffix: added to it, or "".
void indium_web_page(int64_t page, int64_t place, const char *_Nonnull agent, const char *_Nonnull suffix, int inspectable, int width, int height);
void indium_web_page_end(int64_t page);

/// A method of the DevTools protocol; `answered` with the number. `session`: "" for the page itself.
void indium_web_call(int64_t page, const char *_Nonnull session, const char *_Nonnull method, const char *_Nonnull parameters, int64_t number);
/// Events of the protocol: `event <name>` from now on.
void indium_web_listen(int64_t page, const char *_Nonnull event);

/// headers: "Name: value\r\n..."
void indium_web_load(int64_t page, const char *_Nonnull url, const char *_Nonnull method, const char *_Nonnull headers, const void *_Nullable body, size_t size);
/// "back", "forward", "reload", "stop", "focus", "keys" (0: they are for something else in its window, 1: no longer), "tools" (the developer's), "mute", "clear" (all that sites left; `cleared` with the number).
void indium_web_do(int64_t page, const char *_Nonnull what, int64_t number);

/// How large it is while nobody sees it (0: as it is).
void indium_web_hide(int64_t page, int width, int height);
/// A HWND that shows the page, for a place in a window of the app's, which moves and sizes it; the same one until `indium_web_view_left`.
/// The page may still be to come. (These two wait.)
void *_Nullable indium_web_view(int64_t page);
void indium_web_view_left(int64_t page);

void indium_web_answer(int64_t wait, int yes, const char *_Nonnull text, int64_t number);
/// To `own`.
void indium_web_respond(int64_t wait, int status, const char *_Nonnull headers, const void *_Nullable body, size_t size);
void indium_web_cancel_download(int64_t download);

#ifdef __cplusplus
}
#endif
