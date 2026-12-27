#pragma once
#include "explorer.h"

typedef struct YasspInspector YasspInspector;
typedef enum {
    YINS_IDLE, YINS_CLOSE, YINS_REFRESH, YINS_LOG, YINS_DEBUG,
    YINS_READ_LOG, YINS_PREVIEW, YINS_GET, YINS_NOTIFY, YINS_SCRIPT_LOG, YINS_CLEAR_SCRIPTS
} YasspInspectorAction;

typedef struct {
    int enabled;
    const char *id, *refs;
} YasspInspectorInput;

typedef struct {
    const char *info, *surfaces;
    int32_t current;
    int log, debug;
} YasspInspectorState;

typedef struct {
    YasspInspector *(*create)(YasspLabel label, const char *title);
    void (*destroy)(YasspInspector *);
    // Page -1 updates the model without raising the window.
    void (*present)(YasspInspector *, int page, const YasspInspectorState *);
    // Negative on failure. Input borrowed until output or the next poll.
    int (*poll)(YasspInspector *, YasspInspectorInput *);
    void (*output)(YasspInspector *, int action, const char *text, const YasspThumbnailImage *);
} YasspInspectorApi;
