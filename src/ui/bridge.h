// Private toolkit boundary. Only the UI thread of the owning process enters
// wxWidgets. Identifiers are static ASCII; labels and paths are borrowed UTF-8.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include "explorer.h"
#include "ghost.h"
#include "statistics.h"
#include "inspector.h"
#include "runtime_log.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct YasspWxView YasspWxView;
typedef struct YasspWxMenu YasspWxMenu;
typedef struct YasspWxReader YasspWxReader;

typedef struct {
    const char *title, *body, *url; // url is null for package documents
} YasspWxDocument;

typedef struct YasspMessenger YasspMessenger;

typedef struct {
    int index; // selection in the last displayed roster, -1 if none
    const char *text;
    size_t length;
} YasspMessengerInput;

typedef struct {
    YasspMessenger *(*create)(size_t max_input);
    void (*destroy)(YasspMessenger *);
    void (*present)(YasspMessenger *);
    int (*update)(YasspMessenger *, YasspLabel, const char *const *labels, size_t count, int selected);
    // 0 idle, 1 send (bytes borrowed until result), 2 close, -1 failure.
    int (*poll)(YasspMessenger *, YasspMessengerInput *);
    int (*result)(YasspMessenger *, const char *text, size_t length, int sent);
} YasspMessengerApi;

typedef struct {
    const char *label;
    size_t length;
    const char *hint;
    size_t hint_length;
    int id;             // positive action, zero submenu or standalone divider
    unsigned depth;     // preorder, root depth 0
    int divider;        // before the row; alone when both id and length are zero
    int enabled;
    int checkable;
    int checked;
    int mnemonic;
} YasspWxMenuRow;

// Borrowed until menu_destroy. Pixels are packed straight RGBA; a null
// pointer means no image. Colors are 0xRRGGBB or -1 for the native default.
typedef struct {
    const uint8_t *rgba;
    uint32_t width, height;
    int horizontal, bottom, repeat_x, repeat_y; // 0 left, 1 center, 2 right
    int32_t color, text_color;
} YasspWxMenuLayer;

typedef struct {
    YasspWxMenuLayer background, foreground, sidebar;
    int32_t disabled_color, separator_color, frame_color;
    const char *font_name, *sidebar_text;
    int font_height, sidebar_width;
} YasspWxMenuStyle;

typedef struct {
    const char *title, *heading, *decline, *accept;
    const char *missing_title, *missing;
} YasspWxTerms;

typedef struct {
    const char *title, *prompt, *cancel, *ok;
    const int32_t *left, *top; // Optional desktop coordinates, independently.
} YasspWxAddress;

// The receiver copies each selected path and returns nonzero on success.
typedef int (*YasspWxPath)(void *context, const char *path, size_t length);

typedef enum {
    YWX_LANGUAGE, YWX_CHECK, YWX_NOTE, YWX_SLIDER, YWX_BUTTON,
    YWX_PAIR, YWX_VERSION, YWX_BUILD, YWX_STATUS = 9, // Keep the v4 status row ID.
    YWX_CHOICE // Requires yassp_wx_choice_v1.
} YasspWxKind;

typedef struct {
    YasspWxKind kind;
    const char *id;
    const char *other;
    int min;
    int max;
} YasspWxRow;

