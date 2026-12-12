#include "include/CDBusDisplay.h"

#include <gio/gio.h>
#include <gio/gunixfdlist.h>
#include <glib.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>

struct VDDbusDisplay {
    GMainContext *context;
    GMainLoop *loop;
    GThread *thread;
    GDBusConnection *bus;
    GDBusConnection *peer;
    gchar *console_path;
    guint listener_reg;
    guint map_reg;
    VDFrameCallback callback;
    void *user_data;
    void *mapped;
    size_t mapped_len;
    size_t mapped_offset;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t format;
    gboolean running;
};

static const char *listener_xml =
    "<node>"
    " <interface name='org.qemu.Display1.Listener'>"
    "  <method name='Scanout'>"
    "   <arg type='u' name='width' direction='in'/>"
    "   <arg type='u' name='height' direction='in'/>"
    "   <arg type='u' name='stride' direction='in'/>"
    "   <arg type='u' name='format' direction='in'/>"
    "   <arg type='ay' name='data' direction='in'/>"
    "  </method>"
    "  <method name='Update'>"
    "   <arg type='i' name='x' direction='in'/>"
    "   <arg type='i' name='y' direction='in'/>"
    "   <arg type='i' name='w' direction='in'/>"
    "   <arg type='i' name='h' direction='in'/>"
    "   <arg type='u' name='stride' direction='in'/>"
    "   <arg type='u' name='format' direction='in'/>"
    "   <arg type='ay' name='data' direction='in'/>"
    "  </method>"
    "  <method name='Disable'/>"
    "  <method name='MouseSet'>"
    "   <arg type='i' name='x' direction='in'/>"
    "   <arg type='i' name='y' direction='in'/>"
    "   <arg type='i' name='on' direction='in'/>"
    "  </method>"
    "  <method name='CursorDefine'>"
    "   <arg type='i' name='width' direction='in'/>"
    "   <arg type='i' name='height' direction='in'/>"
    "   <arg type='i' name='hot_x' direction='in'/>"
    "   <arg type='i' name='hot_y' direction='in'/>"
    "   <arg type='ay' name='data' direction='in'/>"
    "  </method>"
    "  <property name='Interfaces' type='as' access='read'/>"
    " </interface>"
    " <interface name='org.qemu.Display1.Listener.Unix.Map'>"
    "  <method name='ScanoutMap'>"
    "   <arg type='h' name='handle' direction='in'/>"
    "   <arg type='u' name='offset' direction='in'/>"
    "   <arg type='u' name='width' direction='in'/>"
    "   <arg type='u' name='height' direction='in'/>"
    "   <arg type='u' name='stride' direction='in'/>"
    "   <arg type='u' name='format' direction='in'/>"
    "  </method>"
    "  <method name='UpdateMap'>"
    "   <arg type='i' name='x' direction='in'/>"
    "   <arg type='i' name='y' direction='in'/>"
    "   <arg type='i' name='w' direction='in'/>"
    "   <arg type='i' name='h' direction='in'/>"
    "  </method>"
    " </interface>"
    "</node>";

static void set_error(char **error_message, const char *message)
{
    if (error_message != NULL && *error_message == NULL) {
        *error_message = g_strdup(message != NULL ? message : "unknown error");
    }
}

static void emit_frame(VDDbusDisplay *display, const uint8_t *data,
                       uint32_t width, uint32_t height, uint32_t stride,
                       uint32_t format, int32_t x, int32_t y, int32_t w, int32_t h)
{
    if (display->callback == NULL || data == NULL) {
        return;
    }
    display->callback(display->user_data, data, width, height, stride, format, x, y, w, h);
}

static GVariant *get_property(GDBusConnection *connection,
                              const gchar *sender,
                              const gchar *object_path,
                              const gchar *interface_name,
                              const gchar *property_name,
                              GError **error,
                              gpointer user_data)
{
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;
    (void)error;
    (void)user_data;

    if (g_strcmp0(property_name, "Interfaces") == 0) {
        const gchar *interfaces[] = {
            "org.qemu.Display1.Listener.Unix.Map",
            NULL,
        };
        return g_variant_new_strv(interfaces, -1);
    }
    return NULL;
}

static void update_mapping(VDDbusDisplay *display, uint32_t width, uint32_t height,
                           uint32_t stride, uint32_t format, size_t offset,
                           void *mapped, size_t length)
{
    if (display->mapped != NULL) {
        munmap(display->mapped, display->mapped_len);
        display->mapped = NULL;
        display->mapped_len = 0;
    }
    display->mapped = mapped;
    display->mapped_len = length;
    display->mapped_offset = offset;
    display->width = width;
    display->height = height;
    display->stride = stride;
    display->format = format;
}

