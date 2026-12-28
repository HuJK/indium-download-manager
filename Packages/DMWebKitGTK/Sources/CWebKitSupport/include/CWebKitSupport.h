#ifndef INDIUM_WEBKIT_SUPPORT_H
#define INDIUM_WEBKIT_SUPPORT_H

#include <stdbool.h>
#include <webkit2/webkit2.h>

/// - Parameters: folders of one plug-in's data.
WebKitWebsiteDataManager *indium_data_manager(const char *data, const char *cache);
/// A view with a content of its own, or one that shares the web process of another (`window.open`). The caller has a reference.
WebKitWebView *indium_web_view(WebKitWebContext *context, WebKitUserContentManager *content, WebKitWebView *opener);
/// A certificate from DER, and back.
GTlsCertificate *indium_certificate(const void *der, size_t size);
GByteArray *indium_certificate_der(GTlsCertificate *certificate);
/// A page is as fast as on screen although it is not.
void indium_run_unseen(WebKitSettings *settings);
/// What a view is shown in: a widget with a window of the system's own. The windows of the screens draw over all of their X11 window,
/// and only another such window is above that. The caller has a reference.
GtkWidget *indium_view_frame(void);
/// Where the frame lets through what the screens draw: everywhere, or in some places: x, y, width, height and the corners' radius of
/// each. None: nowhere.
void indium_frame_cover(GtkWidget *frame, bool whole, const float *holes, int count);
/// Whether keys are for the page in it, as soon as it is in a window, or for the screens.
void indium_frame_keys(GtkWidget *frame, bool on);
/// What a frame shows now, as a picture (BMP); NULL: nothing, or the screens are above it anyway. The caller frees it (`g_free`).
void *indium_frame_still(GtkWidget *frame, size_t *size);
/// An entry of a context menu.
WebKitContextMenuItem *indium_menu_item(const char *title, void (*chosen)(void *), void *data, void (*dropped)(void *));
/// Once, in a sandbox: files that are dropped on the app's windows come by way of the portal, which lets the app see them.
void indium_drops_by_portal(void);

// What GObject's macros say.
gulong indium_connect(void *object, const char *signal, void (*handler)(void), void *data);
void indium_disconnect(void *object, void *data);
int indium_is_navigation(void *decision);

#endif
