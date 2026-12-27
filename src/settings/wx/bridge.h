// Private UI boundary. All functions run on the supervisor thread. Identifiers
// are static ASCII names; label and choice strings are borrowed UTF-8.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct YasspWxView YasspWxView;

typedef enum {
    YWX_LANGUAGE, YWX_CHECK, YWX_NOTE, YWX_SLIDER, YWX_BUTTON,
    YWX_PAIR, YWX_VERSION, YWX_BUILD, YWX_BACKEND, YWX_STATUS
} YasspWxKind;

typedef struct {
    YasspWxKind kind;
    const char *id;
    const char *other;
    int min;
    int max;
} YasspWxRow;

// A zero result from any fallible operation means failure. A nullptr from
// poll means idle. No native widget or C++ exception crosses this boundary.
typedef struct {
    YasspWxView *(*create)(void);
    void (*destroy)(YasspWxView *);
    int (*page)(YasspWxView *, const char *id, const char *heading_id);
    int (*section)(YasspWxView *, const char *id);
    int (*row)(YasspWxView *, const YasspWxRow *);
    int (*finish)(YasspWxView *);
    void (*present)(YasspWxView *);
    uintptr_t (*handle)(YasspWxView *);
    void (*enable)(YasspWxView *, int enabled, unsigned held_keycode);
    int (*label)(YasspWxView *, const char *id, const char *text);
    int (*categories)(YasspWxView *, const char *const *ids, const char *const *names, int count, const char *selected_id);
    void (*show_page)(YasspWxView *, const char *id);
    void (*set_value)(YasspWxView *, const char *id, int value);
    int (*get_value)(YasspWxView *, const char *id);
    int (*languages)(YasspWxView *, const char *const *names, int count, int selected);
    int (*selected_language)(YasspWxView *);
    const char *(*poll)(YasspWxView *);
    const char *(*take_drop)(YasspWxView *);
    int (*copy)(YasspWxView *, const char *text);
    int (*open_url)(YasspWxView *, const char *url);
} YasspWxApi;

#ifdef _WIN32
#define YWX_EXPORT __declspec(dllexport)
#else
#define YWX_EXPORT __attribute__((visibility("default")))
#endif
YWX_EXPORT const YasspWxApi *yassp_wx_api_v1(void);

#ifdef __cplusplus
}
#endif