static void handle_listener_method(GDBusConnection *connection,
                                   const gchar *sender,
                                   const gchar *object_path,
                                   const gchar *interface_name,
                                   const gchar *method_name,
                                   GVariant *parameters,
                                   GDBusMethodInvocation *invocation,
                                   gpointer user_data)
{
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;

    VDDbusDisplay *display = user_data;

    if (g_strcmp0(method_name, "ScanoutMap") == 0) {
        guint32 index = 0, offset = 0, width = 0, height = 0, stride = 0, format = 0;
        g_variant_get(parameters, "(huuuuu)", &index, &offset, &width, &height, &stride, &format);

        GDBusMessage *message = g_dbus_method_invocation_get_message(invocation);
        GUnixFDList *fd_list = g_dbus_message_get_unix_fd_list(message);
        GError *error = NULL;
        int fd = g_unix_fd_list_get(fd_list, index, &error);
        if (fd < 0) {
            g_dbus_method_invocation_return_error(invocation, G_DBUS_ERROR,
                                                  G_DBUS_ERROR_FAILED,
                                                  "ScanoutMap fd: %s",
                                                  error != NULL ? error->message : "missing fd");
            g_clear_error(&error);
            return;
        }

        size_t length = (size_t)offset + (size_t)stride * (size_t)height;
        void *mapped = mmap(NULL, length, PROT_READ, MAP_SHARED, fd, 0);
        close(fd);
        if (mapped == MAP_FAILED) {
            g_dbus_method_invocation_return_error(invocation, G_DBUS_ERROR,
                                                  G_DBUS_ERROR_FAILED,
                                                  "ScanoutMap mmap failed");
            return;
        }

        update_mapping(display, width, height, stride, format, offset, mapped, length);
        emit_frame(display, (const uint8_t *)mapped + offset, width, height, stride,
                   format, 0, 0, (int32_t)width, (int32_t)height);
    } else if (g_strcmp0(method_name, "UpdateMap") == 0) {
        gint32 x = 0, y = 0, w = 0, h = 0;
        g_variant_get(parameters, "(iiii)", &x, &y, &w, &h);
        if (display->mapped != NULL) {
            emit_frame(display, (const uint8_t *)display->mapped + display->mapped_offset,
                       display->width, display->height, display->stride,
                       display->format, x, y, w, h);
        }
    } else if (g_strcmp0(method_name, "Scanout") == 0) {
        guint32 width = 0, height = 0, stride = 0, format = 0;
        GVariant *data = NULL;
        g_variant_get(parameters, "(uuuu@ay)", &width, &height, &stride, &format, &data);
        gsize data_len = 0;
        const uint8_t *bytes = g_variant_get_fixed_array(data, &data_len, sizeof(uint8_t));
        display->width = width;
        display->height = height;
        display->stride = stride;
        display->format = format;
        emit_frame(display, bytes, width, height, stride, format, 0, 0,
                   (int32_t)width, (int32_t)height);
        g_variant_unref(data);
    } else if (g_strcmp0(method_name, "Update") == 0) {
        gint32 x = 0, y = 0, w = 0, h = 0;
        guint32 stride = 0, format = 0;
        GVariant *data = NULL;
        g_variant_get(parameters, "(iiiiuu@ay)", &x, &y, &w, &h, &stride, &format, &data);
        gsize data_len = 0;
        const uint8_t *bytes = g_variant_get_fixed_array(data, &data_len, sizeof(uint8_t));
        /* The `ay` payload only covers the dirty rect, so report the full
         * framebuffer size (when known) and let the client apply x/y/w/h. */
        uint32_t full_width = display->width > 0 ? display->width : (uint32_t)w;
        uint32_t full_height = display->height > 0 ? display->height : (uint32_t)h;
        emit_frame(display, bytes, full_width, full_height, stride, format, x, y, w, h);
        g_variant_unref(data);
    } else if (g_strcmp0(method_name, "Disable") == 0) {
        /* nothing to do */
    }

    g_dbus_method_invocation_return_value(invocation, NULL);
}

static gpointer display_thread(gpointer user_data)
{
    VDDbusDisplay *display = user_data;
    g_main_context_push_thread_default(display->context);
    g_main_loop_run(display->loop);
    g_main_context_pop_thread_default(display->context);
    return NULL;
}

