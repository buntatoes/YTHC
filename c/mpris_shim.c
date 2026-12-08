#include <gio/gio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    void (*on_play_pause)(void *userdata);
    void (*on_play)(void *userdata);
    void (*on_pause)(void *userdata);
    void (*on_next)(void *userdata);
    void (*on_previous)(void *userdata);
    void (*on_stop)(void *userdata);
    void (*on_quit)(void *userdata);
    void (*on_raise)(void *userdata);
    void (*on_set_volume)(double volume, void *userdata);
    void (*on_seek)(int64_t offset_us, void *userdata);
    void (*on_set_position)(int64_t pos_us, void *userdata);
    void *userdata;
} YthcMprisCallbacks;

typedef struct {
    guint owner_id;
    guint root_reg_id;
    guint player_reg_id;
    GDBusConnection *connection;
    GDBusNodeInfo *introspection_data;
    YthcMprisCallbacks callbacks;
    char *playback_status;
    double volume;
    int64_t position_us;
    char *track_id;
    char *title;
    char *artist;
    char *album;
    char *url;
    char *art_url;
    int64_t length_us;
    GMutex lock;
} YthcMpris;

static const gchar MPRIS_XML[] =
    "<node>"
    "  <interface name='org.mpris.MediaPlayer2'>"
    "    <method name='Raise'/>"
    "    <method name='Quit'/>"
    "    <property type='b' name='CanQuit' access='read'/>"
    "    <property type='b' name='CanRaise' access='read'/>"
    "    <property type='b' name='HasTrackList' access='read'/>"
    "    <property type='s' name='Identity' access='read'/>"
    "    <property type='s' name='DesktopEntry' access='read'/>"
    "    <property type='as' name='SupportedUriSchemes' access='read'/>"
    "    <property type='as' name='SupportedMimeTypes' access='read'/>"
    "  </interface>"
    "  <interface name='org.mpris.MediaPlayer2.Player'>"
    "    <method name='Next'/>"
    "    <method name='Previous'/>"
    "    <method name='Pause'/>"
    "    <method name='PlayPause'/>"
    "    <method name='Stop'/>"
    "    <method name='Play'/>"
    "    <method name='Seek'><arg direction='in' type='x' name='Offset'/></method>"
    "    <method name='SetPosition'><arg direction='in' type='o' name='TrackId'/><arg direction='in' type='x' name='Position'/></method>"
    "    <property type='s' name='PlaybackStatus' access='read'/>"
    "    <property type='d' name='Rate' access='read'/>"
    "    <property type='a{sv}' name='Metadata' access='read'/>"
    "    <property type='d' name='Volume' access='readwrite'/>"
    "    <property type='x' name='Position' access='read'/>"
    "    <property type='d' name='MinimumRate' access='read'/>"
    "    <property type='d' name='MaximumRate' access='read'/>"
    "    <property type='b' name='CanGoNext' access='read'/>"
    "    <property type='b' name='CanGoPrevious' access='read'/>"
    "    <property type='b' name='CanPlay' access='read'/>"
    "    <property type='b' name='CanPause' access='read'/>"
    "    <property type='b' name='CanSeek' access='read'/>"
    "    <property type='b' name='CanControl' access='read'/>"
    "  </interface>"
    "</node>";

static char *dup_or_empty(const char *s) {
    return g_strdup(s ? s : "");
}

static GVariant *build_metadata_locked(YthcMpris *m) {
    GVariantBuilder builder;
    g_variant_builder_init(&builder, G_VARIANT_TYPE("a{sv}"));

    if (m->track_id && m->track_id[0] != '\0') {
        g_variant_builder_add(&builder, "{sv}", "mpris:trackid", g_variant_new_object_path(m->track_id));
        g_variant_builder_add(&builder, "{sv}", "xesam:title", g_variant_new_string(m->title ? m->title : ""));

        GVariantBuilder artists;
        g_variant_builder_init(&artists, G_VARIANT_TYPE("as"));
        g_variant_builder_add(&artists, "s", m->artist ? m->artist : "");
        g_variant_builder_add(&builder, "{sv}", "xesam:artist", g_variant_builder_end(&artists));

        if (m->url && m->url[0] != '\0')
            g_variant_builder_add(&builder, "{sv}", "xesam:url", g_variant_new_string(m->url));
        if (m->album && m->album[0] != '\0')
            g_variant_builder_add(&builder, "{sv}", "xesam:album", g_variant_new_string(m->album));
        if (m->length_us > 0)
            g_variant_builder_add(&builder, "{sv}", "mpris:length", g_variant_new_int64(m->length_us));
        if (m->art_url && m->art_url[0] != '\0')
            g_variant_builder_add(&builder, "{sv}", "mpris:artUrl", g_variant_new_string(m->art_url));
    }

    return g_variant_builder_end(&builder);
}

