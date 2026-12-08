#include <gio/gio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

typedef void (*YthcThemeChangedCb)(void *userdata);
typedef void (*YthcPortalAppearanceCb)(int color_scheme, int has_accent, double r, double g, double b, void *userdata);

typedef struct {
    GFileMonitor *current_monitor;
    GFileMonitor *theme_monitor;
    GDBusConnection *bus;
    guint portal_sub_id;
    guint debounce_id;
    YthcThemeChangedCb on_theme_changed;
    YthcPortalAppearanceCb on_portal_changed;
    void *userdata;
} YthcDesktopWatch;

static gboolean emit_debounced_theme(gpointer user_data) {
    YthcDesktopWatch *w = (YthcDesktopWatch *)user_data;
    w->debounce_id = 0;
    if (w->on_theme_changed)
        w->on_theme_changed(w->userdata);
    return G_SOURCE_REMOVE;
}

static void schedule_theme_reload(YthcDesktopWatch *w) {
    if (!w)
        return;
    if (w->debounce_id != 0)
        g_source_remove(w->debounce_id);
    w->debounce_id = g_timeout_add(120, emit_debounced_theme, w);
}

static void on_file_changed(
    GFileMonitor *monitor,
    GFile *file,
    GFile *other_file,
    GFileMonitorEvent event_type,
    gpointer user_data
) {
    (void)monitor;
    (void)file;
    (void)other_file;
    if (event_type == G_FILE_MONITOR_EVENT_CHANGED
        || event_type == G_FILE_MONITOR_EVENT_CREATED
        || event_type == G_FILE_MONITOR_EVENT_MOVED_IN
        || event_type == G_FILE_MONITOR_EVENT_ATTRIBUTE_CHANGED
        || event_type == G_FILE_MONITOR_EVENT_CHANGES_DONE_HINT) {
        schedule_theme_reload((YthcDesktopWatch *)user_data);
    }
}

static void read_portal_appearance(YthcDesktopWatch *w) {
    if (!w || !w->bus || !w->on_portal_changed)
        return;

    int color_scheme = 0; /* 0 = no pref, 1 = dark, 2 = light */
    int has_accent = 0;
    double r = 0.0, g = 0.0, b = 0.0;

    GVariant *res = g_dbus_connection_call_sync(
        w->bus,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.Settings",
        "ReadOne",
        g_variant_new("(ss)", "org.freedesktop.appearance", "color-scheme"),
        G_VARIANT_TYPE("(v)"),
        G_DBUS_CALL_FLAGS_NONE,
        400,
        NULL,
        NULL
    );
    if (res) {
        GVariant *inner = NULL;
        g_variant_get(res, "(v)", &inner);
        if (inner && g_variant_is_of_type(inner, G_VARIANT_TYPE_UINT32))
            color_scheme = (int)g_variant_get_uint32(inner);
        if (inner)
            g_variant_unref(inner);
        g_variant_unref(res);
    }

    GVariant *accent_res = g_dbus_connection_call_sync(
        w->bus,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.Settings",
        "ReadOne",
        g_variant_new("(ss)", "org.freedesktop.appearance", "accent-color"),
        G_VARIANT_TYPE("(v)"),
        G_DBUS_CALL_FLAGS_NONE,
        400,
        NULL,
        NULL
    );
    if (accent_res) {
        GVariant *inner = NULL;
        g_variant_get(accent_res, "(v)", &inner);
        if (inner && g_variant_is_of_type(inner, G_VARIANT_TYPE("(ddd)"))) {
            g_variant_get(inner, "(ddd)", &r, &g, &b);
            if (r >= 0.0 && r <= 1.0 && g >= 0.0 && g <= 1.0 && b >= 0.0 && b <= 1.0)
                has_accent = 1;
        }
        if (inner)
            g_variant_unref(inner);
        g_variant_unref(accent_res);
    }

    w->on_portal_changed(color_scheme, has_accent, r, g, b, w->userdata);
}

