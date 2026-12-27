#pragma once
#include "explorer.h"

typedef struct YasspStatistics YasspStatistics;

// Each page has up to five text columns followed by a native progress bar.
// All labels and cells are copied synchronously. No Ghost script reaches wx.
typedef struct {
    const char *text[5];
    int percent;
} YasspGraphRow;

typedef struct {
    const char *columns[5];
    const YasspGraphRow *rows;
    size_t count;
} YasspGraphPage;

typedef struct {
    YasspLabel label;
    const char *title;
    const YasspGraphPage *pages;
    size_t count;
} YasspGraphForm;

typedef struct {
    YasspStatistics *(*create)(const YasspGraphForm *);
    int (*update)(YasspStatistics *, const YasspGraphForm *, int raise);
    // -1 failure, 0 idle, 1 refresh, 2 closed.
    int (*poll)(YasspStatistics *);
    void (*destroy)(YasspStatistics *);
} YasspStatisticsApi;

#ifdef __cplusplus
namespace yassp {
const YasspStatisticsApi *statistics() noexcept;
}
#endif