VDDbusDisplay *vd_dbus_display_start(const char *bus_address,
                                     const char *console_path,
                                     VDFrameCallback callback,
                                     void *user_data,
                                     char **error_message)
{
    GError *error = NULL;
    VDDbusDisplay *display = g_new0(VDDbusDisplay, 1);
    display->callback = callback;
    display->user_data = user_data;
    display->console_path = g_strdup(console_path);
    display->context = g_main_context_new();
    g_main_context_push_thread_default(display->context);

    display->bus = g_dbus_connection_new_for_address_sync(
        bus_address,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
        NULL, NULL, &error);
    if (display->bus == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }

    int sockets[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0) {
        set_error(error_message, "socketpair failed");
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }

    GUnixFDList *fd_list = g_unix_fd_list_new();
    if (g_unix_fd_list_append(fd_list, sockets[1], &error) < 0) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        close(sockets[0]);
        close(sockets[1]);
        g_object_unref(fd_list);
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }
    close(sockets[1]);

    GVariant *result = g_dbus_connection_call_with_unix_fd_list_sync(
        display->bus, "org.qemu", console_path, "org.qemu.Display1.Console",
        "RegisterListener", g_variant_new("(h)", 0), G_VARIANT_TYPE("()"),
        G_DBUS_CALL_FLAGS_NONE, -1, fd_list, NULL, NULL, &error);
    g_object_unref(fd_list);
    if (result == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        close(sockets[0]);
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }
    g_variant_unref(result);

    GSocket *socket = g_socket_new_from_fd(sockets[0], &error);
    if (socket == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }
    GSocketConnection *connection = g_socket_connection_factory_create_connection(socket);
    display->peer = g_dbus_connection_new_sync(
        G_IO_STREAM(connection), NULL,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_DELAY_MESSAGE_PROCESSING,
        NULL, NULL, &error);
    if (display->peer == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }

    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(listener_xml, &error);
    if (node == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }

    GDBusInterfaceVTable vtable = {0};
    vtable.method_call = handle_listener_method;
    vtable.get_property = get_property;
    display->listener_reg = g_dbus_connection_register_object(
        display->peer, "/org/qemu/Display1/Listener", node->interfaces[0],
        &vtable, display, NULL, &error);
    if (display->listener_reg == 0) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }

    display->map_reg = g_dbus_connection_register_object(
        display->peer, "/org/qemu/Display1/Listener", node->interfaces[1],
        &vtable, display, NULL, &error);
    if (display->map_reg == 0) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(display->context);
        return NULL;
    }

    g_dbus_node_info_unref(node);
    g_dbus_connection_start_message_processing(display->peer);

    display->loop = g_main_loop_new(display->context, FALSE);
    display->running = TRUE;
    display->thread = g_thread_new("virtdroid-display", display_thread, display);

    g_main_context_pop_thread_default(display->context);
    return display;
}

void vd_dbus_display_stop(VDDbusDisplay *display)
{
    if (display == NULL) {
        return;
    }
    if (display->loop != NULL) {
        g_main_loop_quit(display->loop);
    }
    if (display->thread != NULL) {
        g_thread_join(display->thread);
        display->thread = NULL;
    }
    if (display->mapped != NULL) {
        munmap(display->mapped, display->mapped_len);
        display->mapped = NULL;
    }
    if (display->peer != NULL) {
        g_dbus_connection_close_sync(display->peer, NULL, NULL);
        g_object_unref(display->peer);
        display->peer = NULL;
    }
    if (display->bus != NULL) {
        g_object_unref(display->bus);
        display->bus = NULL;
    }
    if (display->loop != NULL) {
        g_main_loop_unref(display->loop);
        display->loop = NULL;
    }
    if (display->context != NULL) {
        g_main_context_unref(display->context);
        display->context = NULL;
    }
    g_free(display->console_path);
    display->console_path = NULL;
    g_free(display);
}

int vd_dbus_display_set_ui_info(VDDbusDisplay *display,
                                uint32_t width,
                                uint32_t height,
                                char **error_message)
{
    if (display == NULL || display->bus == NULL || display->console_path == NULL) {
        set_error(error_message, "display not connected");
        return 0;
    }
    GError *error = NULL;
    /* SetUIInfo(q width_mm, q height_mm, i xoff, i yoff, u width, u height) */
    guint16 width_mm = (guint16)(width > 0 ? (width * 254 / 3200) : 0);
    guint16 height_mm = (guint16)(height > 0 ? (height * 254 / 3200) : 0);
    GVariant *result = g_dbus_connection_call_sync(
        display->bus,
        "org.qemu",
        display->console_path,
        "org.qemu.Display1.Console",
        "SetUIInfo",
        g_variant_new("(qqiiuu)", width_mm, height_mm, (gint32)0, (gint32)0,
                      (guint32)width, (guint32)height),
        G_VARIANT_TYPE("()"),
        G_DBUS_CALL_FLAGS_NONE,
        2000,
        NULL,
        &error);
    if (result == NULL) {
        set_error(error_message, error != NULL ? error->message : "SetUIInfo failed");
        g_clear_error(&error);
        return 0;
    }
    g_variant_unref(result);
    return 1;
}

