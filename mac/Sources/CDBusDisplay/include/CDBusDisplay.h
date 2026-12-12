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

void vd_dbus_display_free_error(char *message);

#ifdef __cplusplus
}
#endif

#endif