static void handle_root_method(
    GDBusConnection *connection,
    const gchar *sender,
    const gchar *object_path,
    const gchar *interface_name,
    const gchar *method_name,
    GVariant *parameters,
    GDBusMethodInvocation *invocation,
    gpointer user_data
) {
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;
    (void)parameters;

    YthcMpris *m = (YthcMpris *)user_data;
    if (g_strcmp0(method_name, "Raise") == 0) {
        if (m->callbacks.on_raise)
            m->callbacks.on_raise(m->callbacks.userdata);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else if (g_strcmp0(method_name, "Quit") == 0) {
        if (m->callbacks.on_quit)
            m->callbacks.on_quit(m->callbacks.userdata);
        g_dbus_method_invocation_return_value(invocation, NULL);
    } else {
        g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method");
    }
}

static GVariant *handle_root_get_property(
    GDBusConnection *connection,
    const gchar *sender,
    const gchar *object_path,
    const gchar *interface_name,
    const gchar *property_name,
    GError **error,
    gpointer user_data
) {
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;
    (void)error;
    (void)user_data;

    if (g_strcmp0(property_name, "CanQuit") == 0)
        return g_variant_new_boolean(TRUE);
    if (g_strcmp0(property_name, "CanRaise") == 0)
        return g_variant_new_boolean(TRUE);
    if (g_strcmp0(property_name, "HasTrackList") == 0)
        return g_variant_new_boolean(FALSE);
    if (g_strcmp0(property_name, "Identity") == 0)
        return g_variant_new_string("YTHC");
    if (g_strcmp0(property_name, "DesktopEntry") == 0)
        return g_variant_new_string("org.ythc.Player");
    if (g_strcmp0(property_name, "SupportedUriSchemes") == 0) {
        const gchar *schemes[] = {"https", NULL};
        return g_variant_new_strv(schemes, -1);
    }
    if (g_strcmp0(property_name, "SupportedMimeTypes") == 0) {
        const gchar *mimes[] = {"audio/mpeg", "audio/mp4", "audio/webm", NULL};
        return g_variant_new_strv(mimes, -1);
    }
    return NULL;
}

static void handle_player_method(
    GDBusConnection *connection,
    const gchar *sender,
    const gchar *object_path,
    const gchar *interface_name,
    const gchar *method_name,
    GVariant *parameters,
    GDBusMethodInvocation *invocation,
    gpointer user_data
) {
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;

    YthcMpris *m = (YthcMpris *)user_data;
    if (g_strcmp0(method_name, "Next") == 0) {
        if (m->callbacks.on_next)
            m->callbacks.on_next(m->callbacks.userdata);
    } else if (g_strcmp0(method_name, "Previous") == 0) {
        if (m->callbacks.on_previous)
            m->callbacks.on_previous(m->callbacks.userdata);
    } else if (g_strcmp0(method_name, "Pause") == 0) {
        if (m->callbacks.on_pause)
            m->callbacks.on_pause(m->callbacks.userdata);
    } else if (g_strcmp0(method_name, "PlayPause") == 0) {
        if (m->callbacks.on_play_pause)
            m->callbacks.on_play_pause(m->callbacks.userdata);
    } else if (g_strcmp0(method_name, "Stop") == 0) {
        if (m->callbacks.on_stop)
            m->callbacks.on_stop(m->callbacks.userdata);
    } else if (g_strcmp0(method_name, "Play") == 0) {
        if (m->callbacks.on_play)
            m->callbacks.on_play(m->callbacks.userdata);
    } else if (g_strcmp0(method_name, "Seek") == 0) {
        int64_t offset = 0;
        g_variant_get(parameters, "(x)", &offset);
        if (m->callbacks.on_seek)
            m->callbacks.on_seek(offset, m->callbacks.userdata);
    } else if (g_strcmp0(method_name, "SetPosition") == 0) {
        const gchar *track_id = NULL;
        int64_t pos = 0;
        g_variant_get(parameters, "(&ox)", &track_id, &pos);
        if (m->callbacks.on_set_position)
            m->callbacks.on_set_position(pos, m->callbacks.userdata);
    } else {
        g_dbus_method_invocation_return_dbus_error(invocation, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method");
        return;
    }

    g_dbus_method_invocation_return_value(invocation, NULL);
}

static GVariant *handle_player_get_property(
    GDBusConnection *connection,
    const gchar *sender,
    const gchar *object_path,
    const gchar *interface_name,
    const gchar *property_name,
    GError **error,
    gpointer user_data
) {
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;
    (void)error;

    YthcMpris *m = (YthcMpris *)user_data;
    g_mutex_lock(&m->lock);

    GVariant *res = NULL;
    if (g_strcmp0(property_name, "PlaybackStatus") == 0)
        res = g_variant_new_string(m->playback_status ? m->playback_status : "Stopped");
    else if (g_strcmp0(property_name, "Rate") == 0)
        res = g_variant_new_double(1.0);
    else if (g_strcmp0(property_name, "Metadata") == 0)
        res = build_metadata_locked(m);
    else if (g_strcmp0(property_name, "Volume") == 0)
        res = g_variant_new_double(m->volume);
    else if (g_strcmp0(property_name, "Position") == 0)
        res = g_variant_new_int64(m->position_us);
    else if (g_strcmp0(property_name, "MinimumRate") == 0)
        res = g_variant_new_double(1.0);
    else if (g_strcmp0(property_name, "MaximumRate") == 0)
        res = g_variant_new_double(1.0);
    else if (g_strcmp0(property_name, "CanGoNext") == 0)
        res = g_variant_new_boolean(TRUE);
    else if (g_strcmp0(property_name, "CanGoPrevious") == 0)
        res = g_variant_new_boolean(TRUE);
    else if (g_strcmp0(property_name, "CanPlay") == 0)
        res = g_variant_new_boolean(TRUE);
    else if (g_strcmp0(property_name, "CanPause") == 0)
        res = g_variant_new_boolean(TRUE);
    else if (g_strcmp0(property_name, "CanSeek") == 0)
        res = g_variant_new_boolean(TRUE);
    else if (g_strcmp0(property_name, "CanControl") == 0)
        res = g_variant_new_boolean(TRUE);

    g_mutex_unlock(&m->lock);
    return res;
}

static gboolean handle_player_set_property(
    GDBusConnection *connection,
    const gchar *sender,
    const gchar *object_path,
    const gchar *interface_name,
    const gchar *property_name,
    GVariant *value,
    GError **error,
    gpointer user_data
) {
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;
    (void)error;

    YthcMpris *m = (YthcMpris *)user_data;
    if (g_strcmp0(property_name, "Volume") == 0) {
        double v = g_variant_get_double(value);
        if (v < 0.0) v = 0.0;
        if (v > 1.0) v = 1.0;
        g_mutex_lock(&m->lock);
        m->volume = v;
        g_mutex_unlock(&m->lock);
        if (m->callbacks.on_set_volume)
            m->callbacks.on_set_volume(v, m->callbacks.userdata);
        return TRUE;
    }
    return FALSE;
}

static const GDBusInterfaceVTable ROOT_VTABLE = {
    handle_root_method,
    handle_root_get_property,
    NULL,
    {0}
};

static const GDBusInterfaceVTable PLAYER_VTABLE = {
    handle_player_method,
    handle_player_get_property,
    handle_player_set_property,
    {0}
};

static void on_bus_acquired(GDBusConnection *connection, const gchar *name, gpointer user_data) {
    (void)name;
    YthcMpris *m = (YthcMpris *)user_data;
    m->connection = connection;

    if (!m->introspection_data)
        return;

    m->root_reg_id = g_dbus_connection_register_object(
        connection,
        "/org/mpris/MediaPlayer2",
        m->introspection_data->interfaces[0],
        &ROOT_VTABLE,
        m,
        NULL,
        NULL
    );

    m->player_reg_id = g_dbus_connection_register_object(
        connection,
        "/org/mpris/MediaPlayer2",
        m->introspection_data->interfaces[1],
        &PLAYER_VTABLE,
        m,
        NULL,
        NULL
    );
}

YthcMpris *ythc_mpris_new(const YthcMprisCallbacks *callbacks) {
    YthcMpris *m = g_new0(YthcMpris, 1);
    g_mutex_init(&m->lock);
    m->callbacks = *callbacks;
    m->playback_status = g_strdup("Stopped");
    m->volume = 0.8;
    m->introspection_data = g_dbus_node_info_new_for_xml(MPRIS_XML, NULL);
    return m;
}

int ythc_mpris_start(YthcMpris *m) {
    if (!m)
        return 0;
    if (m->owner_id != 0)
        return 1;

    m->owner_id = g_bus_own_name(
        G_BUS_TYPE_SESSION,
        "org.mpris.MediaPlayer2.ythc",
        G_BUS_NAME_OWNER_FLAGS_NONE,
        on_bus_acquired,
        NULL,
        NULL,
        m,
        NULL
    );
    return m->owner_id != 0 ? 1 : 0;
}

void ythc_mpris_update(
    YthcMpris *m,
    const char *status,
    double volume,
    int64_t position_us,
    const char *track_id,
    const char *title,
    const char *artist,
    const char *album,
    const char *url,
    const char *art_url,
    int64_t length_us
) {
    if (!m)
        return;

    if (volume < 0.0) volume = 0.0;
    if (volume > 1.0) volume = 1.0;

    g_mutex_lock(&m->lock);
    g_free(m->playback_status);
    m->playback_status = dup_or_empty(status ? status : "Stopped");
    m->volume = volume;
    m->position_us = position_us;

    g_free(m->track_id);
    g_free(m->title);
    g_free(m->artist);
    g_free(m->album);
    g_free(m->url);
    g_free(m->art_url);

    m->track_id = dup_or_empty(track_id);
    m->title = dup_or_empty(title);
    m->artist = dup_or_empty(artist);
    m->album = dup_or_empty(album);
    m->url = dup_or_empty(url);
    m->art_url = dup_or_empty(art_url);
    m->length_us = length_us;

    GDBusConnection *conn = m->connection;
    GVariant *changed = NULL;
    if (conn) {
        GVariantBuilder b;
        g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));
        g_variant_builder_add(&b, "{sv}", "PlaybackStatus", g_variant_new_string(m->playback_status));
        g_variant_builder_add(&b, "{sv}", "Metadata", build_metadata_locked(m));
        g_variant_builder_add(&b, "{sv}", "Volume", g_variant_new_double(m->volume));
        changed = g_variant_ref_sink(g_variant_builder_end(&b));
    }
    g_mutex_unlock(&m->lock);

    if (conn && changed) {
        GVariantBuilder inv;
        g_variant_builder_init(&inv, G_VARIANT_TYPE("as"));
        g_dbus_connection_emit_signal(
            conn,
            NULL,
            "/org/mpris/MediaPlayer2",
            "org.freedesktop.DBus.Properties",
            "PropertiesChanged",
            g_variant_new("(s@a{sv}@as)", "org.mpris.MediaPlayer2.Player", changed, g_variant_builder_end(&inv)),
            NULL
        );
        g_variant_unref(changed);
    }
}