void vd_dbus_display_free_error(char *message)
{
    g_free(message);
}

/* MARK: - D-Bus Audio (org.qemu.Display1.AudioOutListener) */

struct VDDbusAudio {
    GMainContext *context;
    GMainLoop *loop;
    GThread *thread;
    GDBusConnection *bus;
    GDBusConnection *peer;
    guint listener_reg;
    VDAudioCallbacks callbacks;
    void *user_data;
};

static const char *audio_out_listener_xml =
    "<node>"
    " <interface name='org.qemu.Display1.AudioOutListener'>"
    "  <method name='Init'>"
    "   <arg type='t' name='id' direction='in'/>"
    "   <arg type='y' name='bits' direction='in'/>"
    "   <arg type='b' name='is_signed' direction='in'/>"
    "   <arg type='b' name='is_float' direction='in'/>"
    "   <arg type='u' name='freq' direction='in'/>"
    "   <arg type='y' name='nchannels' direction='in'/>"
    "   <arg type='u' name='bytes_per_frame' direction='in'/>"
    "   <arg type='u' name='bytes_per_second' direction='in'/>"
    "   <arg type='b' name='be' direction='in'/>"
    "  </method>"
    "  <method name='Fini'>"
    "   <arg type='t' name='id' direction='in'/>"
    "  </method>"
    "  <method name='SetEnabled'>"
    "   <arg type='t' name='id' direction='in'/>"
    "   <arg type='b' name='enabled' direction='in'/>"
    "  </method>"
    "  <method name='SetVolume'>"
    "   <arg type='t' name='id' direction='in'/>"
    "   <arg type='b' name='mute' direction='in'/>"
    "   <arg type='ay' name='volume' direction='in'/>"
    "  </method>"
    "  <method name='Write'>"
    "   <arg type='t' name='id' direction='in'/>"
    "   <arg type='ay' name='data' direction='in'/>"
    "  </method>"
    " </interface>"
    "</node>";

static void handle_audio_method(GDBusConnection *connection,
                                const gchar *sender,
                                const gchar *object_path,
                                const gchar *interface_name,
                                const gchar *method_name,
                                GVariant *parameters,
                                GDBusMethodInvocation *invocation,
                                gpointer user_data)
{
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;

    VDDbusAudio *audio = user_data;

    if (g_strcmp0(method_name, "Init") == 0) {
        guint64 id = 0;
        guchar bits = 0, nchannels = 0;
        gboolean is_signed = FALSE, is_float = FALSE, be = FALSE;
        guint32 freq = 0, bytes_per_frame = 0, bytes_per_second = 0;
        g_variant_get(parameters, "(tybbuyuub)",
                      &id, &bits, &is_signed, &is_float, &freq,
                      &nchannels, &bytes_per_frame, &bytes_per_second, &be);
        if (audio->callbacks.on_init != NULL) {
            audio->callbacks.on_init(audio->user_data, id, bits,
                                     is_signed ? 1 : 0, is_float ? 1 : 0,
                                     freq, nchannels, bytes_per_frame, be ? 1 : 0);
        }
    } else if (g_strcmp0(method_name, "Fini") == 0) {
        guint64 id = 0;
        g_variant_get(parameters, "(t)", &id);
        if (audio->callbacks.on_fini != NULL) {
            audio->callbacks.on_fini(audio->user_data, id);
        }
    } else if (g_strcmp0(method_name, "SetEnabled") == 0) {
        guint64 id = 0;
        gboolean enabled = FALSE;
        g_variant_get(parameters, "(tb)", &id, &enabled);
        if (audio->callbacks.on_enabled != NULL) {
            audio->callbacks.on_enabled(audio->user_data, id, enabled ? 1 : 0);
        }
    } else if (g_strcmp0(method_name, "SetVolume") == 0) {
        guint64 id = 0;
        gboolean mute = FALSE;
        GVariant *vol = NULL;
        g_variant_get(parameters, "(tb@ay)", &id, &mute, &vol);
        gsize len = 0;
        const uint8_t *bytes = g_variant_get_fixed_array(vol, &len, sizeof(uint8_t));
        if (audio->callbacks.on_volume != NULL) {
            audio->callbacks.on_volume(audio->user_data, id, mute ? 1 : 0,
                                       bytes, (uint32_t)len);
        }
        g_variant_unref(vol);
    } else if (g_strcmp0(method_name, "Write") == 0) {
        guint64 id = 0;
        GVariant *data = NULL;
        g_variant_get(parameters, "(t@ay)", &id, &data);
        gsize len = 0;
        const uint8_t *bytes = g_variant_get_fixed_array(data, &len, sizeof(uint8_t));
        if (audio->callbacks.on_write != NULL && bytes != NULL && len > 0) {
            audio->callbacks.on_write(audio->user_data, id, bytes, (uint32_t)len);
        }
        g_variant_unref(data);
    }

    g_dbus_method_invocation_return_value(invocation, NULL);
}

