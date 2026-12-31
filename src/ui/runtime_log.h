#pragma once
#include "explorer.h"

typedef struct YasspLogView YasspLogView;
typedef enum {
    YLOG_IDLE, YLOG_CLOSE, YLOG_CLEAR, YLOG_CONFIGURE, YLOG_INSPECT, YLOG_SAVE_CSV, YLOG_SAVE_JSON
} YasspLogAction;

typedef struct {
    uint64_t id;
    int verbose, packets;
} YasspLogInput;

// Borrowed UTF-8. IDs are global to this viewer; flow and exchange IDs are
// local to a resident (source), even when several Ghosts share a name.
typedef struct {
    uint64_t id;
    int64_t time_ms;
    const char *source, *ghost, *level, *category, *event, *detail;
    uint64_t flow, exchange, elapsed_us;
    uint64_t packet_id, begin_id; // wire owner; earlier request row resolved by this result
    uint32_t status, request_bytes, response_bytes;
    int packet; // 0 none, 1 captured, 2 private, 3 not enabled, 4 over limit, 5 expired, 6 pending
} YasspLogRow;

typedef struct {
    const char *request, *response, *request_hex, *response_hex;
    const char *request_charset, *response_charset;
} YasspLogPackets;

typedef struct {
    YasspLogView *(*create)(YasspLabel label, int verbose, int packets);
    void (*destroy)(YasspLogView *);
    void (*present)(YasspLogView *);
    // Append oldest first; forget IDs below oldest even while display is paused.
    void (*append)(YasspLogView *, const YasspLogRow *rows, size_t count, uint64_t oldest, uint64_t dropped);
    // Negative on failure. Raw packet bytes never enter the row list or export.
    int (*poll)(YasspLogView *, YasspLogInput *);
    // A null packet pair means that ID has expired.
    void (*inspect)(YasspLogView *, uint64_t id, const YasspLogPackets *packets);
    // Called from the host pump, not the native button callback.
    void (*save)(YasspLogView *, int json, YasspWxPulse pulse);
} YasspLogApi;
