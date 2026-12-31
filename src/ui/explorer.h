#pragma once
#include <stdint.h>
#include <stddef.h>

// Nonzero requests dismissal. Only callable synchronously inside a modal call.
typedef struct {
    void *context;
    int (*stop)(void *context);
} YasspWxPulse;

// The controller owns commands, file paths and validation. The view owns only
// copies of the visible rows and passes their original indices back to Zig.
typedef struct YasspExplorer YasspExplorer;
typedef const char *(*YasspLabel)(const char *key);

// Resolve a single original row on demand. The pixels are straight RGBA
// and borrowed only until the next lookup or destruction of the source.
typedef struct { const uint8_t *rgba; uint32_t width, height; } YasspThumbnailImage;
typedef struct {
    void *context;
    int (*load)(void *context, size_t index, YasspThumbnailImage *image);
} YasspThumbnails;

typedef enum {
    YEX_PRIMARY, YEX_FAVORITE, YEX_CALL, YEX_SHELLS, YEX_FOLDER, YEX_SITE,
    YEX_WEBSITE, YEX_README, YEX_TRASH, YEX_MOVE, YEX_DEFAULT, YEX_PRIORITY,
    YEX_ENABLE, YEX_LOGGING, YEX_UPDATE, YEX_CHECK, YEX_MANIFESTS, YEX_NAR,
    YEX_BOTH, YEX_ZIP, YEX_SHORTCUT, YEX_STARTUP, YEX_EXPORT, YEX_GHOST_OPTIONS,
    // Global actions, not part of the per-row mask.
    YEX_REFRESH, YEX_INSTALL, YEX_TYPE, YEX_CLOSE, YEX_CLEAR_RESULTS,
    YEX_CALENDAR, YEX_PREFERENCES, YEX_IMPORT_LANGUAGE, YEX_WINE, YEX_DROP
} YasspExplorerAction;

typedef struct {
    const char *key; // stable identity, never displayed
    const char *name, *author, *path, *group, *sakura, *kero, *url, *result, *status;
    int64_t installed, updated; // UNIX seconds, 0 unknown
    uint64_t actions; // (1ULL << YEX_*) allowed in this row
    int current, favorite, disabled, logging, rank;
} YasspExplorerRow;

typedef struct {
    YasspLabel label; // pass full translation key, e.g. ex_ghost
    const char *title, *kind, *owner; // owner = other Ghost's name for its Shell view, else empty
    const YasspExplorerRow *rows;
    size_t count;
    uint64_t generation;
    int startup, busy, developer;
    YasspThumbnails thumbnails;
} YasspExplorerPage;

typedef struct {
    YasspExplorerAction action;
    const char *value; // type token (without ex_) or dropped archive path
    const size_t *indices;
    size_t count;
    uint64_t generation;
    int stay; // keep open after a successful primary action
} YasspExplorerEvent;

typedef struct { uint32_t date; const char *text; } YasspCalendarDay;
typedef struct {
    YasspLabel label;
    const char *title;
    const YasspCalendarDay *days;
    size_t count;
    // 0xRRGGBB, -1 for the platform default. first_weekday: 0 Sunday, 1 Monday, -1 default.
    int foreground, background, highlight, first_weekday;
    uint64_t generation;
    int can_post;
} YasspCalendar;

typedef struct {
    uint64_t generation;
    uint32_t date; // YYYYMMDD, as selected in the calendar
    const char *provider, *inbox, *title, *time;
    int authorized;
} YasspCalendarPost;

typedef struct {
    YasspExplorer *(*create)(const char *layout);
    void (*destroy)(YasspExplorer *);
    int (*page)(YasspExplorer *, const YasspExplorerPage *);
    void (*present)(YasspExplorer *);
    // 1 event, 0 idle, -1 failure. Returned slices valid until next poll.
    int (*poll)(YasspExplorer *, YasspExplorerEvent *);
    // Call before destruction. Text owned by the view; Zig stores it per profile.
    const char *(*layout)(YasspExplorer *);
    int (*confirm)(YasspExplorer *, const char *title, const char *text, YasspWxPulse pulse);
    // Multiline, read-only, no launching untrusted files.
    void (*text)(YasspExplorer *, const char *title, const char *content, YasspWxPulse pulse);
    // filter is a wx file filter for a new output path, empty for free text (group).
    // Return NULL on cancellation; result valid until the next prompt.
    const char *(*prompt)(YasspExplorer *, const char *title, const char *message,
                          const char *initial, const char *filter, YasspWxPulse pulse);
    // Mode: 0 = folder, 1 = approved HTTP(S) URL, 2 = local .ics via associated application.
    // Approved desktop actions: 3 = mailto, 4 = reveal, 5..9 = text, PNG, JPEG, GIF, WebP.
    // GTK: modes 0 and 5 accept "" to start the handler alone; 0 also accepts trash:///.
    int (*open)(const char *path, int mode);
    // NULL polls: 0 closed, 1 open, otherwise a hovered YYYYMMDD (consumed).
    int (*calendar)(const YasspCalendar *);
    void (*close_calendar)(void);
    int (*shortcut)(const char *exe, const char *base, const char *title,
                    const char *const *paths, size_t count, int startup);
    // Consume a single Post. Text borrowed until next click or window close.
    // NULL acknowledges a successful handoff. 1 received, 0 idle, -1 failure.
    int (*calendar_post)(YasspCalendarPost *);
} YasspExplorerApi;

#ifdef __cplusplus
namespace yassp {
const YasspExplorerApi *explorerApi() noexcept;
int calendar(const YasspCalendar *) noexcept;
void closeCalendar() noexcept;
int calendarPost(YasspCalendarPost *) noexcept;
int shortcut(const char *exe, const char *base, const char *title,
             const char *const *paths, size_t count, int startup) noexcept;
}
#endif