static gpointer audio_thread(gpointer user_data)
{
    VDDbusAudio *audio = user_data;
    g_main_context_push_thread_default(audio->context);
    g_main_loop_run(audio->loop);
    g_main_context_pop_thread_default(audio->context);
    return NULL;
}

VDDbusAudio *vd_dbus_audio_start(const char *bus_address,
                                 const VDAudioCallbacks *callbacks,
                                 void *user_data,
                                 char **error_message)
{
    GError *error = NULL;
    VDDbusAudio *audio = g_new0(VDDbusAudio, 1);
    if (callbacks != NULL) {
        audio->callbacks = *callbacks;
    }
    audio->user_data = user_data;
    audio->context = g_main_context_new();
    g_main_context_push_thread_default(audio->context);

    audio->bus = g_dbus_connection_new_for_address_sync(
        bus_address,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
        NULL, NULL, &error);
    if (audio->bus == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(audio->context);
        vd_dbus_audio_stop(audio);
        return NULL;
    }

    int sockets[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0) {
        set_error(error_message, "audio socketpair failed");
        g_main_context_pop_thread_default(audio->context);
        vd_dbus_audio_stop(audio);
        return NULL;
    }

    GUnixFDList *fd_list = g_unix_fd_list_new();
    if (g_unix_fd_list_append(fd_list, sockets[1], &error) < 0) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        close(sockets[0]);
        close(sockets[1]);
        g_object_unref(fd_list);
        g_main_context_pop_thread_default(audio->context);
        vd_dbus_audio_stop(audio);
        return NULL;
    }
    close(sockets[1]);

    GVariant *result = g_dbus_connection_call_with_unix_fd_list_sync(
        audio->bus, "org.qemu", "/org/qemu/Display1/Audio", "org.qemu.Display1.Audio",
        "RegisterOutListener", g_variant_new("(h)", 0), G_VARIANT_TYPE("()"),
        G_DBUS_CALL_FLAGS_NONE, -1, fd_list, NULL, NULL, &error);
    g_object_unref(fd_list);
    if (result == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        close(sockets[0]);
        g_main_context_pop_thread_default(audio->context);
        vd_dbus_audio_stop(audio);
        return NULL;
    }
    g_variant_unref(result);

    GSocket *socket = g_socket_new_from_fd(sockets[0], &error);
    if (socket == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        close(sockets[0]);
        g_main_context_pop_thread_default(audio->context);
        vd_dbus_audio_stop(audio);
        return NULL;
    }
    GSocketConnection *connection = g_socket_connection_factory_create_connection(socket);
    g_object_unref(socket);
    audio->peer = g_dbus_connection_new_sync(
        G_IO_STREAM(connection), NULL,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_DELAY_MESSAGE_PROCESSING,
        NULL, NULL, &error);
    g_object_unref(connection);
    if (audio->peer == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(audio->context);
        vd_dbus_audio_stop(audio);
        return NULL;
    }

    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(audio_out_listener_xml, &error);
    if (node == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(audio->context);
        vd_dbus_audio_stop(audio);
        return NULL;
    }

    GDBusInterfaceVTable vtable = {0};
    vtable.method_call = handle_audio_method;
    audio->listener_reg = g_dbus_connection_register_object(
        audio->peer, "/org/qemu/Display1/AudioOutListener", node->interfaces[0],
        &vtable, audio, NULL, &error);
    g_dbus_node_info_unref(node);
    if (audio->listener_reg == 0) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(audio->context);
        vd_dbus_audio_stop(audio);
        return NULL;
    }

    g_dbus_connection_start_message_processing(audio->peer);

    audio->loop = g_main_loop_new(audio->context, FALSE);
    audio->thread = g_thread_new("virtdroid-audio", audio_thread, audio);

    g_main_context_pop_thread_default(audio->context);
    return audio;
}