static void on_portal_setting_changed(
    GDBusConnection *connection,
    const gchar *sender_name,
    const gchar *object_path,
    const gchar *interface_name,
    const gchar *signal_name,
    GVariant *parameters,
    gpointer user_data
) {
    (void)connection;
    (void)sender_name;
    (void)object_path;
    (void)interface_name;
    (void)signal_name;

    YthcDesktopWatch *w = (YthcDesktopWatch *)user_data;
    if (!w || !parameters)
        return;

    const gchar *ns = NULL;
    const gchar *key = NULL;
    GVariant *val = NULL;
    g_variant_get(parameters, "(&s&sv)", &ns, &key, &val);
    if (val)
        g_variant_unref(val);

    if (g_strcmp0(ns, "org.freedesktop.appearance") == 0
        && (g_strcmp0(key, "color-scheme") == 0 || g_strcmp0(key, "accent-color") == 0)) {
        read_portal_appearance(w);
    }
}

YthcDesktopWatch *ythc_desktop_watch_new(
    const char *omarchy_current_dir,
    const char *omarchy_theme_dir,
    YthcThemeChangedCb on_theme_changed,
    YthcPortalAppearanceCb on_portal_changed,
    void *userdata
) {
    YthcDesktopWatch *w = g_new0(YthcDesktopWatch, 1);
    w->on_theme_changed = on_theme_changed;
    w->on_portal_changed = on_portal_changed;
    w->userdata = userdata;

    if (omarchy_current_dir && omarchy_current_dir[0] != '\0') {
        GFile *dir = g_file_new_for_path(omarchy_current_dir);
        w->current_monitor = g_file_monitor_directory(dir, G_FILE_MONITOR_NONE, NULL, NULL);
        if (w->current_monitor)
            g_signal_connect(w->current_monitor, "changed", G_CALLBACK(on_file_changed), w);
        g_object_unref(dir);
    }

    if (omarchy_theme_dir && omarchy_theme_dir[0] != '\0') {
        GFile *tdir = g_file_new_for_path(omarchy_theme_dir);
        w->theme_monitor = g_file_monitor_directory(tdir, G_FILE_MONITOR_NONE, NULL, NULL);
        if (w->theme_monitor)
            g_signal_connect(w->theme_monitor, "changed", G_CALLBACK(on_file_changed), w);
        g_object_unref(tdir);
    }

    w->bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (w->bus) {
        w->portal_sub_id = g_dbus_connection_signal_subscribe(
            w->bus,
            "org.freedesktop.portal.Desktop",
            "org.freedesktop.portal.Settings",
            "SettingChanged",
            "/org/freedesktop/portal/desktop",
            NULL,
            G_DBUS_SIGNAL_FLAGS_NONE,
            on_portal_setting_changed,
            w,
            NULL
        );
        read_portal_appearance(w);
    }

    return w;
}

void ythc_desktop_watch_free(YthcDesktopWatch *w) {
    if (!w)
        return;
    if (w->debounce_id != 0) {
        g_source_remove(w->debounce_id);
        w->debounce_id = 0;
    }
    if (w->current_monitor) {
        g_file_monitor_cancel(w->current_monitor);
        g_object_unref(w->current_monitor);
        w->current_monitor = NULL;
    }
    if (w->theme_monitor) {
        g_file_monitor_cancel(w->theme_monitor);
        g_object_unref(w->theme_monitor);
        w->theme_monitor = NULL;
    }
    if (w->bus) {
        if (w->portal_sub_id != 0) {
            g_dbus_connection_signal_unsubscribe(w->bus, w->portal_sub_id);
            w->portal_sub_id = 0;
        }
        g_object_unref(w->bus);
        w->bus = NULL;
    }
    g_free(w);
}

int ythc_dbus_pump(int max_iterations) {
    int count = 0;
    if (max_iterations <= 0)
        max_iterations = 32;
    while (count < max_iterations && g_main_context_iteration(NULL, FALSE)) {
        count++;
    }
    return count;
}

int ythc_file_mode(const char *path) {
    if (!path)
        return -1;
    struct stat st;
    if (stat(path, &st) != 0)
        return -1;
    return (int)(st.st_mode & 0777);
}
