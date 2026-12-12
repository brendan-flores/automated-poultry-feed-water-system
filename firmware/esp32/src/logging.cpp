// ============================================================================
// Serial logger implementation.
// Format (serial_fmt.h logLinePrefix — every column fixed width):
//   "[+00:00:03] [INFO ] [WIFI]    >> message"
//   - TIME is always 9 chars: "+HH:MM:SS" uptime before NTP sync,
//     " HH:MM:SS" wall clock (UTC+8) after — leading space keeps width
//   - LEVEL is 5 chars inside brackets; TAG is "[TAG]" padded to 9 chars
//   - the message column is identical before and after NTP sync
// ============================================================================

#include <Arduino.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "logging.h"

// serial_fmt.h provides static formatters for both the log prefix and the
// status table. This TU only uses the log-prefix formatter, so intentionally
// suppress the unused-function diagnostics for the header's table helpers.
#pragma GCC diagnostic ignored "-Wunused-function"
#include "serial_fmt.h"

static SemaphoreHandle_t logMutex = nullptr;   // created first in setup()
static LogLevel          logLevel = LOG_INFO;  // runtime verbosity ('v' cycles it)
static bool              ntpSyncEventLogged = false;

void loggingInit() {
  logMutex = xSemaphoreCreateMutex();   // before any task that can log
}

const char* logLevelName(LogLevel l) {
  switch (l) {
    case LOG_ERROR: return "ERROR";
    case LOG_WARN:  return "WARN";
    case LOG_INFO:  return "INFO";
    default:        return "DEBUG";
  }
}

bool loggingDebugEnabled() {
  return logLevel >= LOG_DEBUG;
}

// NTP wall clock (UTC+8, via configTime -> setenv("TZ")) once synced;
// "+HH:MM:SS" uptime before. time() + localtime_r never blocks — unlike
// getLocalTime(), which polls with delay() even at timeout 0.
// BOTH forms are exactly 9 chars so the message column never moves:
//   "+00:00:03" (uptime, '+' prefix) | " 02:49:32" (wall, leading space)
// Uptime saturates at +99:59:59 — the field must never widen.
void logTimestamp(char* out, size_t len) {
  const time_t tnow = time(nullptr);
  if (tnow > 1700000000) {
    struct tm ti;
    localtime_r(&tnow, &ti);
    snprintf(out, len, " %02d:%02d:%02d", ti.tm_hour, ti.tm_min, ti.tm_sec);
    return;
  }
  unsigned long up = millis() / 1000UL;
  if (up >= 360000UL) up = 359999UL;   // cap at +99:59:59 (9 chars max)
  snprintf(out, len, "+%02lu:%02lu:%02lu",
           up / 3600UL, (up / 60UL) % 60UL, up % 60UL);
}

// Single entry point for all log lines. `fmt`/`args` are rendered into a
// stack buffer first; the mutex is held only for the Serial.write itself.
// Worst-case line: 30-char prefix + 89-char message + '\n' = 120 bytes
// (~10.4 ms UART drain at 115200 baud; typically <1 ms).
void logf(LogLevel lvl, const char* tag, const char* fmt, ...) {
  if (lvl > logLevel) return;
  char msg[90];   // LOG_PREFIX_LEN(30) + <=89 chars + newline = <=120 bytes
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);
  msg[sizeof(msg) - 1] = '\0';

  char ts[16];
  logTimestamp(ts, sizeof(ts));
  char prefix[LOG_PREFIX_LEN + 2];
  logLinePrefix(prefix, sizeof(prefix), ts, logLevelName(lvl), tag);
  char line[LOG_PREFIX_LEN + 92];
  const int n = snprintf(line, sizeof(line), "%s%s\n", prefix, msg);
  if (n <= 0) return;
  const size_t wn = (size_t)n < sizeof(line) ? (size_t)n : sizeof(line) - 1;
  if (logMutex) xSemaphoreTake(logMutex, portMAX_DELAY);
  Serial.write((const uint8_t*)line, wn);
  if (logMutex) xSemaphoreGive(logMutex);
}

// Raw pre-formatted line (status table) — same mutex, no level/tag wrapper.
void logRawLine(const char* s) {
  if (logMutex) xSemaphoreTake(logMutex, portMAX_DELAY);
  Serial.write((const uint8_t*)s, strlen(s));
  if (logMutex) xSemaphoreGive(logMutex);
}

// One-time event when the clock first becomes NTP-synced. Called from loop().
void checkNtpSyncEvent() {
  if (!ntpSyncEventLogged && time(nullptr) > 1700000000) {
    ntpSyncEventLogged = true;
    logf(LOG_INFO, "SYS", ">> NTP synced");
  }
}

