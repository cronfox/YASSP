/* YASSP Shell Extension, discussion draft 0. NOT a stable ABI or a UKADOC
 * protocol. This header describes a third-party renderer, not a model SDK.
 * Native endianness, same architecture, C calling convention. No autoloading.
 */
#ifndef YASSP_DRAFT_SHELL_EXTENSION_H
#define YASSP_DRAFT_SHELL_EXTENSION_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define YASSP_SHELL_DRAFT_VERSION 0u

/* Paths and names are UTF-8, length in bytes, without a trailing NUL. */
typedef struct {
    const char *data;
    uint32_t size;
} YasspShellString;

typedef struct {
    uint32_t animation;
    uint32_t pattern;
} YasspShellTrack;

/* One scope per renderer instance. Input arrays are borrowed during render. */
typedef struct {
    uint32_t size;
    uint32_t surface;
    uint64_t monotonic_ms;
    const uint32_t *binds;
    uint32_t bind_count;
    const uint32_t *unbinds;
    uint32_t unbind_count;
    const YasspShellTrack *tracks;
    uint32_t track_count;
} YasspShellState;

/* Upper-left origin, unscaled straight RGBA8. The provider owns the memory
 * through release_frame. Stride is in bytes and must be >= 4 * width.
 * A zero next_frame_ms means redraw only on a state change. */
typedef struct {
    uint32_t size;
    const uint8_t *rgba;
    uint32_t width, height, stride;
    int32_t origin_x, origin_y;
    uint64_t next_frame_ms;
    void *token;
} YasspShellFrame;

/* Candidate interface supplied by the external renderer. Calls on an instance
 * are serialized. Status 0 means success, positive means unsupported, negative
 * means failure. No exception may cross this boundary. All returned strings
 * are borrowed until the corresponding frame is released. */
typedef struct {
    uint32_t version;
    uint32_t size;
    int32_t (*open)(YasspShellString shell_root, uint32_t scope, void **instance);
    int32_t (*render)(void *instance, const YasspShellState *state, YasspShellFrame *out);
    int32_t (*hit)(void *instance, const YasspShellFrame *frame, int32_t x, int32_t y, YasspShellString *region);
    void (*release_frame)(void *instance, YasspShellFrame *frame);
    void (*close)(void *instance);
} YasspShellExtension;

/* Query signature only. The draft does not assign a DLL export or IPC name. */
typedef const YasspShellExtension *(*YasspQueryShellExtension)(uint32_t version);

#ifdef __cplusplus
}
#endif
#endif