void vd_dbus_audio_stop(VDDbusAudio *audio)
{
    if (audio == NULL) {
        return;
    }
    if (audio->loop != NULL) {
        g_main_loop_quit(audio->loop);
    }
    if (audio->thread != NULL) {
        g_thread_join(audio->thread);
        audio->thread = NULL;
    }
    if (audio->peer != NULL) {
        if (audio->listener_reg != 0) {
            g_dbus_connection_unregister_object(audio->peer, audio->listener_reg);
            audio->listener_reg = 0;
        }
        g_dbus_connection_close_sync(audio->peer, NULL, NULL);
        g_object_unref(audio->peer);
        audio->peer = NULL;
    }
    if (audio->bus != NULL) {
        g_object_unref(audio->bus);
        audio->bus = NULL;
    }
    if (audio->loop != NULL) {
        g_main_loop_unref(audio->loop);
        audio->loop = NULL;
    }
    if (audio->context != NULL) {
        g_main_context_unref(audio->context);
        audio->context = NULL;
    }
    g_free(audio);
}

/* MARK: - D-Bus Clipboard (org.qemu.Display1.Clipboard) */

struct VDDbusClipboard {
    GMainContext *context;
    GMainLoop *loop;
    GThread *thread;
    GDBusConnection *bus;
    guint object_reg;
    GMutex lock;
    gchar *host_text;
    gsize host_len;
    guint32 serial;
    gboolean registered;
    VDClipboardGuestTextCallback on_guest_text;
    void *user_data;
};

static const char *clipboard_xml =
    "<node>"
    " <interface name='org.qemu.Display1.Clipboard'>"
    "  <method name='Register'/>"
    "  <method name='Unregister'/>"
    "  <method name='Grab'>"
    "   <arg type='u' name='selection' direction='in'/>"
    "   <arg type='u' name='serial' direction='in'/>"
    "   <arg type='as' name='mimes' direction='in'/>"
    "  </method>"
    "  <method name='Release'>"
    "   <arg type='u' name='selection' direction='in'/>"
    "  </method>"
    "  <method name='Request'>"
    "   <arg type='u' name='selection' direction='in'/>"
    "   <arg type='as' name='mimes' direction='in'/>"
    "   <arg type='s' name='reply_mime' direction='out'/>"
    "   <arg type='ay' name='data' direction='out'/>"
    "  </method>"
    " </interface>"
    "</node>";

static void clipboard_request_finished(GObject *source_object,
                                       GAsyncResult *res,
                                       gpointer user_data)
{
    VDDbusClipboard *cb = user_data;
    GError *error = NULL;
    GVariant *result = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source_object), res, &error);
    if (result == NULL) {
        g_clear_error(&error);
        return;
    }
    const gchar *mime = NULL;
    GVariant *data = NULL;
    g_variant_get(result, "(&s@ay)", &mime, &data);
    if (data != NULL && cb->on_guest_text != NULL) {
        gsize len = 0;
        const char *bytes = g_variant_get_fixed_array(data, &len, sizeof(uint8_t));
        if (bytes != NULL && len > 0) {
            cb->on_guest_text(cb->user_data, bytes, (uint32_t)len);
        }
    }
    if (data != NULL) {
        g_variant_unref(data);
    }
    g_variant_unref(result);
}

