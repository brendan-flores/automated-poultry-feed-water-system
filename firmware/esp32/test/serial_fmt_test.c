// Host-side width-invariant test for serial_fmt.h — compiles the REAL
// header (no re-implementation) and verifies:
//   (a) the log prefix is byte-identical in width for uptime "+HH:MM:SS" and
//       wall-clock " HH:MM:SS" timestamps, for every level and every tag;
//   (b) the message column (index of first message char) is the same for
//       every tag — [SYS] through [JOURNAL];
//   (c) status-table header/rows/footer are exactly TABLE_ROW_PAYLOAD bytes
//       in BOTH time modes, including worst-case field contents.
//
// Build (any C compiler):  cc -std=c11 -Wall -Wextra -I../include serial_fmt_test.c -o serial_fmt_test
// Run:                     ./serial_fmt_test        (exit 0 = pass)

#include <stdio.h>
#include <string.h>
#include "serial_fmt.h"

static int failures = 0;

#define CHECK(cond, ...) do { \
    if (!(cond)) { printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); failures++; } \
  } while (0)

int main(void) {
  // ---- (a)+(b) prefix geometry -------------------------------------------
  // The two timestamp forms logTimestamp() can emit — both must be 9 chars.
  static const char* const ts_modes[] = { "+00:00:03", " 02:49:32" };
  static const char* const levels[]    = { "ERROR", "WARN", "INFO", "DEBUG" };
  static const char* const tags[] = {
    "SYS", "WIFI", "NET", "CLOUD", "HTTP", "FEED", "WATER",
    "HOPPER", "SCALE", "FLOAT", "SCHED", "JOURNAL", "AUTH", "DISC", "CMD"
  };

  for (unsigned t = 0; t < sizeof(ts_modes) / sizeof(ts_modes[0]); t++) {
    CHECK(strlen(ts_modes[t]) == 9, "ts mode %u width %u != 9",
          t, (unsigned)strlen(ts_modes[t]));
    for (unsigned l = 0; l < sizeof(levels) / sizeof(levels[0]); l++) {
      for (unsigned g = 0; g < sizeof(tags) / sizeof(tags[0]); g++) {
        char prefix[LOG_PREFIX_LEN + 4];
        memset(prefix, 0xAA, sizeof(prefix));
        logLinePrefix(prefix, sizeof(prefix), ts_modes[t], levels[l], tags[g]);
        const size_t pl = strlen(prefix);
        CHECK(pl == LOG_PREFIX_LEN,
              "prefix len %u != %u (ts=%s lvl=%s tag=%s)",
              (unsigned)pl, (unsigned)LOG_PREFIX_LEN,
              ts_modes[t], levels[l], tags[g]);
        // message column: char right after the trailing separator space
        CHECK(prefix[pl - 1] == ' ', "prefix must end with separator space");
        // the two time modes must produce identical-width prefixes
      }
    }
  }

  // (a) continued: same (level,tag) in both modes -> identical prefix except ts
  for (unsigned l = 0; l < sizeof(levels) / sizeof(levels[0]); l++) {
    for (unsigned g = 0; g < sizeof(tags) / sizeof(tags[0]); g++) {
      char p1[LOG_PREFIX_LEN + 4], p2[LOG_PREFIX_LEN + 4];
      logLinePrefix(p1, sizeof(p1), "+00:00:03", levels[l], tags[g]);
      logLinePrefix(p2, sizeof(p2), " 02:49:32", levels[l], tags[g]);
      CHECK(strlen(p1) == strlen(p2), "uptime/wall prefix width differs");
      // everything after the timestamp must be byte-identical
      CHECK(memcmp(p1 + 11, p2 + 11, strlen(p1) - 11) == 0,
            "post-timestamp prefix differs (lvl=%s tag=%s)", levels[l], tags[g]);
    }
  }

  // (b) the message always starts at the same column for every tag
  {
    char line[160];
    size_t firstMsgCol = (size_t)-1;
    for (unsigned g = 0; g < sizeof(tags) / sizeof(tags[0]); g++) {
      char prefix[LOG_PREFIX_LEN + 4];
      logLinePrefix(prefix, sizeof(prefix), "+00:00:03", "INFO", tags[g]);
      snprintf(line, sizeof(line), "%s%s\n", prefix, ">> msg");
      // find '>' — must sit exactly at LOG_PREFIX_LEN
      char* m = strchr(line, '>');
      CHECK(m != NULL, "no message marker for tag %s", tags[g]);
      if (m) {
        const size_t col = (size_t)(m - line);
        if (firstMsgCol == (size_t)-1) firstMsgCol = col;
        CHECK(col == firstMsgCol,
              "tag %s message column %u != %u", tags[g],
              (unsigned)col, (unsigned)firstMsgCol);
        CHECK(col == LOG_PREFIX_LEN, "tag %s col %u != %d",
              tags[g], (unsigned)col, LOG_PREFIX_LEN);
      }
    }
  }

  // spot-check exact expected rendering
  {
    char prefix[LOG_PREFIX_LEN + 4];
    logLinePrefix(prefix, sizeof(prefix), "+00:00:03", "INFO", "WIFI");
    CHECK(strcmp(prefix, "[+00:00:03] [INFO ] [WIFI]    ") == 0,
          "WIFI prefix mismatch: '%s'", prefix);
    logLinePrefix(prefix, sizeof(prefix), " 02:49:32", "INFO", "JOURNAL");
    CHECK(strcmp(prefix, "[ 02:49:32] [INFO ] [JOURNAL] ") == 0,
          "JOURNAL prefix mismatch: '%s'", prefix);
    logLinePrefix(prefix, sizeof(prefix), "+00:00:03", "WARN", "HOPPER");
    CHECK(strcmp(prefix, "[+00:00:03] [WARN ] [HOPPER]  ") == 0,
          "HOPPER prefix mismatch: '%s'", prefix);
  }

  // ---- (c) table geometry in both time modes -------------------------------
  for (unsigned t = 0; t < sizeof(ts_modes) / sizeof(ts_modes[0]); t++) {
    char line[128];

    // header
    tableHeaderLine(line, sizeof(line), ts_modes[t]);
    CHECK(strlen(line) == TABLE_ROW_PAYLOAD,
          "header len %u != %u (ts mode %u)",
          (unsigned)strlen(line), (unsigned)TABLE_ROW_PAYLOAD, t);
    CHECK(line[0] == '+' && line[strlen(line) - 2] == '+',
          "header borders wrong (ts mode %u)", t);

    // footer
    tableFooterLine(line, sizeof(line));
    CHECK(strlen(line) == TABLE_ROW_PAYLOAD,
          "footer len %u != %u", (unsigned)strlen(line),
          (unsigned)TABLE_ROW_PAYLOAD);

    // rows — normal, empty, and adversarial (long fields, %s%n injection)
    static const char* const labels[] = {
      "Wi-Fi", "Cloud", "Scale", "Hopper", "Reservoir", "Tray",
      "Pump", "Auger", "Safety"
    };
    static const char* const details[] = {
      "", "OK", "192.168.254.116  -54 dBm  NTP: yes",
      "GET HTTP 401 x24 (lastOK 12m) | ep:FAIL UNCAL flaps=12",
      "no data (DT=P16 SCK=P4)", "0/3 pings (TRIG=P27 ECHO=P26)",
      "float P25 HIGH", "%.1f g%n%x", "estop=no faults=none  Pairing: closed",
      "a very long detail that must be truncated with an ellipsis instead of pushing the right border outwards beyond the column",
      "raw=2097151 (float line?) flaps=3"
    };
    for (unsigned r = 0; r < sizeof(labels) / sizeof(labels[0]); r++) {
      for (unsigned d = 0; d < sizeof(details) / sizeof(details[0]); d++) {
        tableRow(line, sizeof(line), labels[r], "OK", details[d]);
        CHECK(strlen(line) == TABLE_ROW_PAYLOAD,
              "row[%s/'%s'] len %u != %u (ts mode %u)",
              labels[r], details[d], (unsigned)strlen(line),
              (unsigned)TABLE_ROW_PAYLOAD, t);
        CHECK(line[0] == '|' && line[strlen(line) - 2] == '|',
              "row borders wrong");
      }
      // extreme label/status lengths
      tableRow(line, sizeof(line), "AVERYLONGLABELNAME", "AVERYLONGSTATUS", "x");
      CHECK(strlen(line) == TABLE_ROW_PAYLOAD,
            "overlong label/status row len %u != %u",
            (unsigned)strlen(line), (unsigned)TABLE_ROW_PAYLOAD);
    }
  }

  // ---- detail ellipsis behaviour -------------------------------------------
  {
    char line[128];
    const char* longdet =
      "012345678901234567890123456789012345678901234567890123456789"; // 60 chars
    tableRow(line, sizeof(line), "Scale", "OK", longdet);
    CHECK(strstr(line, "...") != NULL, "long detail not truncated with ...");
    CHECK(strlen(line) == TABLE_ROW_PAYLOAD, "ellipsis row width broken");
    // exactly 45 chars of detail fills the column without ellipsis
    char exact[46];
    memset(exact, 'd', 45); exact[45] = '\0';
    tableRow(line, sizeof(line), "Scale", "OK", exact);
    CHECK(strstr(line, "...") == NULL, "45-char detail wrongly ellipsized");
    CHECK(strlen(line) == TABLE_ROW_PAYLOAD, "exact-width row broken");
  }

  if (failures == 0) {
    printf("PASS: all width invariants hold (%u prefix combos, table both modes)\n",
           (unsigned)(sizeof(ts_modes)/sizeof(ts_modes[0]) *
                     sizeof(levels)/sizeof(levels[0]) *
                     sizeof(tags)/sizeof(tags[0])));
    return 0;
  }
  printf("FAILURES: %d\n", failures);
  return 1;
}
