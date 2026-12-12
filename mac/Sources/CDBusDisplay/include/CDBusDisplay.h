#ifndef VIRT_DROID_CDBUS_DISPLAY_H
#define VIRT_DROID_CDBUS_DISPLAY_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VDDbusDisplay VDDbusDisplay;

typedef void (*VDFrameCallback)(void *user_data,
                                const uint8_t *data,
                                uint32_t width,
                                uint32_t height,
                                uint32_t stride,
                                uint32_t pixman_format,
                                int32_t x,
                                int32_t y,
                                int32_t w,
                                int32_t h);

VDDbusDisplay *vd_dbus_display_start(const char *bus_address,
                                     const char *console_path,
                                     VDFrameCallback callback,
                                     void *user_data,
                                     char **error_message);

void vd_dbus_display_stop(VDDbusDisplay *display);

int vd_dbus_display_set_ui_info(VDDbusDisplay *display,
                                uint32_t width,
                                uint32_t height,
                                char **error_message);

void vd_dbus_display_free_error(char *message);

typedef struct VDDbusAudio VDDbusAudio;

typedef void (*VDAudioInitCallback)(void *user_data,
                                    uint64_t stream_id,
                                    uint8_t bits,
                                    int is_signed,
                                    int is_float,
                                    uint32_t freq,
                                    uint8_t nchannels,
                                    uint32_t bytes_per_frame,
                                    int big_endian);

typedef void (*VDAudioFiniCallback)(void *user_data, uint64_t stream_id);

typedef void (*VDAudioEnabledCallback)(void *user_data, uint64_t stream_id, int enabled);

typedef void (*VDAudioVolumeCallback)(void *user_data,
                                      uint64_t stream_id,
                                      int mute,
                                      const uint8_t *volume,
                                      uint32_t volume_len);

typedef void (*VDAudioWriteCallback)(void *user_data,
                                     uint64_t stream_id,
                                     const uint8_t *data,
                                     uint32_t length);

typedef struct VDAudioCallbacks {
    VDAudioInitCallback on_init;
    VDAudioFiniCallback on_fini;
    VDAudioEnabledCallback on_enabled;
    VDAudioVolumeCallback on_volume;
    VDAudioWriteCallback on_write;
} VDAudioCallbacks;

VDDbusAudio *vd_dbus_audio_start(const char *bus_address,
                                 const VDAudioCallbacks *callbacks,
                                 void *user_data,
                                 char **error_message);

void vd_dbus_audio_stop(VDDbusAudio *audio);

typedef struct VDDbusClipboard VDDbusClipboard;

typedef void (*VDClipboardGuestTextCallback)(void *user_data,
                                             const char *utf8_text,
                                             uint32_t length);

VDDbusClipboard *vd_dbus_clipboard_start(const char *bus_address,
                                         VDClipboardGuestTextCallback on_guest_text,
                                         void *user_data,
                                         char **error_message);

void vd_dbus_clipboard_set_host_text(VDDbusClipboard *clipboard,
                                     const char *utf8_text,
                                     uint32_t length);

void vd_dbus_clipboard_stop(VDDbusClipboard *clipboard);

#ifdef __cplusplus
}
#endif

#endif