// 'v' command: cycle ERROR -> WARN -> INFO -> DEBUG and report the new level.
void cycleLogVerbosity() {
  logLevel = (LogLevel)((logLevel + 1) % 4);
  logf(LOG_INFO, "SYS", ">> verbosity %s", logLevelName(logLevel));
}

// ============================================================================
// CHANGE-DETECTION DEDUP — a repeating condition prints once on entry,
// stays quiet while it repeats (count tracked for the status table),
// and re-prints a "still failing" reminder at most every
// LOG_REMIND_INTERVAL_MS. NetReportState reuses this policy for the two
// Supabase HTTP channels.
// ============================================================================

// Returns 1 = new/changed condition (caller prints the line),
//         2 = reminder due   (caller prints "still failing ..."),
//         0 = keep quiet.
int dedupObserve(DedupState& s, const char* cond, unsigned long now) {
  if (!s.active || strcmp(s.cond, cond) != 0) {
    s.active = true;
    strncpy(s.cond, cond, sizeof(s.cond) - 1);
    s.cond[sizeof(s.cond) - 1] = '\0';
    s.count         = 1;
    s.sinceMs       = now;
    s.lastRemindMs  = now;
    return 1;
  }
  s.count++;
  if ((now - s.lastRemindMs) >= LOG_REMIND_INTERVAL_MS) {
    s.lastRemindMs = now;
    return 2;
  }
  return 0;
}

void dedupClear(DedupState& s) {
  s.active = false;
  s.count  = 0;
}

// "x<count>, <minutes> min" — shared tail for "still failing" reminders.
void dedupStats(const DedupState& s, unsigned long now,
                char* out, size_t n) {
  snprintf(out, n, "x%lu, %lu min",
           (unsigned long)s.count, (now - s.sinceMs) / 60000UL);
}

// ============================================================================
// FLAP GUARD — anti-spam for oscillating sensor conditions (HX711 raw data /
// readiness, HC-SR04 pings). A bad condition must persist FLAP_BAD_ON
// evaluations before its fault line is logged, and recovery is only logged
// after FLAP_RECOVER_GOOD consecutive good evaluations — so a single good
// sample can never produce a "recovered" line. Transitions are counted in a
// rolling FLAP_WINDOW_MS window; at FLAP_MAX transitions the guard logs
// "unstable (flapping xN in 60 s)" once and suppresses ALL further
// fault/recovery lines until the condition has been continuously good for
// FLAP_STABLE_MS. The flap counter stays visible in the status table.
// ============================================================================

// One evaluation. `bad` = the condition is currently failing.
// Returns FLAP_FAULT / FLAP_RECOVER / FLAP_UNSTABLE when the caller should
// print a line; FLAP_NONE otherwise. Table code reads guard state directly.
FlapEvent flapEval(FlapGuard& g, bool bad, unsigned long now) {
  if (g.windowStartMs == 0UL) {
    g.windowStartMs = now;
  } else if ((now - g.windowStartMs) >= (unsigned long)FLAP_WINDOW_MS) {
    g.windowStartMs = now;
    g.flapCount     = 0;
  }

  if (bad) {
    g.lastBadMs  = now;
    g.goodStreak = 0;
    if (g.badStreak < 250) g.badStreak++;
    if (!g.badReported && !g.suppressed && g.badStreak >= FLAP_BAD_ON) {
      g.badReported = true;
      g.flapCount++;
      if (g.flapCount >= FLAP_MAX) {
        g.suppressed = true;   // keep flapCount for the table until window rolls
        return FLAP_UNSTABLE;
      }
      return FLAP_FAULT;
    }
    return FLAP_NONE;
  }

  g.badStreak = 0;
  if (g.goodStreak < 60000) g.goodStreak++;
  if (g.badReported && !g.suppressed && g.goodStreak >= FLAP_RECOVER_GOOD) {
    g.badReported = false;
    g.flapCount++;
    if (g.flapCount >= FLAP_MAX) {
      g.suppressed = true;
      return FLAP_UNSTABLE;
    }
    return FLAP_RECOVER;
  }
  // Release suppression only after a full stable window with no bad evals.
  if (g.suppressed && (now - g.lastBadMs) >= (unsigned long)FLAP_STABLE_MS) {
    g.suppressed    = false;
    g.badReported   = false;
    g.flapCount     = 0;
    g.windowStartMs = now;
  }
  return FLAP_NONE;
}