static void handle_clipboard_method(GDBusConnection *connection,
                                    const gchar *sender,
                                    const gchar *object_path,
                                    const gchar *interface_name,
                                    const gchar *method_name,
                                    GVariant *parameters,
                                    GDBusMethodInvocation *invocation,
                                    gpointer user_data)
{
    (void)connection;
    (void)sender;
    (void)object_path;
    (void)interface_name;

    VDDbusClipboard *cb = user_data;

    if (g_strcmp0(method_name, "Grab") == 0) {
        guint32 selection = 0, serial = 0;
        gchar **mimes = NULL;
        g_variant_get(parameters, "(uu^as)", &selection, &serial, &mimes);
        g_mutex_lock(&cb->lock);
        if (serial > cb->serial) {
            cb->serial = serial;
        }
        g_mutex_unlock(&cb->lock);

        gboolean has_text = FALSE;
        if (selection == 0 && mimes != NULL) {
            for (gsize i = 0; mimes[i] != NULL; i++) {
                if (g_strcmp0(mimes[i], "text/plain;charset=utf-8") == 0 ||
                    g_strcmp0(mimes[i], "text/plain") == 0) {
                    has_text = TRUE;
                    break;
                }
            }
        }
        g_strfreev(mimes);
        g_dbus_method_invocation_return_value(invocation, NULL);

        if (has_text && cb->bus != NULL) {
            const gchar *want[] = {"text/plain;charset=utf-8", "text/plain", NULL};
            g_dbus_connection_call(
                cb->bus,
                "org.qemu",
                "/org/qemu/Display1/Clipboard",
                "org.qemu.Display1.Clipboard",
                "Request",
                g_variant_new("(u^as)", (guint32)0, want),
                G_VARIANT_TYPE("(say)"),
                G_DBUS_CALL_FLAGS_NONE,
                2000,
                NULL,
                clipboard_request_finished,
                cb);
        }
        return;
    } else if (g_strcmp0(method_name, "Request") == 0) {
        guint32 selection = 0;
        gchar **mimes = NULL;
        g_variant_get(parameters, "(u^as)", &selection, &mimes);
        g_strfreev(mimes);

        g_mutex_lock(&cb->lock);
        if (selection == 0 && cb->host_text != NULL && cb->host_len > 0) {
            GVariant *bytes = g_variant_new_fixed_array(
                G_VARIANT_TYPE_BYTE, cb->host_text, cb->host_len, sizeof(uint8_t));
            g_mutex_unlock(&cb->lock);
            g_dbus_method_invocation_return_value(
                invocation,
                g_variant_new("(s@ay)", "text/plain;charset=utf-8", bytes));
            return;
        }
        g_mutex_unlock(&cb->lock);
        g_dbus_method_invocation_return_error(
            invocation, G_DBUS_ERROR, G_DBUS_ERROR_FAILED, "clipboard empty");
        return;
    } else if (g_strcmp0(method_name, "Release") == 0 ||
               g_strcmp0(method_name, "Register") == 0 ||
               g_strcmp0(method_name, "Unregister") == 0) {
        g_dbus_method_invocation_return_value(invocation, NULL);
        return;
    }

    g_dbus_method_invocation_return_value(invocation, NULL);
}

static gboolean clipboard_send_grab_idle(gpointer user_data)
{
    VDDbusClipboard *cb = user_data;
    if (cb->bus == NULL) {
        return G_SOURCE_REMOVE;
    }
    g_mutex_lock(&cb->lock);
    if (!cb->registered) {
        g_mutex_unlock(&cb->lock);
        return G_SOURCE_REMOVE;
    }
    cb->serial += 1;
    guint32 serial = cb->serial;
    gboolean has_text = (cb->host_text != NULL && cb->host_len > 0);
    g_mutex_unlock(&cb->lock);

    if (has_text) {
        const gchar *mimes[] = {"text/plain;charset=utf-8", "text/plain", NULL};
        g_dbus_connection_call(
            cb->bus,
            "org.qemu",
            "/org/qemu/Display1/Clipboard",
            "org.qemu.Display1.Clipboard",
            "Grab",
            g_variant_new("(uu^as)", (guint32)0, serial, mimes),
            G_VARIANT_TYPE("()"),
            G_DBUS_CALL_FLAGS_NONE,
            1000,
            NULL,
            NULL,
            NULL);
    } else {
        g_dbus_connection_call(
            cb->bus,
            "org.qemu",
            "/org/qemu/Display1/Clipboard",
            "org.qemu.Display1.Clipboard",
            "Release",
            g_variant_new("(u)", (guint32)0),
            G_VARIANT_TYPE("()"),
            G_DBUS_CALL_FLAGS_NONE,
            1000,
            NULL,
            NULL,
            NULL);
    }
    return G_SOURCE_REMOVE;
}

static gpointer clipboard_thread(gpointer user_data)
{
    VDDbusClipboard *cb = user_data;
    g_main_context_push_thread_default(cb->context);
    g_main_loop_run(cb->loop);
    g_main_context_pop_thread_default(cb->context);
    return NULL;
}

static void clipboard_register_finished(GObject *source_object,
                                        GAsyncResult *res,
                                        gpointer user_data)
{
    VDDbusClipboard *cb = user_data;
    GError *error = NULL;
    GVariant *result = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source_object), res, &error);
    if (result == NULL) {
        g_clear_error(&error);
        return;
    }
    g_variant_unref(result);
    g_mutex_lock(&cb->lock);
    cb->registered = TRUE;
    gboolean has_text = (cb->host_text != NULL && cb->host_len > 0);
    g_mutex_unlock(&cb->lock);
    if (has_text) {
        clipboard_send_grab_idle(cb);
    }
}

static gboolean clipboard_register_idle(gpointer user_data)
{
    VDDbusClipboard *cb = user_data;
    if (cb->bus == NULL) {
        return G_SOURCE_REMOVE;
    }
    g_dbus_connection_call(
        cb->bus,
        "org.qemu",
        "/org/qemu/Display1/Clipboard",
        "org.qemu.Display1.Clipboard",
        "Register",
        NULL,
        G_VARIANT_TYPE("()"),
        G_DBUS_CALL_FLAGS_NONE,
        5000,
        NULL,
        clipboard_register_finished,
        cb);
    return G_SOURCE_REMOVE;
}