void ythc_mpris_update_position(YthcMpris *m, int64_t position_us) {
    if (!m)
        return;
    g_mutex_lock(&m->lock);
    m->position_us = position_us;
    g_mutex_unlock(&m->lock);
}

void ythc_mpris_stop(YthcMpris *m) {
    if (!m)
        return;

    if (m->connection) {
        if (m->root_reg_id) {
            g_dbus_connection_unregister_object(m->connection, m->root_reg_id);
            m->root_reg_id = 0;
        }
        if (m->player_reg_id) {
            g_dbus_connection_unregister_object(m->connection, m->player_reg_id);
            m->player_reg_id = 0;
        }
        m->connection = NULL;
    }

    if (m->owner_id) {
        g_bus_unown_name(m->owner_id);
        m->owner_id = 0;
    }
}

void ythc_mpris_free(YthcMpris *m) {
    if (!m)
        return;
    ythc_mpris_stop(m);
    if (m->introspection_data) {
        g_dbus_node_info_unref(m->introspection_data);
        m->introspection_data = NULL;
    }
    g_free(m->playback_status);
    g_free(m->track_id);
    g_free(m->title);
    g_free(m->artist);
    g_free(m->album);
    g_free(m->url);
    g_free(m->art_url);
    g_mutex_clear(&m->lock);
    g_free(m);
}