typedef struct YasspWxTray YasspWxTray;
typedef struct { const uint8_t *data; size_t length; } YasspWxIcon;
// These embedded assets have process lifetime, unlike Ghost ICOs.
typedef struct {
    YasspWxIcon pixels, svg;
    YasspWxIcon symbolic_pixels, symbolic_svg; // StatusNotifierItem palette masks
    int japanese;
} YasspWxArtwork;
typedef enum {
    YWX_TRAY_IDLE, YWX_TRAY_ACTIVATE, YWX_TRAY_EXPLORER, YWX_TRAY_CALENDAR,
    YWX_TRAY_SETTINGS, YWX_TRAY_GHOST, YWX_TRAY_CLOSE, YWX_TRAY_QUIT,
    YWX_TRAY_CLICK, YWX_TRAY_DISMISS
} YasspWxTrayAction;
typedef enum { YWX_TRAY_INFO, YWX_TRAY_WARNING, YWX_TRAY_ERROR, YWX_TRAY_NONE } YasspWxTraySymbol;
enum { YWX_ICON_INVALID = -1, YWX_ICON_FAILED = 0, YWX_ICON_SET = 1, YWX_ICON_NO_PROVIDER = 2 };
typedef const char *(*YasspWxTrayLabel)(YasspWxTrayAction);
typedef struct {
    // Both ICOs are optional and borrowed only during open.
    YasspWxTray *(*open)(const char *caption, YasspWxTrayLabel label,
                        const YasspWxIcon *normal, const YasspWxIcon *minimized);
    void (*destroy)(YasspWxTray *);
    // YWX_ICON_*: install the whole sequence or none. Input is borrowed for this call only.
    int (*icons)(YasspWxTray *, const YasspWxIcon *, size_t count, const char *tip);
    int (*frame)(YasspWxTray *, size_t index);
    int (*minimize)(YasspWxTray *, int down);
    int (*notify)(YasspWxTray *, uint64_t token, const char *title, const char *text,
                  YasspWxTraySymbol symbol, unsigned seconds);
    void (*hide)(YasspWxTray *);
    // result is safe inside a modal pulse. input may synchronously run a
    // popup during which the pulse can detach the original tray.
    YasspWxTrayAction (*result)(YasspWxTray *, uint64_t *token);
    YasspWxTrayAction (*input)(YasspWxTray *, YasspWxPulse pulse);
    int (*available)(YasspWxTray *);
} YasspWxTrayApi;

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
    void (*alert)(const char *title, const char *message);
    // Confirmation: 1 explicit consent, 0 decline, -1 unavailable, -2 missing glyphs.
    int (*confirm)(const YasspWxTerms *, const char *text, size_t length);
    // Zero-based choice, -1 cancel, -2 unavailable.
    int (*prefix)(const char *title, const char *heading, const char *cancel, const char *ok,
                  const char *const *paths, size_t count, const char *global_label, int *global);
    // Files: 1 selected, 0 cancel, -1 failure.
    int (*files)(uintptr_t owner, int archive, const char *title, const char *filter, YasspWxPulse pulse,
                 void *context, YasspWxPath receive);
    YasspWxMenu *(*menu)(uintptr_t parent, int x, int y, const YasspWxMenuRow *rows,
                         size_t count, YasspWxPulse pulse, const YasspWxMenuStyle *style,
                         YasspThumbnails thumbnails);
    // -1 pending, 0 cancelled, otherwise selected row id.
    int (*menu_result)(YasspWxMenu *);
    void (*menu_destroy)(YasspWxMenu *);
    const YasspExplorerApi *explorer;
    const YasspGhostOptionsApi *ghost_options;
    // Blank URL field: 1 submitted, 0 cancelled, -1 unavailable.
    int (*address_bar)(const YasspWxAddress *, YasspWxPulse, void *context, YasspWxPath receive);
    const YasspStatisticsApi *statistics;
    // One-based menu selection; 0 cancels. Documents are copied before return.
    int (*help_item)(YasspWxView *, const char *const *items, size_t count, YasspWxPulse pulse);
    YasspWxReader *(*reader)(const char *title, const YasspWxDocument *, size_t count, size_t selected,
                            const char *online, const char *close);
    int (*reader_visible)(YasspWxReader *);
    void (*reader_destroy)(YasspWxReader *);
    // 1 accept, 0 decline, 2 dismissed without a choice, negative on failure.
    int (*ghost_terms)(const YasspWxTerms *, const char *text, size_t length, YasspWxPulse pulse);
    void (*bell)(void);
    const YasspInspectorApi *inspector;
    // A path receiver requests one local WAV; null requests synthesis only.
    int (*voice)(const char *title, const char *heading, const char *cancel, const char *ok,
                 YasspWxPulse pulse, void *context, YasspWxPath receive);
    const YasspMessengerApi *messenger;
    // Null percent asks for confirmation of display reset. Otherwise edit
    // the supplied percent in [low, high]. 1 accepted, 0 cancel, -1 failure.
    int (*display_prompt)(uintptr_t owner, const char *title, size_t length, YasspLabel label,
                          int low, int high, int *percent, YasspWxPulse pulse);
    const YasspWxTrayApi *tray;
    void (*artwork)(YasspWxArtwork);
} YasspWxApi;

#ifdef _WIN32
#define YWX_EXPORT __declspec(dllexport)
#else
#define YWX_EXPORT __attribute__((visibility("default")))
#endif
YWX_EXPORT const YasspWxApi *yassp_wx_api_v8(void);

// Optional capabilities. The v6 inspector predates the script log page.
YWX_EXPORT const YasspInspectorApi *yassp_wx_inspector_v2(void);
YWX_EXPORT const YasspLogApi *yassp_wx_log_v1(void);
// Populate a YWX_CHOICE row. Read its zero-based selection with get_value.
typedef int YasspWxChoice(YasspWxView *, const char *id, const char *const *names, int count, int selected);
YWX_EXPORT YasspWxChoice yassp_wx_choice_v1;
// 1 explicitly selected for export, 0 dismissed, -1 unavailable.
typedef int YasspWxDiagnostics(const char *title, const char *heading, const char *report, const char *close,
                               const char *save, YasspWxPulse pulse, void *context, YasspWxPath receive);
YWX_EXPORT YasspWxDiagnostics yassp_wx_diagnostics_v1;

// Separate entry point: system pickers are versioned independently of YasspWxApi.
typedef enum { YWX_OPEN, YWX_SAVE, YWX_FOLDER, YWX_COLOR } YasspWxPickerKind;
typedef struct {
    YasspWxPickerKind kind;
    const char *title, *directory, *name, *filter;
    int32_t color; // 0xRRGGBB or -1 for the default; updated on acceptance.
} YasspWxPicker;

// 1 accepted, 0 cancelled, -1 unavailable. Paths are borrowed during receive.
typedef int YasspWxSystemDialog(YasspWxPicker *, YasspWxPulse, void *context, YasspWxPath receive);
YWX_EXPORT YasspWxSystemDialog yassp_wx_system_dialog_v1;

#ifdef __cplusplus
}
#endif