VDDbusClipboard *vd_dbus_clipboard_start(const char *bus_address,
                                         VDClipboardGuestTextCallback on_guest_text,
                                         void *user_data,
                                         char **error_message)
{
    GError *error = NULL;
    VDDbusClipboard *cb = g_new0(VDDbusClipboard, 1);
    g_mutex_init(&cb->lock);
    cb->on_guest_text = on_guest_text;
    cb->user_data = user_data;
    cb->context = g_main_context_new();
    g_main_context_push_thread_default(cb->context);

    cb->bus = g_dbus_connection_new_for_address_sync(
        bus_address,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
        NULL, NULL, &error);
    if (cb->bus == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(cb->context);
        vd_dbus_clipboard_stop(cb);
        return NULL;
    }

    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(clipboard_xml, &error);
    if (node == NULL) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(cb->context);
        vd_dbus_clipboard_stop(cb);
        return NULL;
    }

    GDBusInterfaceVTable vtable = {0};
    vtable.method_call = handle_clipboard_method;
    cb->object_reg = g_dbus_connection_register_object(
        cb->bus, "/org/qemu/Display1/Clipboard", node->interfaces[0],
        &vtable, cb, NULL, &error);
    g_dbus_node_info_unref(node);
    if (cb->object_reg == 0) {
        set_error(error_message, error->message);
        g_clear_error(&error);
        g_main_context_pop_thread_default(cb->context);
        vd_dbus_clipboard_stop(cb);
        return NULL;
    }

    /* Start the GLib main loop BEFORE calling Register() because QEMU calls
     * back into our /org/qemu/Display1/Clipboard object while processing it. */
    cb->loop = g_main_loop_new(cb->context, FALSE);
    GSource *reg_source = g_idle_source_new();
    g_source_set_callback(reg_source, clipboard_register_idle, cb, NULL);
    g_source_attach(reg_source, cb->context);
    g_source_unref(reg_source);

    cb->thread = g_thread_new("virtdroid-clipboard", clipboard_thread, cb);

    g_main_context_pop_thread_default(cb->context);
    return cb;
}

void vd_dbus_clipboard_set_host_text(VDDbusClipboard *cb,
                                     const char *utf8_text,
                                     uint32_t length)
{
    if (cb == NULL || cb->context == NULL) {
        return;
    }
    g_mutex_lock(&cb->lock);
    g_free(cb->host_text);
    if (utf8_text != NULL && length > 0) {
        cb->host_text = g_memdup2(utf8_text, length);
        cb->host_len = length;
    } else {
        cb->host_text = NULL;
        cb->host_len = 0;
    }
    g_mutex_unlock(&cb->lock);

    GSource *source = g_idle_source_new();
    g_source_set_callback(source, clipboard_send_grab_idle, cb, NULL);
    g_source_attach(source, cb->context);
    g_source_unref(source);
}

void vd_dbus_clipboard_stop(VDDbusClipboard *cb)
{
    if (cb == NULL) {
        return;
    }
    if (cb->loop != NULL) {
        g_main_loop_quit(cb->loop);
    }
    if (cb->thread != NULL) {
        g_thread_join(cb->thread);
        cb->thread = NULL;
    }
    if (cb->bus != NULL) {
        if (cb->object_reg != 0) {
            GVariant *res = g_dbus_connection_call_sync(
                cb->bus, "org.qemu", "/org/qemu/Display1/Clipboard",
                "org.qemu.Display1.Clipboard", "Unregister", NULL,
                G_VARIANT_TYPE("()"), G_DBUS_CALL_FLAGS_NONE, 500, NULL, NULL);
            if (res != NULL) {
                g_variant_unref(res);
            }
            g_dbus_connection_unregister_object(cb->bus, cb->object_reg);
            cb->object_reg = 0;
        }
        g_object_unref(cb->bus);
        cb->bus = NULL;
    }
    if (cb->loop != NULL) {
        g_main_loop_unref(cb->loop);
        cb->loop = NULL;
    }
    if (cb->context != NULL) {
        g_main_context_unref(cb->context);
        cb->context = NULL;
    }
    g_mutex_lock(&cb->lock);
    g_free(cb->host_text);
    cb->host_text = NULL;
    cb->host_len = 0;
    g_mutex_unlock(&cb->lock);
    g_mutex_clear(&cb->lock);
    g_free(cb);
}
