#pragma once
#include "explorer.h"

typedef struct YasspGhostOptions YasspGhostOptions;

typedef struct {
    YasspLabel label;
    const char *title;
    int global;       // global = 1: manage only the profile's Wine default
    int wine;         // false on non-Linux platforms
    int environment;  // WINEPREFIX takes precedence this launch
    int missing;      // show a warning; don't discard selection on open
    int topmost;      // -1 inherit, 0 off, 1 on
    int shell_scale, balloon_scale; // zero inherits, otherwise 25...300
    int default_topmost, default_shell, default_balloon;
    const char *current; // effective, read-only user-visible path
    const char *const *paths; // valid names, no synthetic automatic row
    size_t count;
    int selected;     // -1 inherits/auto; else index into paths
    const char *recipient; // canonical path, null if unavailable or global
    int share, gender; // 0 undefined, 1 male, 2 female
    const char *nickname, *full_name, *birthday;
} YasspGhostForm;

typedef struct {
    int topmost, shell_scale, balloon_scale;
    int selected;     // -1 inherit/auto, -2 custom folder, else original index
    const char *custom; // UTF-8 absolute custom folder when selected=-2
    int reset;        // explicitly reset, even when all controls already inherit
    int share, gender;
    const char *nickname, *full_name, *birthday;
} YasspGhostValues;

typedef struct {
    YasspGhostOptions *(*create)(const YasspGhostForm *);
    void (*destroy)(YasspGhostOptions *);
    void (*present)(YasspGhostOptions *);
    // 0 idle, 1 Apply, 2 OK, 3 Cancel/Close, -1 failure. Do not close on
    // OK until Zig successfully saves and destroys the dialog. Borrowed strings
    // live until next poll. Pulse only inside modal native folder pickers.
    int (*poll)(YasspGhostOptions *, YasspGhostValues *, YasspWxPulse);
    void (*defaults)(YasspGhostOptions *, int topmost, int shell, int balloon);
    void (*saved)(YasspGhostOptions *, const char *effective, int missing);
} YasspGhostOptionsApi;

#ifdef __cplusplus
namespace yassp {
const YasspGhostOptionsApi *ghostOptions() noexcept;
}
#endif
