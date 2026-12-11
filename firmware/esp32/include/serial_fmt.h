#ifndef SERIAL_FMT_H
#define SERIAL_FMT_H

// ============================================================================
// Pure formatters for the serial logger prefix and the status table.
// stdio/string only — NO Arduino deps — so firmware/esp32/test/serial_fmt_test.c
// can compile THIS header on a host and verify the width invariants.
//
// LOG LINE GEOMETRY (every line, every mode):
//   "[TIME] [LEVEL] [TAG]<pad> message"
//     TIME  : always 9 chars inside brackets — "+00:00:03" uptime before NTP,
//             " 02:49:32" wall clock after (leading space keeps width identical)
//     LEVEL : 5 chars inside brackets — [ERROR] [WARN ] [INFO ] [DEBUG]
//     TAG   : "[TAG]" padded with spaces to 9 chars + 1 separator space
//   => the message always starts at column 30, before AND after NTP sync.
//
// TABLE GEOMETRY: every line is exactly TABLE_ROW_PAYLOAD bytes:
//   '|'/'+' + TABLE_INNER_WIDTH chars + '|'/'+' + '\n'  (= 67 bytes)
//   Content is truncated (detail gets "...") — it can never widen a row.
// ============================================================================

#include <stdio.h>
#include <string.h>

// ---------------- log-line prefix ----------------

#define LOG_PREFIX_LEN 30   // "[+00:00:03] [INFO ] [WIFI]    " = 30 chars

// Compose the fixed-width prefix. `ts` MUST already be exactly 9 chars
// (produced by logTimestamp); `level` <= 5 chars; `tag` is the bare tag
// ("SYS", "JOURNAL", ...). Output is always LOG_PREFIX_LEN chars + NUL.
static void logLinePrefix(char* out, size_t n, const char* ts,
                          const char* level, const char* tag) {
  char lvl[8];
  char tg[20];
  snprintf(lvl, sizeof(lvl), "%-5.5s", level ? level : "");
  snprintf(tg,  sizeof(tg),  "[%s]",   tag   ? tag   : "");
  snprintf(out, n, "[%s] [%s] %-9.9s ",
           ts ? ts : "", lvl, tg);
}

// ---------------- status table ----------------

#define TABLE_INNER_WIDTH   64
#define TABLE_ROW_PAYLOAD   (TABLE_INNER_WIDTH + 3)   // border + 64 + border + '\n' = 67

#define TABLE_LABEL_WIDTH   9
#define TABLE_STATE_WIDTH   7
// detail gets whatever remains: 64 - (1 + 9 + 1 + 7 + 1) = 45
#define TABLE_DETAIL_WIDTH  (TABLE_INNER_WIDTH - 1 - TABLE_LABEL_WIDTH - 1 - \
                             TABLE_STATE_WIDTH - 1)

// "| label      status  detail<pad to 64>|"
// label/state are hard-truncated to their column widths; detail is truncated
// with "..." — no input can push the right border.
static void tableRow(char* out, size_t n, const char* label,
                     const char* status, const char* detail) {
  char det[64];
  snprintf(det, sizeof(det), "%s", detail ? detail : "");
  det[sizeof(det) - 1] = '\0';
  if (strlen(det) > (size_t)TABLE_DETAIL_WIDTH) {
    det[TABLE_DETAIL_WIDTH - 3] = '.';
    det[TABLE_DETAIL_WIDTH - 2] = '.';
    det[TABLE_DETAIL_WIDTH - 1] = '.';
    det[TABLE_DETAIL_WIDTH]     = '\0';
  }
  char body[96];
  snprintf(body, sizeof(body), " %-9.9s %-7.7s %s",
           label ? label : "", status ? status : "", det);
  body[sizeof(body) - 1] = '\0';
  if (strlen(body) > (size_t)TABLE_INNER_WIDTH) {
    body[TABLE_INNER_WIDTH] = '\0';   // unreachable given the column caps
  }
  snprintf(out, n, "|%-*s|\n", TABLE_INNER_WIDTH, body);
}

// "+-- STATUS @ <ts> ----...----+" — ts is the 9-char logTimestamp output, so
// the border is identical in uptime and wall-clock mode (the '-' fill absorbs
// any timestamp content up to the column width).
static void tableHeaderLine(char* out, size_t n, const char* ts) {
  char inner[72];
  snprintf(inner, sizeof(inner), "-- STATUS @ %s ", ts ? ts : "");
  inner[sizeof(inner) - 1] = '\0';
  if (strlen(inner) >= (size_t)TABLE_INNER_WIDTH) {
    inner[TABLE_INNER_WIDTH - 1] = '\0';
  }
  const size_t l = strlen(inner);
  for (size_t i = l; i < (size_t)TABLE_INNER_WIDTH; i++) inner[i] = '-';
  inner[TABLE_INNER_WIDTH] = '\0';
  snprintf(out, n, "+%s+\n", inner);
}

static void tableFooterLine(char* out, size_t n) {
  if (n < (size_t)(TABLE_ROW_PAYLOAD + 1)) return;
  out[0] = '+';
  memset(out + 1, '-', TABLE_INNER_WIDTH);
  out[TABLE_INNER_WIDTH + 1] = '+';
  out[TABLE_INNER_WIDTH + 2] = '\n';
  out[TABLE_INNER_WIDTH + 3] = '\0';
}

// Compile-time guarantees the host test relies on. _Static_assert is valid
// in both C11 (host test) and C++ (xtensa-gcc firmware build).
_Static_assert(TABLE_ROW_PAYLOAD == 67, "status table row must be 67 bytes");
_Static_assert(LOG_PREFIX_LEN == 30, "log prefix must be 30 chars");

#endif // SERIAL_FMT_H
