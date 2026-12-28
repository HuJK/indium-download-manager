// A small window that a file can be dragged from, for app.sh (DROP=FILE): drag FILE, in the upper left corner of the screen.
#include <gtk/gtk.h>

static void give(GtkWidget *widget, GdkDragContext *context, GtkSelectionData *data, guint info, guint time, gpointer address) {
    (void) widget, (void) context, (void) info, (void) time;
    gtk_selection_data_set_uris(data, (char *[]) {address, NULL});
}

int main(int count, char **words) {
    gtk_init(&count, &words);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL), *box = gtk_event_box_new();
    gtk_window_set_title(GTK_WINDOW(window), "drag");
    gtk_window_set_decorated(GTK_WINDOW(window), FALSE);
    gtk_window_set_default_size(GTK_WINDOW(window), 60, 60);
    gtk_container_add(GTK_CONTAINER(window), box);
    // As GNOME's and KDE's file managers: for one in a sandbox the file goes by way of the portal.
    GtkTargetEntry offers[] = {{"application/vnd.portal.filetransfer", 0, 0}, {"application/vnd.portal.files", 0, 0}, {"text/uri-list", 0, 0}};
    gtk_drag_source_set(box, GDK_BUTTON1_MASK, offers, 3, GDK_ACTION_COPY);
    g_signal_connect(box, "drag-data-get", G_CALLBACK(give), g_filename_to_uri(words[1], NULL, NULL));
    g_signal_connect(window, "destroy", G_CALLBACK(gtk_main_quit), NULL);
    gtk_window_move(GTK_WINDOW(window), 0, 0);
    gtk_widget_show_all(window);
    gtk_main();
}
