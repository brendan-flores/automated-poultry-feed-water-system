/*
 * Automated Poultry Feed and Water Management System
 * HiLetgo ESP-32S V1.1 (38-pin) | PlatformIO | Arduino framework
 *
 * STEP 1 SCOPE: Local, autonomous, standalone control only.
 *   No Wi-Fi / NTP / Supabase code yet. The state machines below are deliberately
 *   written so Step 2 (Wi-Fi + NTP scheduled feeding) and Step 3 (Supabase REST
 *   sync for the Flutter app) can be layered on top WITHOUT touching the hardware
 *   control logic:
 *     - Feeding is triggered by setting `feedRequested = true` (a manual Serial
 *       command does this today; an NTP scheduler will do the same later).
 *     - `buildTelemetry()` exposes a plain-data snapshot of everything a future
 *       Supabase sync task will need to serialize.
 *     - All actuator writes funnel through small helpers (setPump / setAuger),
 *       so a future remote E-stop or cloud override has one choke point.
 *
 * BOOT SAFETY:
 *   PIN_AUGER and PIN_PUMP are driven LOW as the very first lines of setup().
 *   The onboard blue LED blinks 3 times to confirm standalone (non-USB) boot.
 *
 * SAFETY INTERLOCKS:
 *   - Pump: dual-float control. P19 (water tray) triggers automatic refill;
 *     P25 (main reservoir) is the dry-run interlock — reservoir empty forces
 *     the pump OFF and locks out both auto and manual activation. Manual
 *     refill is bounded to PUMP_REFILL_DURATION_MS; every run (auto or
 *     manual) is cut at PUMP_TIMEOUT_MS or when the tray reports full.
 *   - Auger: OFF on bowl reaching TARGET_BOWL_GRAMS or 15 s timeout (empty
 *     hopper / jammed auger protection).
 *   - Both actuators default LOW at every entry point and after E-stop.
 *
 * NOTE: All values below marked PLACEHOLDER are realistic defaults pending
 *       physical calibration. Tune them at the bench before field deployment.
 */

#include <Arduino.h>
#include <HX711.h>
#include <math.h>   // isnan()/isfinite() guards for the load cell
#include <WiFi.h>
#include <WiFiUDP.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <ArduinoJson.h>
#include <ESPmDNS.h>
#include <esp_system.h>
#include <esp_wifi.h>
#include <WebServer.h>
#include <Preferences.h>

#include "nvs_guard.h"
#include "config/board_pins.h"
#include "config/system_config.h"
#include "serial_fmt.h"

// ============================================================================
// 5a) SERIAL LOGGER — the ONLY path to Serial output. Every line is formatted
//     into a local buffer and written with a single Serial.write while holding
//     logMutex, so lines from loopTask, supabaseTask and the Wi-Fi event task
//     can never interleave. The mutex is never held across HTTP/NVS/blocking
//     work, and nothing here may be called from an ISR.
//     Format (serial_fmt.h logLinePrefix — every column fixed width):
//       "[+00:00:03] [INFO ] [WIFI]    >> message"
//       - TIME is always 9 chars: "+HH:MM:SS" uptime before NTP sync,
//         " HH:MM:SS" wall clock (UTC+8) after — leading space keeps width
//       - LEVEL is 5 chars inside brackets; TAG is "[TAG]" padded to 9 chars
//       - the message column is identical before and after NTP sync
// ============================================================================
enum LogLevel : uint8_t { LOG_ERROR = 0, LOG_WARN = 1, LOG_INFO = 2, LOG_DEBUG = 3 };

static SemaphoreHandle_t logMutex = nullptr;   // created first in setup()
static LogLevel          logLevel = LOG_INFO;  // runtime verbosity ('v' cycles it)
static bool              ntpSyncEventLogged = false;

static const char* logLevelName(LogLevel l) {
  switch (l) {
    case LOG_ERROR: return "ERROR";
    case LOG_WARN:  return "WARN";
    case LOG_INFO:  return "INFO";
    default:        return "DEBUG";
  }
}

// NTP wall clock (UTC+8, via configTime -> setenv("TZ")) once synced;
// "+HH:MM:SS" uptime before. time() + localtime_r never blocks — unlike
// getLocalTime(), which polls with delay() even at timeout 0.
// BOTH forms are exactly 9 chars so the message column never moves:
//   "+00:00:03" (uptime, '+' prefix) | " 02:49:32" (wall, leading space)
// Uptime saturates at +99:59:59 — the field must never widen.
static void logTimestamp(char* out, size_t len) {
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
static void logf(LogLevel lvl, const char* tag, const char* fmt, ...) {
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
static void logRawLine(const char* s) {
  if (logMutex) xSemaphoreTake(logMutex, portMAX_DELAY);
  Serial.write((const uint8_t*)s, strlen(s));
  if (logMutex) xSemaphoreGive(logMutex);
}

// One-time event when the clock first becomes NTP-synced. Called from loop().
static void checkNtpSyncEvent() {
  if (!ntpSyncEventLogged && time(nullptr) > 1700000000) {
    ntpSyncEventLogged = true;
    logf(LOG_INFO, "SYS", ">> NTP synced");
  }
}

// 'v' command: cycle ERROR -> WARN -> INFO -> DEBUG and report the new level.
static void cycleLogVerbosity() {
  logLevel = (LogLevel)((logLevel + 1) % 4);
  logf(LOG_INFO, "SYS", ">> verbosity %s", logLevelName(logLevel));
}

// ============================================================================
// 5a2) CHANGE-DETECTION DEDUP — a repeating condition prints once on entry,
//      stays quiet while it repeats (count tracked for the status table),
//      and re-prints a "still failing" reminder at most every
//      LOG_REMIND_INTERVAL_MS. NetReportState below reuses this policy for
//      the two Supabase HTTP channels.
// ============================================================================
struct DedupState {
  bool          active       = false;
  char          cond[24]     = "";
  uint32_t      count        = 0;
  unsigned long sinceMs      = 0;
  unsigned long lastRemindMs = 0;
};

// Returns 1 = new/changed condition (caller prints the line),
//         2 = reminder due   (caller prints "still failing ..."),
//         0 = keep quiet.
static int dedupObserve(DedupState& s, const char* cond, unsigned long now) {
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

static void dedupClear(DedupState& s) {
  s.active = false;
  s.count  = 0;
}

// "x<count>, <minutes> min" — shared tail for "still failing" reminders.
static void dedupStats(const DedupState& s, unsigned long now,
                       char* out, size_t n) {
  snprintf(out, n, "x%lu, %lu min",
           (unsigned long)s.count, (now - s.sinceMs) / 60000UL);
}

// ============================================================================
// 5a3) FLAP GUARD — anti-spam for oscillating sensor conditions (HX711 raw
//      data / readiness, HC-SR04 pings). A bad condition must persist
//      FLAP_BAD_ON evaluations before its fault line is logged, and recovery
//      is only logged after FLAP_RECOVER_GOOD consecutive good evaluations —
//      so a single good sample can never produce a "recovered" line.
//      Transitions are counted in a rolling FLAP_WINDOW_MS window; at
//      FLAP_MAX transitions the guard logs "unstable (flapping xN in 60 s)"
//      once and suppresses ALL further fault/recovery lines until the
//      condition has been continuously good for FLAP_STABLE_MS. The flap
//      counter stays visible in the status table.
// ============================================================================
struct FlapGuard {
  uint8_t       badStreak     = 0;    // consecutive bad evaluations
  uint16_t      goodStreak    = 0;    // consecutive good evaluations
  bool          badReported   = false; // fault line currently "in effect"
  bool          suppressed    = false; // unstable: fault/recover lines muted
  uint8_t       flapCount     = 0;    // transitions in current window
  unsigned long windowStartMs = 0;
  unsigned long lastBadMs     = 0;    // last bad eval (stable-timer base)
};

static constexpr uint8_t  FLAP_BAD_ON       = 3;     // evals before FAULT line
static constexpr uint8_t  FLAP_RECOVER_GOOD = 5;     // good evals before recovery
static constexpr uint16_t FLAP_WINDOW_MS    = 60000; // flap-counting window
static constexpr uint16_t FLAP_STABLE_MS    = 60000; // suppression release time
static constexpr uint8_t  FLAP_MAX          = 3;     // transitions -> unstable

enum FlapEvent : uint8_t { FLAP_NONE = 0, FLAP_FAULT, FLAP_RECOVER, FLAP_UNSTABLE };

// One evaluation. `bad` = the condition is currently failing.
// Returns FLAP_FAULT / FLAP_RECOVER / FLAP_UNSTABLE when the caller should
// print a line; FLAP_NONE otherwise. Table code reads guard state directly.
static FlapEvent flapEval(FlapGuard& g, bool bad, unsigned long now) {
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

// Wi-Fi event handler for disconnect reason logging
static void wifiDisconnectEvent(WiFiEvent_t event, WiFiEventInfo_t info) {
  (void)event;
  logf(LOG_DEBUG, "WIFI", "disconnect reason=%d", info.wifi_sta_disconnected.reason);
}

// LAN auto-discovery state. wifiGotIpPending is written by the Wi-Fi event
// task and only sets a flag — all network work (mDNS restart, UDP bind,
// broadcast) happens on loopTask so the callback stays ISR/task-safe.
static volatile bool wifiGotIpPending = false;
static WiFiUDP discoveryUdp;
static bool discoveryUdpBound = false;
static unsigned long lastDiscoveryBeaconMs = 0;

// Stage 2: runtime local-API token (NVS-backed), cloud endpoint sync, and
// the 30 s offline LAN pairing window. activeLocalToken is written by
// loopTask (pairing/init) and read by the HTTP handler on loopTask and by the
// cloud task (endpoint sync) — a fixed 65-byte buffer, always NUL-terminated.
static char          activeLocalToken[65];
static Preferences   authPrefs;
static volatile bool deviceEndpointSyncPending = false;  // loopTask/event -> cloud task
static bool          pairingActive = false;              // loopTask only
static unsigned long pairingExpiresMs = 0;               // loopTask only
static uint8_t       pairButtonLastRaw = HIGH;            // loopTask only
static bool          pairButtonLatched = false;           // loopTask only

static void wifiGotIpEvent(WiFiEvent_t event, WiFiEventInfo_t info) {
  (void)event;
  (void)info;
  wifiGotIpPending = true;
  deviceEndpointSyncPending = true;   // DHCP IP may have changed -> re-sync
}

// ============================================================================
// 15) setup() / loop__
// ============================================================================

#include "secrets.h"

// ============================================================================
// 1) EXACT VERIFIED HARDWARE PINOUT (Do NOT change)
// ============================================================================
// --- HX711 load cell / hopper / float / safety constants live in ---
// --- include/config/system_config.h (included above; do not redefine) ---
// ============================================================================
// 3) ENUMS & PLAIN-DATA SNAPSHOT (state machines stay hardware-only)
// ============================================================================
enum WaterState : uint8_t {
  WATER_IDLE = 0,            // pump off; both floats monitored
  WATER_AUTO_REFILLING,      // P19 tray-low auto refill: pump ON until tray full / P25 empty / 30 s cap
  WATER_REFILLING,           // manual refill via 'w' / refill_water: pump ON for PUMP_REFILL_DURATION_MS
  WATER_TANK_EMPTY_LOCKOUT,  // reservoir (P25) empty -> pump locked out until water returns
  WATER_PUMP_TIMEOUT_FAULT   // 30 s exceeded -> latched fault, requires 'r' reset
};

enum FeedState : uint8_t {
  FEED_IDLE = 0,             // auger off, waiting for a dispense request
  FEED_DISPENSING,           // auger ON, dosing until TARGET_BOWL_GRAMS
  FEED_TIMEOUT_FAULT         // 15 s exceeded -> latched fault, requires 'r' reset
};

// Staggered (non-blocking) ultrasonic measurement phases. The HC-SR04 needs
// ~40 ms between pings, so the 3 samples are spread across loop() iterations
// instead of back-to-back pulseIn() calls.
enum HopperPhase : uint8_t {
  HOP_IDLE = 0,
  HOP_PING_1, HOP_GAP_12,
  HOP_PING_2, HOP_GAP_23,
  HOP_PING_3
};

// Everything a future Supabase telemetry push will want. Plain data, no hardware
// dependencies — Step 3 can serialize this directly.
struct SystemTelemetry {
  FeedState  feedState;
  WaterState waterState;
  bool       reservoirEmpty;    // debounced: main reservoir (P25) has no water
  bool       trayLow;           // debounced: water tray (P19) is low
  uint8_t    trayRaw;           // last raw P19 sample (diagnostics)
  uint8_t    trayDebounced;     // last debounced P19 level (diagnostics)
  float      hopperCm;          // < 0 when no valid ping this cycle
  float      hopperPercent;     // 0..100, or < 0 when no valid reading
  float      bowlGrams;         // last known tare-relative bowl weight
  bool       scaleOk;           // true when the HX711 responded to the last poll
};

// ============================================================================
// 4) DEBOUNCER (generic, reused for both float switches)
// ============================================================================
// Time-integrated (leaky-bucket) debouncer. Instead of resetting the debounce
// timer on every sample that differs (which lets microsecond motor EMI spikes
// starve a legitimate transition forever), it integrates "time spent away from
// the stable state": noise spikes only nudge the accumulator, sustained
// changes commit once the accumulated time crosses debounceMs.
struct DebouncedInput {
  uint8_t       pin;
  uint8_t       stableState;    // debounced output
  uint8_t       lastRaw;        // most recent raw digitalRead() sample (diagnostics)
  unsigned long lastPollMs;     // when debounceUpdate() last ran (for dt)
  unsigned long candidateMs;    // accumulated time spent reading != stableState
  unsigned long debounceMs;     // accumulated away-time required to accept a change
};

static DebouncedInput makeDebouncedInput(uint8_t pin, unsigned long debounceMs) {
  DebouncedInput d;
  d.pin          = pin;
  d.stableState  = (uint8_t)digitalRead(pin);   // assume current level at boot is stable
  d.lastRaw      = d.stableState;
  d.lastPollMs   = millis();
  d.candidateMs  = 0;
  d.debounceMs   = debounceMs;
  return d;
}

// Call once per loop(). Returns true if `stableState` changed this call.
static bool debounceUpdate(DebouncedInput &in, unsigned long now) {
  const unsigned long dt = now - in.lastPollMs;   // wraparound-safe
  in.lastPollMs = now;

  const uint8_t raw = (uint8_t)digitalRead(in.pin);
  in.lastRaw = raw;

  if (raw != in.stableState) {
    // Away from stable: accumulate. A single EMI glitch adds only ~one dt.
    in.candidateMs += dt;
    if (in.candidateMs >= in.debounceMs) {
      in.stableState = raw;
      in.candidateMs = 0;
      return true;
    }
  } else {
    // Back at stable: leak the accumulator down instead of hard-resetting it,
    // so brief noise dips don't erase progress toward a real transition.
    if (in.candidateMs > dt) {
      in.candidateMs -= dt;
    } else {
      in.candidateMs = 0;
    }
  }
  return false;
}

// ============================================================================
// 5) GLOBALS
// ============================================================================
HX711 scale;

DebouncedInput floatReservoir = {PIN_FLOAT_RESERVOIR, HIGH, HIGH, 0, 0, FLOAT_DEBOUNCE_MS};
DebouncedInput floatTray      = {PIN_FLOAT_TRAY,      HIGH, HIGH, 0, 0, FLOAT_DEBOUNCE_MS};

WaterState waterState = WATER_IDLE;
FeedState  feedState  = FEED_IDLE;

// Dispense request flag — set by BOTH the Serial 'f' command today and (in
// Step 2) the NTP scheduler. The feed state machine consumes it.
bool feedRequested = false;

unsigned long pumpStartMs    = 0;   // when the current REFILLING run started
unsigned long feedStartMs    = 0;   // when the current DISPENSING run started

float bowlGrams   = 0.0f;
unsigned long lastScaleReadMs = 0;   // last time a valid HX711 sample arrived (0 = never)
bool  scaleOk     = false;           // true while a valid sample arrived within the last 500 ms

HopperPhase   hopperPhase    = HOP_IDLE;
unsigned long hopperNextMs   = 0;
unsigned long lastHopperMs   = 0;   // last completed measurement cycle (or boot)
float         hopperCm       = ULTRASONIC_TIMEOUT_CM;  // < 0 => no valid data yet
float         hopperPercent  = -1.0f;
float         hopperAccumCm  = 0.0f;
uint8_t       hopperValidCnt = 0;

unsigned long lastTableMs       = 0;
static bool   tablePending      = false;   // 'd' / post-boot -> emit table ASAP
unsigned long lastHeartbeatMs   = 0;
unsigned long lastLedToggleMs   = 0;
bool          ledFaultOn        = false;
bool          estopLatched      = false;   // diagnostic only: set by emergencyStop(), cleared by resetFaults()
long          lastScaleRaw      = 0;       // last HX711 raw counts (averaged over SCALE_READ_SAMPLES)
uint8_t       hopperLastCycleValid = 0;    // valid pings in the most recent completed hopper cycle
static bool   hopperCycleDone      = false; // first hopper cycle has completed (table WAIT state)
static FlapGuard hopperGuard;               // anti-flap fault/recovery reporting

// Onboard schedule state (storage/engine live in section 11i below). Declared
// here because /telemetry reads them before that section is reached.
static uint8_t feedScheduleCount    = 0;
// Last feed trigger source: "none" | "serial" | "command" | "schedule"
static char    lastFeedTriggerSource[16] = "none";

// Wi-Fi reconnect tracking (prevents WiFi.begin() spam in loop())
static unsigned long lastWifiAttemptMs = 0;
static bool          wifiWasConnected = false;
static DedupState    wifiRetryDedup;   // "still failing: Wi-Fi reconnect ..." reminders

// ============================================================================
// 5b) WI-FI & SUPABASE REST CONFIG (Step 3 — layered on top of Step 1)
// ============================================================================

// Supabase REST endpoint (built from SUPABASE_URL in secrets.h)
static const char* SUPABASE_REST_HOST = "tndjxgdbmtxlaqbcjndt.supabase.co";  // set in setup() from SUPABASE_URL

// Wi-Fi connection (10 s hard timeout so standalone boot still works offline)
// volatile: written by loopTask, read by the cloud-sync task
static volatile bool   wifiConnected       = false;

// ============================================================================
// 5c) PHASE 1: LOCAL HTTP SERVER, COMMAND QUEUES, NVS JOURNAL, CLOUD TASK
// ============================================================================

// Local HTTP server — /health only in this phase. Handlers must be short and
// must never touch actuators, sensors, or perform network I/O.
static WebServer httpServer(HTTP_SERVER_PORT);

// Emergency-stop overflow slot (single producer = cloud task, consumer =
// loopTask). Used only when estopQueue itself is full: the command ID is
// preserved and the command still goes through handleQueuedCommand() —
// journaling included — so no unjournaled path remains for estop.
static volatile bool estopOverflowPending = false;
static char          estopOverflowId[40];
static uint8_t       estopOverflowOrigin = 0;
// Guards the estopOverflowPending/estopOverflowId pair (producer: cloud task,
// consumer: loopTask). portENTER_CRITICAL is held only for a 40-byte copy.
static portMUX_TYPE  estopOverflowMux = portMUX_INITIALIZER_UNLOCKED;

// Command ingress message: produced by cloud task / future HTTP handlers,
// consumed by loopTask dispatcher.
enum CommandOrigin : uint8_t {
  CMD_ORIGIN_CLOUD = 0,
  CMD_ORIGIN_LOCAL = 1,
  CMD_ORIGIN_SERIAL = 2
};

struct CommandMsg {
  char id[40];
  char type[24];
  uint8_t origin;
};

struct LocalCommandRecord {
  char     id[40];
  char     type[24];
  char     state[16];
  bool     executed;
  char     reason[64];
  uint32_t updatedMs;
};

// Command result message: produced by loopTask dispatcher, consumed by the
// cloud task which PATCHes the Supabase command row.
struct CommandResult {
  char id[40];
  bool executed;      // true => firmware accepted into state machine ("done")
  char reason[64];    // human-readable detail for the commands.reason column
};

static QueueHandle_t commandQueue   = nullptr;   // CommandMsg, loop consumes
static QueueHandle_t estopQueue     = nullptr;   // CommandMsg, loop consumes FIRST (priority)
static QueueHandle_t resultQueue    = nullptr;   // CommandResult, cloud consumes
static QueueHandle_t ackQueue       = nullptr;   // AckMsg, cloud -> loop (journal owner)
static QueueHandle_t telemetryQueue = nullptr;   // SystemTelemetry, len 1
static TaskHandle_t  supabaseTaskHandle = nullptr;
static unsigned long lastTelemetrySnapshotMs = 0;

// Cloud -> loop acknowledgment: did the Supabase PATCH for this command ID
// succeed? Only the main loop mutates the journal; the cloud task never does.
struct AckMsg {
  char id[40];
  bool patchOk;
};

// --- Persistent command journal (NVS via Preferences) ---
// Journal lifecycle:
//   EXECUTING            - ID recorded before actuation; crash here => UNCERTAIN
//   RESULT_PENDING_ACK   - executed/rejected, result stored, awaiting Supabase PATCH ack
//   ACKNOWLEDGED         - Supabase confirmed the terminal status (evictable)
//   OUTCOME_UNCERTAIN    - boot-recovered EXECUTING entry; replayed as failure,
//                          becomes ACKNOWLEDGED once its result is reported+acked
// NOTE: "executed"/"done" means the command was accepted into the firmware
// state machine, NOT that the physical operation (e.g., auger run) finished.
// At-most-once policy: an ID is journaled before any hardware action and its
// stored result is replayed on redelivery — the physical operation is never
// blindly re-executed.
enum JournalState : uint8_t {
  JOURNAL_EXECUTING           = 0,
  JOURNAL_RESULT_PENDING_ACK  = 1,
  JOURNAL_ACKNOWLEDGED        = 2,
  JOURNAL_OUTCOME_UNCERTAIN   = 3
};
struct JournalEntry {
  char    id[40];
  uint8_t state;
  uint8_t executed;   // stored command outcome (true => Supabase "done")
  uint8_t inFlight;   // RAM-only: result emitted for journal_sync, awaiting ack
  char    reason[64];
};
// Sentinel CommandResult.id used by journal_sync batches to report how many
// entries remain unacknowledged (reason = decimal count). Never PATCHed.
static const char* JOURNAL_SYNC_STATUS_ID = "__SYNC_STATUS__";
static JournalEntry commandJournal[JOURNAL_MAX_ENTRIES];
static bool         journalLoaded  = false;
static Preferences  journalPrefs;
static LocalCommandRecord localCmdCache[LOCAL_CMD_CACHE_SIZE];
static uint8_t      localCmdCacheNext = 0;
static bool         localAuthWarningLogged = false;
static bool         mdnsStarted = false;
static String       lastMdnsIp;   // mDNS "advertising" logs once per address

// Forward declarations used across the Phase-1 sections below
static bool requestFeed(char* reason, size_t reasonLen);
static bool executeCommandType(const char* type, char* reason, size_t reasonLen);
static bool submitCommandToLoop(const char* id, const char* type,
                                uint8_t origin = CMD_ORIGIN_CLOUD);
static void processCommandQueue();
static void loadCommandJournal();
static bool storeCommandJournal();
static int  journalFind(const char* id);
static int  journalAlloc(bool forEstop);
static void journalMarkAcked(const char* id, bool patchOk);
static int  localCommandFind(const char* id);
static void sendLocalJson(int status, const char* state, const char* id,
                          const char* type, bool executed, const char* reason,
                          bool duplicate = false);
static bool isLocalRequestAuthorized();
static void noteFeedTrigger(const char* src);
static void handlePostCommand();
static void handleGetCommand();
static void handleQueuedCommand(const CommandMsg& msg);
static void emitJournalSyncBatch();
static bool sendCommandResult(const char* id, bool executed, const char* reason);
static void sendJournalAck(const char* id, bool patchOk);
static bool flushJournalSyncResults();
static void supabaseTask(void* param);
static void startMdnsAdvertising();
static void broadcastDiscoveryAnnounce();
static void handleUdpDiscovery(unsigned long now);
static void initLocalAuthToken();
static void persistLocalToken();
static void generateLocalTokenHex();
static bool supabaseSyncDeviceEndpoint();
static void handlePair();
static void openPairingWindow(const char* source);
static void updatePairingButton(unsigned long now);
static void handleGetSchedules();
static void handlePutSchedules();
static void handleStatus();
static void handleHealth();
static void handleTelemetry();
static void handleNotFound();
static void emergencyStop();
static void resetFaults();
static bool tareScale();
static void updateStatusTable(unsigned long now);
static void requestStatusTable();

// ============================================================================
// 6) ACTUATOR CHOKE POINTS (single place that writes the MOSFET gates)
// ============================================================================
static void setPump(bool on)  { digitalWrite(PIN_PUMP,  on ? HIGH : LOW); }
static void setAuger(bool on) { digitalWrite(PIN_AUGER, on ? HIGH : LOW); }

// ============================================================================
// 7) SMALL HELPERS
// ============================================================================
static const char* waterStateName(WaterState s) {
  switch (s) {
    case WATER_IDLE:               return "IDLE";
    case WATER_AUTO_REFILLING:     return "AUTO_REFILLING";
    case WATER_REFILLING:          return "REFILLING";
    case WATER_TANK_EMPTY_LOCKOUT: return "TANK_EMPTY_LOCKOUT";
    case WATER_PUMP_TIMEOUT_FAULT: return "PUMP_TIMEOUT_FAULT";
    default:                       return "?";
  }
}

// Pump operating mode for diagnostics / telemetry (water_mode field).
static const char* waterModeName(WaterState s) {
  switch (s) {
    case WATER_IDLE:               return "IDLE";
    case WATER_AUTO_REFILLING:     return "AUTO_REFILL";
    case WATER_REFILLING:          return "MANUAL_REFILL";
    case WATER_TANK_EMPTY_LOCKOUT: return "RESERVOIR_LOCKOUT";
    case WATER_PUMP_TIMEOUT_FAULT: return "FAULT";
    default:                       return "?";
  }
}

static const char* commandOriginName(uint8_t origin) {
  switch (origin) {
    case CMD_ORIGIN_LOCAL:  return "LOCAL";
    case CMD_ORIGIN_SERIAL: return "SERIAL";
    default:                return "CLOUD";
  }
}

static const char* feedStateName(FeedState s) {
  switch (s) {
    case FEED_IDLE:           return "FEED_IDLE";
    case FEED_DISPENSING:     return "DISPENSING";
    case FEED_TIMEOUT_FAULT:  return "FEED_TIMEOUT_FAULT";
    default:                  return "?";
  }
}

// Float switches (both INPUT_PULLUP hinged levers, FLOAT_ACTIVE_STATE=LOW
// when no water / lever hanging straight, closed to GND):
//   P25 main reservoir — WATER_AVAILABLE (pin HIGH, lever angled up by
//       water, switch open) vs RESERVOIR_EMPTY (pin LOW, debounced). Safety
//       monitor / dry-run interlock only.
//   P19 water tray — WATER_AVAILABLE (pin HIGH) vs TRAY_LOW (pin LOW,
//       debounced). Automatic refill trigger for the R385 pump.
static bool reservoirIsEmpty() { return floatReservoir.stableState == FLOAT_RESERVOIR_EMPTY_STATE; }
static bool trayIsLow()         { return floatTray.stableState == FLOAT_TRAY_LOW_STATE; }

static float hopperPercentFromCm(float cm) {
  // HOPPER_EMPTY_CM (far) -> 0 %, HOPPER_FULL_CM (near) -> 100 %. Clamped.
  float pct = (HOPPER_EMPTY_CM - cm) * 100.0f / (HOPPER_EMPTY_CM - HOPPER_FULL_CM);
  if (pct < 0.0f)   pct = 0.0f;
  if (pct > 100.0f) pct = 100.0f;
  return pct;
}

// Trigger the HC-SR04 once. Returns distance in cm, or ULTRASONIC_TIMEOUT_CM
// (-1.0) if no echo arrives within PING_TIMEOUT_US. Blocks at most 30 ms —
// inherent to pulseIn(); called at most 3 times per 2 s.
static float readUltrasonicCm() {
  digitalWrite(PIN_TRIG, LOW);
  delayMicroseconds(2);
  digitalWrite(PIN_TRIG, HIGH);
  delayMicroseconds(10);
  digitalWrite(PIN_TRIG, LOW);

  unsigned long durationUs = pulseIn(PIN_ECHO, HIGH, PING_TIMEOUT_US);
  if (durationUs == 0UL) {
    return ULTRASONIC_TIMEOUT_CM;   // timeout / sensor disconnected
  }
  return (durationUs * 0.0343f) / 2.0f;  // speed of sound, round trip
}

static void pingIntoAccumulator() {
  float d = readUltrasonicCm();
  if (d != ULTRASONIC_TIMEOUT_CM && isfinite(d)) {
    hopperAccumCm += d;
    hopperValidCnt++;
  }
  // Timeouts are counted silently; finishHopperCycle() prints one summary line.
}

// Hopper health reporting goes through hopperGuard (FlapGuard): a cycle with
// < 3 valid pings is "bad". The fault line needs FLAP_BAD_ON consecutive bad
// cycles, recovery needs FLAP_RECOVER_GOOD consecutive fully-valid cycles, and
// rapid fault<->recover oscillation collapses into a single "unstable" line
// with further fault/recover lines suppressed until 60 s of stable readings.
// The flap counter stays visible in the status table.
static void reportHopperHealth(unsigned long now) {
  const bool bad = (hopperValidCnt < 3);
  switch (flapEval(hopperGuard, bad, now)) {
    case FLAP_FAULT:
      if (hopperValidCnt == 0) {
        logf(LOG_WARN, "HOPPER", "FAULT no echo, 0/3 pings (check TRIG=P%d ECHO=P%d)",
             PIN_TRIG, PIN_ECHO);
      } else {
        logf(LOG_WARN, "HOPPER", "%u/3 ultrasonic pings timed out",
             (unsigned)(3 - hopperValidCnt));
      }
      break;
    case FLAP_RECOVER:
      logf(LOG_INFO, "HOPPER", ">> recovered: stable 3/3 pings (%.1f cm)",
           (double)hopperCm);
      break;
    case FLAP_UNSTABLE:
      logf(LOG_WARN, "HOPPER", ">> unstable (flapping x%u in 60 s)",
           (unsigned)hopperGuard.flapCount);
      break;
    default: break;
  }
}

static void finishHopperCycle(unsigned long now) {
  hopperCycleDone      = true;
  hopperLastCycleValid = hopperValidCnt;
  if (hopperValidCnt > 0) {
    hopperCm      = hopperAccumCm / (float)hopperValidCnt;
    hopperPercent = hopperPercentFromCm(hopperCm);
  } else {
    hopperCm      = ULTRASONIC_TIMEOUT_CM;   // keep % stale but flag cm invalid
    hopperPercent = -1.0f;
  }
  reportHopperHealth(now);
}

// ============================================================================
// 8) DUAL-FLOAT WATER PUMP STATE MACHINE
//    P19 (water tray) is the refill trigger; P25 (main reservoir) is the
//    dry-run safety interlock. Both floats use the same debounced stable
//    state, so ripples/vibration cannot chatter the MOSFET.
//
//    IDLE -> (P19 tray low, P25 has water) -> AUTO_REFILLING
//    AUTO_REFILLING -> (P19 full | P25 empty | 30 s cap) -> IDLE/LOCKOUT/FAULT
//    IDLE -> (manual refill 'w'/refill_water) -> REFILLING (bounded 5 s,
//             same P19-full / P25-empty / 30 s protections)
//    any pumping state -> (P25 empty) -> TANK_EMPTY_LOCKOUT -> (water) -> IDLE
// ============================================================================
static void enterWaterLockout() {
  setPump(false);
  waterState = WATER_TANK_EMPTY_LOCKOUT;
  logf(LOG_ERROR, "WATER", ">> reservoir P%d EMPTY -> TANK_EMPTY_LOCKOUT (pump P%d locked OFF)",
       PIN_FLOAT_RESERVOIR, PIN_PUMP);
}

static void enterPumpTimeoutFault(const char* context) {
  setPump(false);
  waterState = WATER_PUMP_TIMEOUT_FAULT;
  logf(LOG_ERROR, "WATER", ">> %s 30 s dry-run timeout -> PUMP_TIMEOUT_FAULT (latched; press 'r')",
       context);
}

static void updateWaterStateMachine(unsigned long now) {
  // 1) Debounce BOTH floats — every decision uses stable state only.
  debounceUpdate(floatReservoir, now);
  debounceUpdate(floatTray, now);

  const bool reservoirEmpty = reservoirIsEmpty();
  const bool trayLow         = trayIsLow();
  const bool trayFull        = !trayLow;   // P19 back to WATER_AVAILABLE = full

  switch (waterState) {
    case WATER_IDLE:
      setPump(false);
      if (reservoirEmpty) {
        enterWaterLockout();               // reservoir empty -> pump locked out
      } else if (trayLow && !estopLatched) {
        // Automatic tray refill: P19 low + P25 confirms water available.
        pumpStartMs = now;
        waterState  = WATER_AUTO_REFILLING;
        setPump(true);
        logf(LOG_INFO, "WATER", ">> tray P%d LOW -> AUTO_REFILL (pump P%d ON)",
             PIN_FLOAT_TRAY, PIN_PUMP);
      }
      break;

    case WATER_AUTO_REFILLING:
      // Highest priority: reservoir ran dry mid-cycle -> immediate lockout.
      if (reservoirEmpty) {
        enterWaterLockout();
      } else if (trayFull) {
        // P19 debounced back to water-available -> immediate shutoff.
        setPump(false);
        waterState = WATER_IDLE;
        logf(LOG_INFO, "WATER", ">> tray P%d full -> AUTO_REFILL complete, pump OFF",
             PIN_FLOAT_TRAY);
      } else if ((now - pumpStartMs) >= PUMP_TIMEOUT_MS) {
        enterPumpTimeoutFault("auto-refill");
      }
      break;

    case WATER_REFILLING:
      // Manual refill ('w' bench key / refill_water command).
      if (reservoirEmpty) {
        enterWaterLockout();               // reservoir ran dry while pump was on
      } else if (trayFull) {
        // P19 full shutoff applies to manual cycles too.
        setPump(false);
        waterState = WATER_IDLE;
        logf(LOG_INFO, "WATER", ">> tray P%d full during manual refill -> pump OFF",
             PIN_FLOAT_TRAY);
      } else if ((now - pumpStartMs) >= PUMP_TIMEOUT_MS) {
        enterPumpTimeoutFault("manual refill");
      } else if ((now - pumpStartMs) >= PUMP_REFILL_DURATION_MS) {
        // Bounded 5 s manual refill cycle complete -> back to monitoring IDLE.
        setPump(false);
        waterState = WATER_IDLE;
        logf(LOG_INFO, "WATER", ">> manual refill complete -> IDLE");
      }
      break;

    case WATER_TANK_EMPTY_LOCKOUT:
      setPump(false);                      // hard guarantee: pump stays off
      if (!reservoirEmpty) {
        waterState = WATER_IDLE;           // reservoir refilled -> re-evaluate on next pass
        logf(LOG_INFO, "WATER", ">> reservoir P%d has water again -> lockout cleared, IDLE",
             PIN_FLOAT_RESERVOIR);
      }
      break;

    case WATER_PUMP_TIMEOUT_FAULT:
      setPump(false);                      // latched until operator presses 'r'
      break;
  }
}

// ============================================================================
// 9) FEED DISPENSING STATE MACHINE
//    FEED_IDLE -> (feedRequested) -> DISPENSING -> (TARGET_BOWL_GRAMS | 15 s)
// ============================================================================
static void updateBowlWeight(unsigned long now) {
  // HX711 outputs ~10 samples/s, far slower than loop(). Polling readiness every
  // pass would flap scaleOk false between conversions, so freshness (last valid
  // sample <= 500 ms ago) is the source of truth for "scale OK".
  if (scale.is_ready()) {
    // read_average() + (raw - offset)/scale reproduces get_units() exactly while
    // also exposing the raw ADC counts for diagnostics — identical acquisition,
    // no extra HX711 conversions.
    long rawAvg = scale.read_average(SCALE_READ_SAMPLES);
    float reading = (float)(rawAvg - scale.get_offset()) / scale.get_scale();
    if (isfinite(reading)) {
      bowlGrams        = reading;
      lastScaleRaw     = rawAvg;
      lastScaleReadMs  = now;
    }
  }
  scaleOk = (lastScaleReadMs > 0UL) && ((now - lastScaleReadMs) <= 500UL);
}

static void updateFeedStateMachine(unsigned long now) {
  updateBowlWeight(now);

  switch (feedState) {
    case FEED_IDLE:
      setAuger(false);
      if (feedRequested) {
        feedRequested = false;
        setAuger(true);
        feedStartMs = now;
        feedState   = FEED_DISPENSING;
        logf(LOG_INFO, "FEED", ">> dispense requested -> DISPENSING (auger P%d ON)",
             PIN_AUGER);
      }
      break;

    case FEED_DISPENSING:
      if (scaleOk && bowlGrams >= TARGET_BOWL_GRAMS) {
        setAuger(false);
        feedState = FEED_IDLE;
        logf(LOG_INFO, "FEED", ">> bowl target reached (%.1f g >= %.1f g) -> auger OFF, IDLE",
             (double)bowlGrams, (double)TARGET_BOWL_GRAMS);
      } else if ((now - feedStartMs) >= FEED_TIMEOUT_MS) {
        setAuger(false);
        feedState = FEED_TIMEOUT_FAULT;
        logf(LOG_ERROR, "FEED", ">> 15 s safety timeout -> FEED_TIMEOUT_FAULT (hopper empty/jam? press 'r')");
      }
      break;

    case FEED_TIMEOUT_FAULT:
      setAuger(false);                     // latched until operator presses 'r'
      feedRequested = false;                // drop any queued requests until cleared
      break;
  }
}

// ============================================================================
// 9b) HX711 HEALTH MONITOR (logging only — does NOT change how the scale is
//     read). Evaluated once per second through two FlapGuards: bad raw data /
//     stale samples, and persistent !is_ready(). Faults need FLAP_BAD_ON
//     consecutive bad evals, recovery needs FLAP_RECOVER_GOOD good evals, and
//     oscillation collapses into one "unstable" line — so DT flapping never
//     spams the log.
// ============================================================================
static FlapGuard scaleDataGuard;    // no-data / stale raw readings
static FlapGuard scaleReadyGuard;   // persistent HX711 !is_ready()

static bool scaleRawIsBad(long raw) {
  // 0 = all-zeros, -1 = all-ones (the HX711 no-data signature), and any
  // positive 2^n - 1 pattern (255, 4095, 0x1FFFFF = 2097151, ...) is the
  // signature of a floating/mid-supply DT line. Logging only — the raw value
  // is still passed through to updateBowlWeight() and /telemetry unchanged.
  return raw == 0L || raw == -1L || (raw > 0L && (raw & (raw + 1L)) == 0L);
}

static void updateSensorHealth(unsigned long now) {
  static unsigned long lastEvalMs = 0;
  if ((now - lastEvalMs) < 1000UL) return;
  lastEvalMs = now;

  const bool ready      = scale.is_ready();
  const bool haveSample = (lastScaleReadMs != 0UL);
  // Bad data = we have samples but none are fresh (scaleOk = <=500 ms old),
  // or the latest raw is a floating-line pattern. Never-sampled is neutral:
  // readiness is judged by the ready guard instead.
  const bool dataBad    = haveSample && (!scaleOk || scaleRawIsBad(lastScaleRaw));

  switch (flapEval(scaleDataGuard, dataBad, now)) {
    case FLAP_FAULT:
      logf(LOG_WARN, "SCALE", ">> FAULT no data (check DT=P%d SCK=P%d, power)",
           PIN_HX711_DT, PIN_HX711_SCK);
      break;
    case FLAP_RECOVER:
      logf(LOG_INFO, "SCALE", ">> recovered raw=%ld (%.1f g)",
           lastScaleRaw, (double)bowlGrams);
      break;
    case FLAP_UNSTABLE:
      logf(LOG_WARN, "SCALE", ">> unstable (flapping x%u in 60 s)",
           (unsigned)scaleDataGuard.flapCount);
      break;
    default: break;
  }

  switch (flapEval(scaleReadyGuard, !ready, now)) {
    case FLAP_FAULT:
      logf(LOG_WARN, "SCALE", "HX711 NOT_READY (check DT=P%d SCK=P%d, power)",
           PIN_HX711_DT, PIN_HX711_SCK);
      break;
    case FLAP_RECOVER:
      logf(LOG_INFO, "SCALE", ">> HX711 ready again (DT=P%d SCK=P%d)",
           PIN_HX711_DT, PIN_HX711_SCK);
      break;
    case FLAP_UNSTABLE:
      logf(LOG_WARN, "SCALE", ">> ready-state unstable (flapping x%u in 60 s)",
           (unsigned)scaleReadyGuard.flapCount);
      break;
    default: break;
  }
}

// ============================================================================
// 10) FILTERED HOPPER LEVEL MONITOR (HC-SR04, staggered non-blocking pings)
// ============================================================================
static void updateHopperMonitor(unsigned long now) {
  switch (hopperPhase) {
    case HOP_IDLE:
      if ((now - lastHopperMs) >= HOPPER_SAMPLE_INTERVAL_MS) {
        hopperAccumCm  = 0.0f;
        hopperValidCnt = 0;
        hopperPhase    = HOP_PING_1;   // first ping happens on the next loop pass
      }
      break;

    case HOP_PING_1:
      pingIntoAccumulator();
      hopperPhase  = HOP_GAP_12;
      hopperNextMs = now + HOPPER_PING_GAP_MS;
      break;

    case HOP_GAP_12:
      if (now >= hopperNextMs) hopperPhase = HOP_PING_2;
      break;

    case HOP_PING_2:
      pingIntoAccumulator();
      hopperPhase  = HOP_GAP_23;
      hopperNextMs = now + HOPPER_PING_GAP_MS;
      break;

    case HOP_GAP_23:
      if (now >= hopperNextMs) hopperPhase = HOP_PING_3;
      break;

    case HOP_PING_3:
      pingIntoAccumulator();
      finishHopperCycle(now);
      lastHopperMs = now;                  // interval measured from cycle END
      hopperPhase  = HOP_IDLE;
      break;
  }
}

// ============================================================================
// 11) TELEMETRY SNAPSHOT (consumed by status line now; Supabase sync later)
// ============================================================================
static SystemTelemetry buildTelemetry() {
  SystemTelemetry t;
  t.feedState     = feedState;
  t.waterState    = waterState;
  t.reservoirEmpty = reservoirIsEmpty();
  t.trayLow        = trayIsLow();
  t.trayRaw        = floatTray.lastRaw;
  t.trayDebounced  = floatTray.stableState;
  t.hopperCm      = hopperCm;
  t.hopperPercent = hopperPercent;
  t.bowlGrams     = bowlGrams;
  t.scaleOk       = scaleOk;
  return t;
}

// ============================================================================
// 11c) SUPABASE REST: PUSH TELEMETRY
// ============================================================================

// Rate limiter + change detector for the Supabase HTTP channels (runs on the
// cloud task only — single-threaded, no locking needed). Policy:
//   - first result and every OK<->FAIL / HTTP-code change prints immediately
//   - an unchanged failure only increments failCount (shown in the status
//     table) and re-prints a "still failing" reminder at most every
//     LOG_REMIND_INTERVAL_MS
//   - recovery (FAIL -> OK) always prints
// The first HTTP 401 additionally prints a one-time auth hint.
struct NetReportState {
  bool           printed      = false;
  int            lastCode     = 0;
  bool           lastOk       = false;
  bool           failActive   = false;
  unsigned long  lastOkMs     = 0;   // last verified-OK time (0 = never)
  unsigned long  failSinceMs  = 0;
  unsigned long  lastRemindMs = 0;
  uint32_t       failCount    = 0;
};
static NetReportState netPatchState;   // device_state telemetry PATCH
static NetReportState netGetState;     // pending-commands GET
static NetReportState netEndpointState;// sync_device_endpoint RPC
static bool           cloudAuthHintPrinted = false;

static void maybePrintAuthHint(int httpCode) {
  if (httpCode == 401 && !cloudAuthHintPrinted) {
    cloudAuthHintPrinted = true;
    logf(LOG_WARN, "CLOUD", ">> Cloud auth rejected: anon apikey only (no JWT). Local mode unaffected.");
  }
}

static bool reportNetResult(const char* label, int httpCode, bool ok, NetReportState& s) {
  const unsigned long now = millis();
  if (!s.printed) {
    s.printed      = true;
    s.lastCode     = httpCode;
    s.lastOk       = ok;
    s.failActive   = !ok;
    s.lastRemindMs = now;
    if (ok) {
      s.lastOkMs   = now;
      s.failCount  = 0;
    } else {
      s.failCount    = 1;
      s.failSinceMs  = now;
    }
    if (!ok) {
      logf(LOG_WARN, "CLOUD", "%s -> HTTP %d FAIL (first failure)", label, httpCode);
      maybePrintAuthHint(httpCode);
    } else {
      logf(LOG_INFO, "CLOUD", ">> %s -> HTTP %d OK", label, httpCode);
    }
    return true;
  }
  if (httpCode != s.lastCode || ok != s.lastOk) {
    s.lastCode = httpCode;
    s.lastOk   = ok;
    if (ok) {
      s.failActive = false;
      s.lastOkMs   = now;
      s.failCount  = 0;
      logf(LOG_INFO, "CLOUD", ">> %s recovered -> HTTP %d OK", label, httpCode);
    } else {
      s.failActive   = true;
      s.failCount    = 1;
      s.failSinceMs  = now;
      s.lastRemindMs = now;
      logf(LOG_WARN, "CLOUD", ">> %s -> HTTP %d FAIL", label, httpCode);
      maybePrintAuthHint(httpCode);
    }
    return true;
  }
  if (!ok) {
    s.failCount++;
    if ((now - s.lastRemindMs) >= LOG_REMIND_INTERVAL_MS) {
      s.lastRemindMs = now;
      logf(LOG_WARN, "CLOUD", "still failing: %s HTTP %d x%lu, %lu min",
           label, httpCode, (unsigned long)s.failCount,
           (now - s.failSinceMs) / 60000UL);
      return true;
    }
  }
  return false;
}

static void supabasePushTelemetry(const SystemTelemetry& t) {
  if (!wifiConnected || !SUPABASE_REST_HOST) return;

  const char* hopperStatus;
  if (t.hopperCm < 0.0f) hopperStatus = "error";
  else if (t.hopperPercent <= 0.0f) hopperStatus = "empty";
  else if (t.hopperPercent <= 33.0f) hopperStatus = "low";
  else hopperStatus = "full";

  // Reservoir float (P25): empty -> "low" (closest existing schema value).
  const char* reservoirStatus = t.reservoirEmpty ? "low" : "ok";

  // Water tray float (P19): low -> "low"; the legacy trough_* columns are
  // repurposed for the tray (NOT NULL in the schema, now genuinely driven).
  const char* trayStatus = t.trayLow ? "low" : "ok";

  const char* systemState;
  if (t.feedState == FEED_DISPENSING) {
    systemState = "feeding";
  } else if (t.waterState == WATER_REFILLING ||
             t.waterState == WATER_AUTO_REFILLING) {
    systemState = "refilling";
  } else {
    systemState = "idle";
  }

  JsonDocument doc;
  doc["feed_weight_g"]    = (int)t.bowlGrams;
  doc["hopper_cm"]        = t.hopperCm;
  doc["hopper_percent"]   = t.hopperPercent;
  doc["scale_ok"]         = t.scaleOk;
  doc["reservoir_dry"]    = t.reservoirEmpty;
  doc["hopper_status"]    = hopperStatus;
  doc["reservoir_status"] = reservoirStatus;
  doc["trough_low"]       = t.trayLow;
  doc["trough_status"]    = trayStatus;
  doc["tray_water_available"]  = !t.trayLow;
  doc["tray_float_raw"]        = (int)t.trayRaw;
  doc["tray_float_debounced"]  = (int)t.trayDebounced;
  doc["water_mode"]            = waterModeName(t.waterState);
  doc["system_state"]     = systemState;
  time_t t_now = time(nullptr);
struct tm timeinfo;
gmtime_r(&t_now, &timeinfo);
char timeBuf[32];
strftime(timeBuf, sizeof(timeBuf), "%Y-%m-%dT%H:%M:%SZ", &timeinfo);
doc["last_seen"] = (t_now > 1700000000) ? String(timeBuf) : String("2026-11-27T00:00:00Z");

  String json;
  serializeJson(doc, json);

  String url = String("https://") + SUPABASE_REST_HOST +
               "/rest/v1/device_state?device_id=eq." + DEVICE_ID;

  WiFiClientSecure client;
  client.setInsecure();

  HTTPClient http;
  http.setTimeout(5000);
  http.begin(client, url);

  http.addHeader("apikey", SUPABASE_ANON_KEY);
  http.addHeader("Content-Type", "application/json");

  int httpCode = http.PATCH(json);
  const bool patchOk = (httpCode > 0 && (httpCode == 200 || httpCode == 204));

  // Change-detected status line: first result / status change / recovery print
  // immediately; an unchanged failure only counts and reminds every
  // LOG_REMIND_INTERVAL_MS (counter visible in the status table).
  reportNetResult("PATCH device_state", httpCode, patchOk, netPatchState);
  if (httpCode <= 0) {
    logf(LOG_DEBUG, "CLOUD", "PATCH device_state error: %s",
         http.errorToString(httpCode).c_str());
  }

  http.end();
  client.stop();
}

// ============================================================================
// 11d) COMMAND EXECUTION (shared by Serial, cloud task, future HTTP handlers)
//     Runs ONLY on loopTask — the sole owner of actuator writes.
// ============================================================================

// Request a feed dispense. Same guards the Serial 'f' command and the former
// cloud feed_now branch used: reject while dispensing or while fault-latched.
static bool requestFeed(char* reason, size_t reasonLen) {
  if (feedState == FEED_TIMEOUT_FAULT) {
    snprintf(reason, reasonLen, "feed fault latched - reset required");
    return false;
  }
  if (feedState == FEED_DISPENSING) {
    snprintf(reason, reasonLen, "already dispensing");
    return false;
  }
  feedRequested = true;
  snprintf(reason, reasonLen, "accepted");
  return true;
}

// Request a manual water refill. Same guard style as requestFeed(): reject
// while E-stopped, locked out (P25 empty), faulted, already refilling, or
// while the tray (P19) already reports water available; otherwise arm the
// bounded 5 s refill cycle inside WATER_REFILLING — the P19 full shutoff,
// P25 dry-run interlock, and 30 s timeout ceiling all stay armed.
static bool requestWaterRefill(char* reason, size_t reasonLen) {
  if (estopLatched) {
    snprintf(reason, reasonLen, "rejected: emergency stop active");
    return false;
  }
  if (waterState == WATER_TANK_EMPTY_LOCKOUT || reservoirIsEmpty()) {
    snprintf(reason, reasonLen, "rejected: reservoir empty lockout");
    return false;
  }
  if (waterState == WATER_PUMP_TIMEOUT_FAULT) {
    snprintf(reason, reasonLen, "rejected: pump timeout fault active");
    return false;
  }
  if (waterState == WATER_REFILLING || waterState == WATER_AUTO_REFILLING) {
    snprintf(reason, reasonLen, "rejected: water refill already in progress");
    return false;
  }
  if (!trayIsLow()) {
    snprintf(reason, reasonLen, "rejected: water tray already has water");
    return false;
  }
  pumpStartMs = millis();
  waterState  = WATER_REFILLING;
  setPump(true);
  logf(LOG_INFO, "WATER", ">> manual refill started (pump P%d ON, %.1f s bound)",
       PIN_PUMP, (double)PUMP_REFILL_DURATION_MS / 1000.0);
  snprintf(reason, reasonLen, "accepted");
  return true;
}

// Execute a command type. Returns true when the command was accepted into the
// firmware state machine (this is what Supabase "done" means — NOT physical
// completion of e.g. the auger run). reason is always populated.
static bool executeCommandType(const char* type, char* reason, size_t reasonLen) {
  if (strcmp(type, "feed_now") == 0) {
    const bool ok = requestFeed(reason, reasonLen);
    if (ok) noteFeedTrigger("command");
    return ok;
  } else if (strcmp(type, "refill_water") == 0) {
    return requestWaterRefill(reason, reasonLen);
  } else if (strcmp(type, "emergency_stop") == 0) {
    emergencyStop();
    snprintf(reason, reasonLen, "executed by ESP32");
    return true;
  } else if (strcmp(type, "reset_faults") == 0) {
    resetFaults();
    snprintf(reason, reasonLen, "executed by ESP32");
    return true;
  } else if (strcmp(type, "tare_scale") == 0) {
    tareScale();   // may block ~0.5 s; bounded and identical to Serial 't'
    snprintf(reason, reasonLen, "executed by ESP32");
    return true;
  }
  snprintf(reason, reasonLen, "unsupported command type");
  return false;
}

// ============================================================================
// 11e) NVS COMMAND JOURNAL (persistent dedup + uncertain-outcome recovery)
// ============================================================================

// Persist the journal blob. Returns true only when NVS accepted the full
// write — callers must not claim durable journaling on false.
static bool storeCommandJournal() {
  if (!journalLoaded) return false;
  size_t written = journalPrefs.putBytes("journal", commandJournal, sizeof(commandJournal));
  if (written != sizeof(commandJournal)) {
    logf(LOG_ERROR, "JOURNAL", "NVS write FAILED (%u/%u bytes)",
         (unsigned)written, (unsigned)sizeof(commandJournal));
    return false;
  }
  return true;
}

static void loadCommandJournal() {
  memset(commandJournal, 0, sizeof(commandJournal));
  journalLoaded = false;

  // Default-NVS startup guard: when boot-time nvs_flash_init() failed, the
  // journal namespace cannot be trusted — do NOT read or write it. Leaving
  // journalLoaded=false makes storeCommandJournal() fail closed: ordinary
  // journaled commands are rejected, while estop still runs and reports an
  // honest "not durably recorded" outcome.
  NvsGuardStatus nvsGuard;
  nvsGuardGetStatus(&nvsGuard);
  if (nvsGuard.initFailed) {
    logf(LOG_ERROR, "JOURNAL", "FAULT: default NVS init failed (err=0x%04x, count=%lu) - journal DISABLED",
         (unsigned)nvsGuard.initError, (unsigned long)nvsGuard.initErrorCount);
    return;
  }

  // begin() itself is fallible (NVS open/commit path): a false return is a
  // storage error, NOT an empty journal — keep the two distinguishable.
  if (!journalPrefs.begin("coopcmd", false)) {
    logf(LOG_ERROR, "JOURNAL", "FAULT: Preferences.begin(coopcmd) failed - journal DISABLED");
    return;
  }

  size_t bytes = journalPrefs.getBytesLength("journal");
  if (bytes == sizeof(commandJournal)) {
    journalPrefs.getBytes("journal", commandJournal, sizeof(commandJournal));
    logf(LOG_INFO, "JOURNAL", ">> loaded command journal");
  } else if (bytes > 0) {
    // Partial/corrupt blob: discard rather than trust half-written state.
    logf(LOG_WARN, "JOURNAL", "corrupt journal blob (%u bytes) - starting empty",
         (unsigned)bytes);
  } else {
    // bytes == 0 after a SUCCESSFUL begin(): the key is genuinely absent
    // (first boot or erased namespace) — distinct from any storage error.
    logf(LOG_INFO, "JOURNAL", "no stored journal - starting empty (healthy NVS)");
  }
  // inFlight is RAM-only reconciliation state — always clear on boot so a
  // mid-sync crash cannot wedge entries in the emitted-but-unacked state.
  for (uint8_t i = 0; i < JOURNAL_MAX_ENTRIES; i++) {
    commandJournal[i].inFlight = 0;
  }
  // Crash recovery: EXECUTING means actuation may or may not have happened —
  // convert to OUTCOME_UNCERTAIN so the stored failure is replayed on
  // redelivery/sync and the physical operation is NEVER re-executed.
  // RESULT_PENDING_ACK entries keep their known result and are reconciled by
  // the journal_sync mechanism after reconnect.
  bool fixed = false;
  for (uint8_t i = 0; i < JOURNAL_MAX_ENTRIES; i++) {
    if (commandJournal[i].id[0] == '\0') continue;
    if (commandJournal[i].state == JOURNAL_EXECUTING) {
      commandJournal[i].state = JOURNAL_OUTCOME_UNCERTAIN;
      commandJournal[i].executed = 0;
      strncpy(commandJournal[i].reason, "interrupted by reboot - outcome uncertain", sizeof(commandJournal[i].reason) - 1);
      fixed = true;
    }
  }
  if (fixed) storeCommandJournal();
  journalLoaded = true;
}

static int journalFind(const char* id) {
  if (!id || id[0] == '\0') return -1;
  for (uint8_t i = 0; i < JOURNAL_MAX_ENTRIES; i++) {
    if (commandJournal[i].id[0] != '\0' &&
        strncmp(commandJournal[i].id, id, sizeof(commandJournal[i].id)) == 0) {
      return (int)i;
    }
  }
  return -1;
}

// Slot range a command type may allocate from. Ordinary commands are confined
// to [0, JOURNAL_ORDINARY_SLOTS); emergency_stop may use the whole array so
// the reserved tail is only reachable by estop.
static uint8_t journalSlotLimit(bool forEstop) {
  return forEstop ? JOURNAL_MAX_ENTRIES : JOURNAL_ORDINARY_SLOTS;
}

// Find a free slot: prefer a never-used (empty) slot, else reuse an
// ACKNOWLEDGED entry within the allowed range. EXECUTING /
// RESULT_PENDING_ACK / OUTCOME_UNCERTAIN entries are NEVER evicted — their
// Supabase rows may still be pending.
static int journalAlloc(bool forEstop) {
  const uint8_t limit = journalSlotLimit(forEstop);
  for (uint8_t i = 0; i < limit; i++) {
    if (commandJournal[i].id[0] == '\0') return (int)i;
  }
  for (uint8_t i = 0; i < limit; i++) {
    if (commandJournal[i].state == JOURNAL_ACKNOWLEDGED) {
      memset(&commandJournal[i], 0, sizeof(commandJournal[i]));
      return (int)i;
    }
  }
  return -1;   // allowed region full of unacknowledged entries
}

// Cloud -> loop ack handler (journal owner = loopTask only). A confirmed
// Supabase update transitions the entry to ACKNOWLEDGED (evictable). An
// unconfirmed PATCH clears inFlight so the entry is re-emitted by the next
// journal_sync — it stays RESULT_PENDING_ACK / OUTCOME_UNCERTAIN.
static void journalMarkAcked(const char* id, bool patchOk) {
  if (!id || id[0] == '\0') return;
  int idx = journalFind(id);
  if (idx < 0) return;
  JournalEntry& e = commandJournal[idx];
  e.inFlight = 0;
  if (patchOk &&
      (e.state == JOURNAL_RESULT_PENDING_ACK || e.state == JOURNAL_OUTCOME_UNCERTAIN)) {
    e.state = JOURNAL_ACKNOWLEDGED;
    if (!storeCommandJournal()) {
      logf(LOG_WARN, "JOURNAL", "ack persist failed for %s (RAM state kept)", id);
    } else {
      logf(LOG_DEBUG, "JOURNAL", "command %s acknowledged by Supabase", id);
    }
  }
}

static int localCommandFind(const char* id) {
  if (!id || id[0] == '\0') return -1;
  for (uint8_t i = 0; i < LOCAL_CMD_CACHE_SIZE; i++) {
    if (localCmdCache[i].id[0] != '\0' &&
        strcmp(localCmdCache[i].id, id) == 0) {
      return i;
    }
  }
  return -1;
}

static LocalCommandRecord& localCommandSlot(const char* id) {
  int found = localCommandFind(id);
  if (found >= 0) return localCmdCache[found];
  LocalCommandRecord& slot = localCmdCache[localCmdCacheNext];
  localCmdCacheNext = (localCmdCacheNext + 1) % LOCAL_CMD_CACHE_SIZE;
  memset(&slot, 0, sizeof(slot));
  strncpy(slot.id, id, sizeof(slot.id) - 1);
  return slot;
}

static void sendLocalJson(int status, const char* state, const char* id,
                          const char* type, bool executed, const char* reason,
                          bool duplicate) {
  JsonDocument doc;
  doc["api_version"] = "v1";
  if (state && strcmp(state, "queued") == 0) {
    doc["state"] = "accepted";
    doc["executed"] = false;
    doc["reason"] = "queued";
  } else {
    doc["state"] = state ? state : "uncertain";
    doc["executed"] = executed;
    doc["reason"] = reason ? reason : "";
  }
  doc["id"] = id ? id : "";
  doc["type"] = type ? type : "";
  if (duplicate) doc["duplicate"] = true;
  String out;
  serializeJson(doc, out);
  httpServer.send(status, "application/json", out);
}

// ============================================================================
// 11f) COMMAND DISPATCHER (loopTask only) + RESULT REPORTING
// ============================================================================

// Emit one bounded batch of unacknowledged journal results for cloud
// reconciliation, then a sentinel status message carrying the count of
// entries STILL unacknowledged (including in-flight ones). Entries already
// emitted-but-unacked (inFlight) are skipped so the same result is never
// submitted twice concurrently; failed acks clear inFlight for the next
// journal_sync cycle.
static void emitJournalSyncBatch() {
  uint8_t emitted = 0;
  uint8_t remaining = 0;
  for (uint8_t i = 0; i < JOURNAL_MAX_ENTRIES; i++) {
    JournalEntry& e = commandJournal[i];
    if (e.id[0] == '\0') continue;
    const bool unacked = (e.state == JOURNAL_RESULT_PENDING_ACK ||
                          e.state == JOURNAL_OUTCOME_UNCERTAIN);
    if (!unacked) continue;
    remaining++;
    if (!e.inFlight && emitted < RESULT_QUEUE_LENGTH &&
        sendCommandResult(e.id, e.executed != 0, e.reason)) {
      e.inFlight = 1;
      emitted++;
    }
  }

  // Sentinel: tells the cloud task how many entries remain unacknowledged
  // after this batch. remaining==0 => reconciliation cycle complete.
  CommandResult s;
  memset(&s, 0, sizeof(s));
  strncpy(s.id, JOURNAL_SYNC_STATUS_ID, sizeof(s.id) - 1);
  s.executed = false;
  snprintf(s.reason, sizeof(s.reason), "%u", (unsigned)remaining);
  xQueueSend(resultQueue, &s, 0);

  if (emitted > 0 || remaining > 0) {
    logf(LOG_DEBUG, "JOURNAL", "sync batch: emitted %u, %u unacked",
         emitted, remaining);
  }
}

// Returns true when the result was actually queued — callers marking
// inFlight must only do so on true.
static bool sendCommandResult(const char* id, bool executed, const char* reason) {
  if (!resultQueue || !id || id[0] == '\0') return false;
  CommandResult r;
  memset(&r, 0, sizeof(r));
  strncpy(r.id, id, sizeof(r.id) - 1);
  r.executed = executed;
  strncpy(r.reason, reason ? reason : "", sizeof(r.reason) - 1);
  // Drop on full: the journal still holds the result and will replay it when
  // the cloud task redelivers the still-pending command.
  return xQueueSend(resultQueue, &r, 0) == pdPASS;
}

// Handle one queued command end-to-end: dedup check -> journal EXECUTING ->
// execute -> journal RESULT_PENDING_ACK -> report. At-most-once for actuating
// commands; the entry only becomes evictable after Supabase acknowledges.
static void handleQueuedCommand(const CommandMsg& msg) {
  if (msg.origin == CMD_ORIGIN_LOCAL) {
    if (localCommandFind(msg.id) >= 0) {
      logf(LOG_DEBUG, "CMD", "duplicate local id=%s -> cached outcome", msg.id);
      return;
    }
    LocalCommandRecord& record = localCommandSlot(msg.id);
    logf(LOG_INFO, "CMD", ">> cmd %s id=%s origin=LOCAL received", msg.type, msg.id);
    strncpy(record.type, msg.type, sizeof(record.type) - 1);
    record.state[0] = '\0';
    record.executed = false;
    record.reason[0] = '\0';
    record.updatedMs = millis();
    strncpy(record.state, "accepted", sizeof(record.state) - 1);

    char reason[64];
    bool executed = executeCommandType(msg.type, reason, sizeof(reason));
    strncpy(record.state, executed ? "executed" : "rejected", sizeof(record.state) - 1);
    record.executed = executed;
    strncpy(record.reason, reason, sizeof(record.reason) - 1);
    record.updatedMs = millis();
    logf(executed ? LOG_INFO : LOG_WARN, "CMD",
         ">> local %s id=%s -> %s (%s)", msg.type, msg.id,
         record.state, record.reason);
    return;
  }

  // Control message (not a hardware command, never journaled): emit one
  // bounded batch of unacknowledged journal results + status sentinel.
  if (strcmp(msg.type, "journal_sync") == 0) {
    emitJournalSyncBatch();
    return;
  }

  const bool hasId = (msg.id[0] != '\0');
  const bool isEstop = (strcmp(msg.type, "emergency_stop") == 0);
  logf(LOG_INFO, "CMD", ">> cmd %s id=%s origin=%s received",
       msg.type, hasId ? msg.id : "-", commandOriginName(msg.origin));

  // Duplicate delivery (PATCH failed earlier, poll overlap, path switch):
  // replay the stored result WITHOUT repeating the physical operation.
  if (hasId) {
    int found = journalFind(msg.id);
    if (found >= 0) {
      const JournalEntry& e = commandJournal[found];
      sendCommandResult(e.id, e.executed != 0, e.reason);
      logf(LOG_INFO, "CMD", ">> duplicate %s id=%s -> replayed stored result (%s)",
           msg.type, msg.id, e.executed ? "done" : "failed");
      return;
    }
  }

  char reason[64];
  bool executed = false;

  if (hasId) {
    int slot = journalAlloc(isEstop);
    if (slot < 0) {
      if (isEstop) {
        // SAFETY EXCEPTION: journal storage exhausted — physical stop still
        // happens, and the outcome is reported honestly as unjournaled.
        emergencyStop();
        sendCommandResult(msg.id, true,
          "executed; journal storage exhausted - outcome not durably recorded");
        logf(LOG_ERROR, "CMD", ">> ESTOP %s executed unjournaled (journal full)", msg.id);
        return;
      }
      sendCommandResult(msg.id, false, "command journal full of unacknowledged entries");
      logf(LOG_WARN, "CMD", "journal full - rejected %s id=%s", msg.type, msg.id);
      return;
    }
    JournalEntry& e = commandJournal[slot];
    strncpy(e.id, msg.id, sizeof(e.id) - 1);
    e.state = JOURNAL_EXECUTING;
    e.executed = 0;
    e.inFlight = 0;
    e.reason[0] = '\0';

    // EXECUTING must be durable BEFORE any hardware action. If NVS fails:
    // ordinary commands are refused (at-most-once cannot be guaranteed);
    // estop still executes with an honest unjournaled result.
    if (!storeCommandJournal()) {
      if (isEstop) {
        emergencyStop();
        e.state = JOURNAL_RESULT_PENDING_ACK;
        e.executed = 1;
        // Report honestly: distinguish "journal never loaded" (NVS guard /
        // begin failure) from a mid-session write failure. Neither claims
        // durable persistence.
        strncpy(e.reason,
                journalLoaded
                    ? "executed; journal persistence failure - not durably recorded"
                    : "executed; journal unavailable (NVS fault) - not durably recorded",
                sizeof(e.reason) - 1);
        sendCommandResult(e.id, true, e.reason);
        logf(LOG_ERROR, "CMD", ">> ESTOP %s executed; %s", msg.id,
             journalLoaded ? "NVS persistence failed" : "journal unavailable (NVS fault)");
        return;
      }
      memset(&e, 0, sizeof(e));   // drop the unpersisted record entirely
      sendCommandResult(msg.id, false, "journal persistence failure");
      logf(LOG_ERROR, "CMD", "NVS failure - rejected %s id=%s", msg.type, msg.id);
      return;
    }

    executed = executeCommandType(msg.type, reason, sizeof(reason));

    e.state = JOURNAL_RESULT_PENDING_ACK;
    e.executed = executed ? 1 : 0;
    strncpy(e.reason, reason, sizeof(e.reason) - 1);
    if (!storeCommandJournal()) {
      logf(LOG_WARN, "JOURNAL", "result persist failed for %s (RAM state kept)", msg.id);
    }
    sendCommandResult(e.id, executed, e.reason);
    logf(executed ? LOG_INFO : LOG_WARN, "CMD", ">> %s id=%s -> %s (%s)",
         msg.type, msg.id, executed ? "done" : "failed", reason);
  } else {
    // Sources without a durable ID execute without journaling. Actuating
    // commands should always carry an ID (Phase 2 local HTTP will supply one).
    // When the journal could not be loaded (NVS guard / begin failure) the
    // dedup store cannot be trusted: refuse ordinary unjournaled commands
    // rather than actuating without any record. emergency_stop is exempt —
    // safety always wins, and its outcome is still reported/logged.
    if (!journalLoaded && !isEstop) {
      logf(LOG_WARN, "CMD", "journal unavailable - rejected unjournaled %s", msg.type);
      return;
    }
    executed = executeCommandType(msg.type, reason, sizeof(reason));
    logf(executed ? LOG_INFO : LOG_WARN, "CMD", ">> unjournaled %s -> %s (%s)",
         msg.type, executed ? "done" : "failed", reason);
  }
}

// Drain queues every loop() pass, in priority order:
//   1. estopQueue       - emergency stops jump ahead of ordinary commands
//   2. estop overflow   - estop that arrived while estopQueue was full (ID kept)
//   3. ackQueue         - cloud PATCH acknowledgments -> journal state updates
//   4. commandQueue     - ordinary journaled commands
// Every estop still passes through handleQueuedCommand() — journaled and
// result-tracked; there is no unjournaled estop path.
static void processCommandQueue() {
  CommandMsg msg;
  if (estopQueue) {
    while (xQueueReceive(estopQueue, &msg, 0) == pdPASS) {
      handleQueuedCommand(msg);
    }
  }
  if (estopOverflowPending) {
    portENTER_CRITICAL(&estopOverflowMux);
    estopOverflowPending = false;
    strncpy(msg.id, estopOverflowId, sizeof(msg.id) - 1);
    msg.id[sizeof(msg.id) - 1] = '\0';
    portEXIT_CRITICAL(&estopOverflowMux);
    memset(msg.type, 0, sizeof(msg.type));
    strncpy(msg.type, "emergency_stop", sizeof(msg.type) - 1);
    msg.origin = estopOverflowOrigin;
    handleQueuedCommand(msg);
  }
  if (ackQueue) {
    AckMsg ack;
    while (xQueueReceive(ackQueue, &ack, 0) == pdPASS) {
      journalMarkAcked(ack.id, ack.patchOk);
    }
  }
  if (commandQueue) {
    while (xQueueReceive(commandQueue, &msg, 0) == pdPASS) {
      handleQueuedCommand(msg);
    }
  }
}

// ============================================================================
// 11g) SUPABASE REST (runs on cloud task — never touches hardware state)
// ============================================================================

// Submit a command to the main-loop dispatcher. emergency_stop goes to the
// dedicated estopQueue (drained before the normal queue, still journaled and
// result-tracked). If estopQueue is full the command ID moves to a single
// overflow slot — still journaled via handleQueuedCommand — so the physical
// stop is never silently lost and never bypasses tracking. Returns true when
// a CommandResult will be produced (estop always does).
static bool submitCommandToLoop(const char* id, const char* type, uint8_t origin) {
  CommandMsg m;
  memset(&m, 0, sizeof(m));
  strncpy(m.id, id ? id : "", sizeof(m.id) - 1);
  strncpy(m.type, type ? type : "", sizeof(m.type) - 1);
  m.origin = origin;

  const bool isEstop = (strcmp(type, "emergency_stop") == 0);

  if (isEstop) {
    if (estopQueue && xQueueSend(estopQueue, &m, 0) == pdPASS) {
      return true;
    }
    // estopQueue full: preserve the ID in the overflow slot (critical section
    // so the flag/id pair is atomic vs. the loopTask consumer).
    portENTER_CRITICAL(&estopOverflowMux);
    strncpy(estopOverflowId, m.id, sizeof(estopOverflowId) - 1);
    estopOverflowId[sizeof(estopOverflowId) - 1] = '\0';
    estopOverflowOrigin = origin;
    estopOverflowPending = true;
    portEXIT_CRITICAL(&estopOverflowMux);
    logf(LOG_WARN, "NET", "estopQueue full - estop %s parked in overflow slot", id);
    return true;   // handleQueuedCommand will still produce a result
  }

  if (commandQueue && xQueueSend(commandQueue, &m, 0) == pdPASS) {
    return true;
  }

  logf(LOG_WARN, "NET", "command queue overflow - dropped %s id=%s", type, id);
  return false;
}

// Wait for the dispatcher to report this command's result. Non-matching
// (stale) results are discarded — their commands remain 'pending' in Supabase
// and will be redelivered, where the journal replays the stored outcome.
static bool awaitCommandResult(const char* id, CommandResult* out) {
  const uint32_t start = millis();
  for (;;) {
    CommandResult r;
    if (xQueueReceive(resultQueue, &r, pdMS_TO_TICKS(50)) == pdPASS) {
      if (strcmp(r.id, id) == 0) {
        *out = r;
        return true;
      }
      // stale result for a different command — drop it
    }
    if ((uint32_t)(millis() - start) >= COMMAND_RESULT_TIMEOUT_MS) {
      return false;
    }
  }
}

// GET the current status of one command row. Returns true and fills statusOut
// when the row exists; false on network error, malformed response, or missing
// row (statusOut is then empty).
static bool queryCommandStatus(const char* cmdId, char* statusOut, size_t statusLen) {
  statusOut[0] = '\0';
  String url = String("https://") + SUPABASE_REST_HOST +
               "/rest/v1/commands?select=status&id=eq." + String(cmdId);

  WiFiClientSecure client;
  client.setInsecure();
  HTTPClient http;
  http.setTimeout(5000);
  http.begin(client, url);
  http.addHeader("apikey", SUPABASE_ANON_KEY);
  http.addHeader("Content-Type", "application/json");

  int httpCode = http.GET();
  if (httpCode == 200) {
    String payload = http.getString();
    JsonDocument doc;
    if (!deserializeJson(doc, payload)) {
      JsonArray rows = doc.as<JsonArray>();
      if (rows.size() > 0) {
        const char* st = rows[0]["status"] | "";
        strncpy(statusOut, st, statusLen - 1);
        statusOut[statusLen - 1] = '\0';
        http.end();
        client.stop();
        return true;
      }
    }
  }
  http.end();
  client.stop();
  return false;
}

// PATCH a command row's status/reason with Prefer: return=representation and
// VERIFY the database actually recorded it: the returned row's id must match
// and its status must equal the intended terminal status. On any uncertainty
// (non-2xx, empty body, malformed JSON, mismatched fields, lost response) an
// authoritative GET re-checks the row — a PATCH that succeeded server-side
// but lost its response still confirms. Returns true ONLY when the row's
// persisted status is verified to be `status`.
static bool patchCommandStatus(const char* cmdId, const char* status, const char* reason) {
  String patchUrl = String("https://") + SUPABASE_REST_HOST +
                    "/rest/v1/commands?id=eq." + String(cmdId);

  WiFiClientSecure patchClient;
  patchClient.setInsecure();

  HTTPClient patchHttp;
  patchHttp.setTimeout(5000);
  patchHttp.begin(patchClient, patchUrl);

  patchHttp.addHeader("apikey", SUPABASE_ANON_KEY);
  patchHttp.addHeader("Content-Type", "application/json");
  patchHttp.addHeader("Prefer", "return=representation");

  JsonDocument patchDoc;
  patchDoc["status"] = status;
  patchDoc["reason"] = reason;

  String patchBody;
  serializeJson(patchDoc, patchBody);

  int patchCode = patchHttp.PATCH(patchBody);
  bool confirmed = false;

  if (patchCode >= 200 && patchCode < 300) {
    // Verify the returned representation: exactly our row, with our status.
    String body = patchHttp.getString();
    JsonDocument resp;
    if (!deserializeJson(resp, body)) {
      JsonArray rows = resp.as<JsonArray>();
      if (rows.size() > 0) {
        const char* rid = rows[0]["id"] | "";
        const char* rst = rows[0]["status"] | "";
        confirmed = (strcmp(rid, cmdId) == 0 && strcmp(rst, status) == 0);
      }
    }
    // Empty/malformed representation -> fall through to authoritative GET.
  }

  if (!confirmed) {
    // Authoritative re-check: covers lost responses, empty representations,
    // and rows that were already terminal before this PATCH.
    char curStatus[24];
    if (queryCommandStatus(cmdId, curStatus, sizeof(curStatus)) &&
        strcmp(curStatus, status) == 0) {
      confirmed = true;
    }
  }

  logf(LOG_DEBUG, "CLOUD", "command %s -> %s (PATCH HTTP %d, verified=%s)",
       cmdId, status, patchCode, confirmed ? "yes" : "NO");

  patchHttp.end();
  patchClient.stop();
  return confirmed;
}

// Tell the journal owner (loopTask) whether the Supabase PATCH succeeded.
static void sendJournalAck(const char* id, bool patchOk) {
  if (!ackQueue || !id || id[0] == '\0') return;
  AckMsg a;
  memset(&a, 0, sizeof(a));
  strncpy(a.id, id, sizeof(a.id) - 1);
  a.patchOk = patchOk;
  xQueueSend(ackQueue, &a, 0);   // drop on full: entry stays unacknowledged,
                                 // retried via redelivery/journal_sync
}

// GET pending commands, dispatch each to loopTask, await result, PATCH status.
// Runs entirely on the cloud task; actuators are never touched here.
static void supabasePollCommands() {
  if (!wifiConnected || !SUPABASE_REST_HOST || !commandQueue) return;

  String url = String("https://") + SUPABASE_REST_HOST +
               "/rest/v1/commands?select=*&device_id=eq." + DEVICE_ID +
               "&status=eq.pending&order=created_at.asc";

  WiFiClientSecure client;
  client.setInsecure();

  HTTPClient http;
  http.setTimeout(5000);
  http.begin(client, url);

  http.addHeader("apikey", SUPABASE_ANON_KEY);
  http.addHeader("Content-Type", "application/json");

  int httpCode = http.GET();

  // Change-detected status (first result / transition / 60 s reminder).
  reportNetResult("GET commands", httpCode, httpCode == 200, netGetState);

  if (httpCode != 200) {
    http.end();
    client.stop();
    return;
  }

  String payload = http.getString();
  http.end();
  client.stop();

  JsonDocument doc;
  DeserializationError err = deserializeJson(doc, payload);
  if (err) {
    logf(LOG_WARN, "CLOUD", "failed to parse commands JSON: %s", err.c_str());
    return;
  }

  JsonArray commands = doc.as<JsonArray>();
  for (JsonObject cmd : commands) {
    const char* cmdType = cmd["type"] | "";
    const char* cmdId   = cmd["id"] | "";

    logf(LOG_DEBUG, "CLOUD", "remote command: type=%s id=%s", cmdType, cmdId);

    if (!submitCommandToLoop(cmdId, cmdType)) {
      // Queue overflow: report failure immediately. For estop the physical
      // stop still ran via the last-resort bypass; the row says "failed"
      // because the journaled result path was unavailable — logged above.
      patchCommandStatus(cmdId, "failed", "controller queue overflow");
      continue;
    }

    CommandResult result;
    if (awaitCommandResult(cmdId, &result)) {
      bool patchOk = patchCommandStatus(cmdId,
                                        result.executed ? "done" : "failed",
                                        result.executed ? "executed by ESP32" : result.reason);
      sendJournalAck(cmdId, patchOk);
    } else {
      // FIX 3: do NOT mark failed on controller timeout. The journal holds the
      // true outcome; leaving the row 'pending' means the next poll redelivers
      // it and the journal replays the stored result — no blind re-execution,
      // no false terminal failure.
      logf(LOG_WARN, "CLOUD", "command %s: no controller response - left pending", cmdId);
    }
  }
}

// Report one stored command result to Supabase during reconciliation.
// Pre-checks the row's current status (already-terminal rows are verified by
// query, not blindly re-PATCHed); otherwise PATCHes with representation
// validation. Sends the journal ack either way. Returns true when the row's
// terminal status is verified in the database.
static bool reportStoredResult(const CommandResult& r) {
  const char* intended = r.executed ? "done" : "failed";
  const char* reason   = r.executed ? "executed by ESP32" : r.reason;

  // Already-terminal reconciliation: verify current status by command ID.
  char curStatus[24];
  if (queryCommandStatus(r.id, curStatus, sizeof(curStatus)) && curStatus[0] != '\0') {
    if (strcmp(curStatus, intended) == 0) {
      sendJournalAck(r.id, true);   // already terminal & matches — verified
      return true;
    }
    if (strcmp(curStatus, "pending") != 0) {
      // Terminal but different (e.g. manually set): journal is authoritative
      // for what the device did — fall through to correcting PATCH.
      logf(LOG_WARN, "CLOUD", "command %s status mismatch (db=%s want=%s) - correcting",
           r.id, curStatus, intended);
    }
  }
  // curStatus empty => GET failed or row missing; still attempt the PATCH —
  // patchCommandStatus's own verification decides.

  bool ok = patchCommandStatus(r.id, intended, reason);
  sendJournalAck(r.id, ok);
  return ok;
}

// Bounded reconciliation: repeatedly request journal_sync batches until the
// loop reports zero remaining unacknowledged entries, a batch request goes
// unanswered, or the iteration cap is hit. Returns true only when a complete
// cycle finished with every applicable entry verified+acknowledged.
static bool flushJournalSyncResults() {
  if (!commandQueue) return false;

  // Phase 1: drain stale results already sitting in resultQueue (late
  // arrivals from normal commands) — they are legitimate pending reports.
  CommandResult r;
  while (xQueueReceive(resultQueue, &r, 0) == pdPASS) {
    if (strcmp(r.id, JOURNAL_SYNC_STATUS_ID) != 0) {
      reportStoredResult(r);
    }
  }

  // Phase 2: batched journal_sync until the sentinel reports remaining==0.
  submitCommandToLoop("", "journal_sync");
  const uint8_t MAX_BATCHES = 20;   // bounds work per call; retry next tick
  bool complete = false;

  for (uint8_t batch = 0; batch < MAX_BATCHES; batch++) {
    int remaining = -1;
    bool gotAny = false;
    // Idle deadline: bounds waiting for the NEXT queued item only. PATCH/GET
    // latency while processing a result must not truncate the batch read —
    // loopTask emits the whole batch (results + sentinel) in one pass.
    uint32_t idleDeadline = millis() + 4000;

    // Drain this batch: results first, sentinel last (FIFO order).
    for (;;) {
      if (xQueueReceive(resultQueue, &r, pdMS_TO_TICKS(100)) != pdPASS) {
        if ((int32_t)(millis() - idleDeadline) >= 0) break;   // idle too long
        continue;
      }
      idleDeadline = millis() + 4000;   // reset on every received item
      gotAny = true;
      if (strcmp(r.id, JOURNAL_SYNC_STATUS_ID) == 0) {
        remaining = atoi(r.reason);
        break;   // sentinel terminates this batch
      }
      // Abort the batch on the first unverified report: Supabase is likely
      // unreachable and each further attempt costs up to ~15 s of timeouts.
      // reportStoredResult already sent patchOk=false -> inFlight cleared,
      // entry stays unacked; leftover queued results are drained by the next
      // flush's Phase 1. Remaining batches retry on the next sync tick.
      if (!reportStoredResult(r)) break;
    }

    if (!gotAny || remaining < 0) {
      break;   // loopTask did not respond — retry on next sync tick
    }
    if (remaining == 0) {
      complete = true;
      break;
    }
    // More unacked entries remain: request the next batch.
    if (!submitCommandToLoop("", "journal_sync")) break;
  }

  if (complete) {
    logf(LOG_DEBUG, "JOURNAL", ">> journal_sync reconciliation cycle complete");
  }
  return complete;
}

// Combined sync tick on the cloud task: push latest telemetry snapshot, then
// poll+dispatch commands. Cadence unchanged (SUPABASE_SYNC_INTERVAL_MS).
// journal_sync runs on the first connected tick and every ~2.5 min thereafter
// to reconcile unacknowledged journal entries.
static void supabaseSyncTick() {
  static unsigned long lastSupabaseSyncMs = 0;
  static uint16_t syncCount = 0;
  const unsigned long now = millis();
  if ((now - lastSupabaseSyncMs) < SUPABASE_SYNC_INTERVAL_MS) return;
  lastSupabaseSyncMs = now;
  syncCount++;

  // Take the freshest replaceable snapshot produced by loopTask. If none has
  // arrived yet (early boot), skip telemetry this cycle — never fabricate one.
  SystemTelemetry snap;
  if (telemetryQueue &&
      xQueueReceive(telemetryQueue, &snap, pdMS_TO_TICKS(20)) == pdPASS) {
    supabasePushTelemetry(snap);
  }

  // Periodic journal reconciliation: first tick after connect, then every
  // 60 ticks (~150 s). Cheap when the journal is fully acknowledged.
  if (syncCount == 1 || (syncCount % 60) == 0) {
    flushJournalSyncResults();
  }

  supabasePollCommands();
}

// Push the device endpoint (local_api_token + last_local_ip/port) to the
// public.devices row via the sync_device_endpoint RPC. Called by the cloud
// task on boot and whenever deviceEndpointSyncPending is set (GOT_IP,
// pairing). Returns true when Supabase confirmed the write.
static bool supabaseSyncDeviceEndpoint() {
  if (!wifiConnected || !SUPABASE_REST_HOST) return false;

  String url = String("https://") + SUPABASE_REST_HOST +
               "/rest/v1/rpc/sync_device_endpoint";

  JsonDocument doc;
  doc["p_device_id"]        = DEVICE_ID;
  doc["p_local_api_token"]  = activeLocalToken;
  doc["p_last_local_ip"]    = WiFi.localIP().toString();
  doc["p_last_local_port"]  = (int)HTTP_SERVER_PORT;

  String body;
  serializeJson(doc, body);

  WiFiClientSecure client;
  client.setInsecure();

  HTTPClient http;
  http.setTimeout(5000);
  http.begin(client, url);
  http.addHeader("apikey", SUPABASE_ANON_KEY);
  http.addHeader("Content-Type", "application/json");

  const int httpCode = http.POST(body);
  const bool ok = (httpCode == 200);
  // Change-detected like the other cloud channels; success is quiet on repeat.
  reportNetResult("endpoint sync", httpCode, ok, netEndpointState);
  http.end();
  client.stop();
  return ok;
}

// Dedicated FreeRTOS task: all cloud I/O lives here so multi-second TLS/HTTP
// operations can never stall the hardware-control loop.
static void supabaseTask(void* /*param*/) {
  logf(LOG_INFO, "NET", "cloud sync task started");
  bool endpointSyncDone = false;
  for (;;) {
    if (WiFi.status() == WL_CONNECTED && SUPABASE_REST_HOST) {
      if (!endpointSyncDone || deviceEndpointSyncPending) {
        deviceEndpointSyncPending = false;
        endpointSyncDone = supabaseSyncDeviceEndpoint();
      }
      supabaseSyncTick();
    } else {
      endpointSyncDone = false;   // re-sync on next connect
    }
    vTaskDelay(pdMS_TO_TICKS(50));
  }
}

// ============================================================================
// 11h) LOCAL HTTP SERVER
// ============================================================================

// ============================================================================
// 11g3) LOCAL API TOKEN (NVS) & OFFLINE LAN PAIRING
// ============================================================================

// Generate a fresh 32-char lowercase hex token (16 random bytes) into
// activeLocalToken. Caller persists via persistLocalToken() when appropriate.
static void generateLocalTokenHex() {
  uint8_t rnd[16];
  esp_fill_random(rnd, sizeof(rnd));
  for (int i = 0; i < 16; i++) {
    snprintf(activeLocalToken + (i * 2), 3, "%02x", rnd[i]);
  }
  activeLocalToken[32] = '\0';
}

static void persistLocalToken() {
  authPrefs.begin("coopauth", false);
  authPrefs.putString("token", activeLocalToken);
  authPrefs.end();
}

// Boot-time token resolution:
//   1. NVS "coopauth"/"token" wins (survives reflash and re-pairing).
//   2. Otherwise seed from LOCAL_API_TOKEN when it is a real (non-placeholder)
//      compile-time token, so existing deployments keep working.
//   3. Otherwise generate a random 32-hex token — zero-touch provisioning.
static void initLocalAuthToken() {
  activeLocalToken[0] = '\0';
  authPrefs.begin("coopauth", true);
  String stored = authPrefs.getString("token", "");
  authPrefs.end();
  if (stored.length() > 0) {
    stored.toCharArray(activeLocalToken, sizeof(activeLocalToken));
    return;
  }

  if (LOCAL_API_TOKEN[0] != '\0' &&
      strcmp(LOCAL_API_TOKEN, "change-me-local-device-token") != 0) {
    strncpy(activeLocalToken, LOCAL_API_TOKEN, sizeof(activeLocalToken) - 1);
    activeLocalToken[sizeof(activeLocalToken) - 1] = '\0';
  } else {
    generateLocalTokenHex();
  }
  persistLocalToken();
}

// Open the 30 s offline LAN pairing window. Single entry point for every
// trigger (Serial 'p', physical button) so the window state, expiry, and
// logging stay consistent.
static void openPairingWindow(const char* source) {
  pairingActive = true;
  pairingExpiresMs = millis() + PAIRING_WINDOW_MS;
  logf(LOG_INFO, "AUTH", ">> pairing window open for 30 s (%s)", source);
}

// Non-blocking debounced poll of the physical pairing button (active LOW).
// Edge-triggered: one press opens the window once; the button must return
// HIGH before it can trigger again.
static void updatePairingButton(unsigned long now) {
  const uint8_t raw = (uint8_t)digitalRead(PIN_PAIR_BUTTON);
  const bool pressed = (raw == LOW);

  if (pressed != pairButtonLastRaw) {
    pairButtonLastRaw = raw;
    if (pressed) {
      pairButtonLatched = true;   // candidate press; confirm after debounce
    }
  }

  // Debounce: require the raw level to stay LOW for PAIR_BUTTON_DEBOUNCE_MS
  // before accepting the press. Implemented as a candidate timer.
  static unsigned long pressCandidateMs = 0;
  if (pairButtonLatched && pressed) {
    if (pressCandidateMs == 0) {
      pressCandidateMs = now;
    } else if ((unsigned long)(now - pressCandidateMs) >= PAIR_BUTTON_DEBOUNCE_MS) {
      openPairingWindow("button");
      pairButtonLatched = false;
      pressCandidateMs = 0;
    }
  } else if (!pressed) {
    pairButtonLatched = false;
    pressCandidateMs = 0;
  }
}

// POST /v1/pair — only reachable while the 30 s pairing window is open
// (opened by the Serial 'p' command or the physical pairing button). Deliberately
// NOT gated by isLocalRequestAuthorized: pairing exists to distribute the token.
// Every successful pairing rotates to a fresh random 32-hex token — caller-
// supplied tokens are ignored so each physical session gets a new secret.
static void handlePair() {
  if (!pairingActive) {
    httpServer.send(403, "application/json", "{\"error\":\"pairing_closed\"}");
    return;
  }

  generateLocalTokenHex();
  persistLocalToken();
  pairingActive = false;   // close the window immediately — no second phone can hijack the session
  deviceEndpointSyncPending = true;   // push the new token + IP to Supabase

  logf(LOG_INFO, "AUTH", ">> LAN pairing completed - new local API token issued");

  JsonDocument doc;
  doc["api_version"] = "v1";
  doc["paired"]      = true;
  doc["device_id"]   = DEVICE_ID;
  doc["token"]       = activeLocalToken;
  String out;
  serializeJson(doc, out);
  httpServer.send(200, "application/json", out);
}

static bool isLocalRequestAuthorized() {
  if (activeLocalToken[0] == '\0') {
    if (!localAuthWarningLogged) {
      localAuthWarningLogged = true;
      logf(LOG_WARN, "HTTP", "local API token is empty - local endpoints unauthenticated");
    }
    return true;
  }

  String token = httpServer.header("X-Device-Token");
  token.trim();
  const size_t expectedLen = strlen(activeLocalToken);
  if (token.length() != expectedLen) {
    httpServer.send(401, "application/json", "{\"error\":\"unauthorized\"}");
    return false;
  }
  uint8_t diff = 0;
  for (size_t i = 0; i < expectedLen; i++) {
    diff |= (uint8_t)(token[i] ^ activeLocalToken[i]);
  }
  if (diff != 0) {
    httpServer.send(401, "application/json", "{\"error\":\"unauthorized\"}");
    return false;
  }
  return true;
}

// ============================================================================
// 11g2) LAN AUTO-DISCOVERY (mDNS TXT + UDP broadcast probe/beacon)
// ============================================================================

// (Re)start mDNS advertising cleanly. Called from setup() and from loop()
// when the GOT_IP event fires so a DHCP IP change re-advertises instantly.
static void startMdnsAdvertising() {
  if (mdnsStarted) {
    MDNS.end();
    mdnsStarted = false;
  }
  if (MDNS.begin("coopcontrol")) {
    MDNS.addService("http", "tcp", HTTP_SERVER_PORT);
    MDNS.addServiceTxt("http", "tcp", "device_id", DEVICE_ID);
    mdnsStarted = true;
    const String ip = WiFi.localIP().toString();
    if (ip != lastMdnsIp) {   // log once, or again only when the address changes
      lastMdnsIp = ip;
      logf(LOG_INFO, "NET", ">> mDNS advertising http://coopcontrol.local (%s)", ip.c_str());
    }
  } else {
    logf(LOG_WARN, "NET", "mDNS advertise coopcontrol.local FAILED");
  }
}

// Build the JSON announce payload shared by broadcast beacons and unicast
// replies to discovery probes.
static void buildAnnouncePayload(char* buf, size_t len) {
  snprintf(buf, len,
           "{\"type\":\"coopcontrol_announce\",\"device_id\":\"%s\","
           "\"ip\":\"%s\",\"port\":%u,\"firmware\":\"%s\","
           "\"pairing_open\":%s}",
           DEVICE_ID, WiFi.localIP().toString().c_str(),
           (unsigned)HTTP_SERVER_PORT, FIRMWARE_VERSION,
           pairingActive ? "true" : "false");
}

static void broadcastDiscoveryAnnounce() {
  if (WiFi.status() != WL_CONNECTED || !discoveryUdpBound) return;
  char payload[256];
  buildAnnouncePayload(payload, sizeof(payload));
  discoveryUdp.beginPacket("255.255.255.255", UDP_DISCOVERY_PORT);
  discoveryUdp.write((const uint8_t*)payload, strlen(payload));
  discoveryUdp.endPacket();
}

static void replyDiscoveryAnnounce(IPAddress ip, uint16_t port) {
  char payload[256];
  buildAnnouncePayload(payload, sizeof(payload));
  discoveryUdp.beginPacket(ip, port);
  discoveryUdp.write((const uint8_t*)payload, strlen(payload));
  discoveryUdp.endPacket();
}

// Non-blocking UDP discovery service. Listens for "COOPCONTROL_DISCOVER"
// probes (or any JSON payload containing "discover") and replies directly to
// the requester; also emits the announce beacon every UDP_BEACON_INTERVAL_MS
// so apps that missed the probe still learn the current DHCP address.
static void handleUdpDiscovery(unsigned long now) {
  if (WiFi.status() != WL_CONNECTED) return;
  if (!discoveryUdpBound) {
    discoveryUdpBound = discoveryUdp.begin(UDP_DISCOVERY_PORT);
    if (!discoveryUdpBound) return;
  }

  int packetSize = discoveryUdp.parsePacket();
  if (packetSize > 0) {
    char buf[256];
    int n = packetSize < (int)sizeof(buf) - 1 ? packetSize : (int)sizeof(buf) - 1;
    discoveryUdp.read((uint8_t*)buf, n);
    buf[n] = '\0';
    IPAddress remoteIp = discoveryUdp.remoteIP();
    uint16_t remotePort = discoveryUdp.remotePort();

    if (strstr(buf, "COOPCONTROL_DISCOVER") != nullptr ||
        strstr(buf, "\"discover\"") != nullptr) {
      logf(LOG_DEBUG, "DISC", "probe from %s:%u",
           remoteIp.toString().c_str(), remotePort);
      replyDiscoveryAnnounce(remoteIp, remotePort);
    }
  }

  if (now - lastDiscoveryBeaconMs >= UDP_BEACON_INTERVAL_MS) {
    lastDiscoveryBeaconMs = now;
    broadcastDiscoveryAnnounce();
  }
}

static void handleHealth() {
  // Unauthenticated liveness endpoint: identity + uptime + coarse status only.
  // No telemetry detail, no credentials.
  JsonDocument doc;
  doc["api_version"]  = "v1";
  doc["device_id"]    = DEVICE_ID;
  doc["uptime_s"]     = (uint32_t)(millis() / 1000UL);
  doc["firmware"]     = FIRMWARE_VERSION;
  doc["auth_required"] = (activeLocalToken[0] != '\0');
  doc["pairing_open"]  = pairingActive;
  doc["wifi"]         = (WiFi.status() == WL_CONNECTED) ? "connected" : "disconnected";
  doc["rssi"]         = (WiFi.status() == WL_CONNECTED) ? WiFi.RSSI() : 0;
  time_t tnow = time(nullptr);
  doc["time_synced"]  = (tnow > 1700000000);

  String out;
  serializeJson(doc, out);
  httpServer.send(200, "application/json", out);
}

static void handleNotFound() {
  httpServer.send(404, "application/json", "{\"error\":\"not found\"}");
}

// Read-only telemetry snapshot for the Flutter app (local-first path).
// Runs on loopTask via httpServer.handleClient() — the same task that owns all
// hardware state, so reading the globals below is race-free. This handler
// performs NO GPIO writes, NO sensor acquisitions (no pulseIn, no HX711 reads),
// and NO blocking work: it serializes the most recent cached snapshot only.
static void handleTelemetry() {
  if (!isLocalRequestAuthorized()) return;

  const unsigned long now = millis();
  const bool wifiUp = (WiFi.status() == WL_CONNECTED);

  JsonDocument doc;
  doc["api_version"] = "v1";
  doc["device_id"]   = DEVICE_ID;
  doc["firmware"]    = FIRMWARE_VERSION;
  doc["uptime_ms"]   = now;
  doc["time_synced"] = (time(nullptr) > 1700000000);
  doc["schedule_count"]    = feedScheduleCount;
  doc["last_feed_trigger"] = lastFeedTriggerSource;

  JsonObject wifi = doc["wifi"].to<JsonObject>();
  wifi["connected"] = wifiUp;
  wifi["rssi"]      = wifiUp ? WiFi.RSSI() : 0;
  wifi["ip"]        = wifiUp ? WiFi.localIP().toString() : "";

  // --- HX711 feed bowl: freshness and validity are reported separately ---
  {
    JsonObject s = doc["scale"].to<JsonObject>();
    s["ready"]        = scale.is_ready();           // digitalRead only — no conversion consumed
    s["raw_counts"]   = lastScaleRaw;
    s["calibrated"]   = SCALE_CALIBRATED;
    s["fresh"]        = scaleOk;                    // valid sample <= 500 ms old
    const bool haveSample = (lastScaleReadMs != 0UL);
    const bool validSample = haveSample && (lastScaleRaw != -1L);  // -1 = all-ones decode, not a measurement
    s["valid"]        = validSample;
    s["sample_age_ms"]= haveSample ? (now - lastScaleReadMs) : -1;
    if (validSample) {
      s["weight_g"] = (double)bowlGrams;            // uncalibrated while SCALE_CALIBRATED == false
    } else {
      s["weight_g"] = nullptr;                      // never present an invalid sample as a weight
    }
  }

  // --- HC-SR04 feed hopper: last completed 3-ping cycle ---
  {
    JsonObject h = doc["hopper"].to<JsonObject>();
    const unsigned long cycleAge = now - lastHopperMs;
    if (hopperCm >= 0.0f)      h["distance_cm"] = (double)hopperCm;
    else                      h["distance_cm"] = nullptr;
    if (hopperPercent >= 0.0f) h["percent"]     = (double)hopperPercent;
    else                      h["percent"]     = nullptr;
    h["valid_pings"]   = (unsigned)hopperLastCycleValid;
    h["valid"]         = (hopperCm >= 0.0f);
    h["fresh"]         = (cycleAge <= (HOPPER_SAMPLE_INTERVAL_MS * 2UL));
    h["cycle_age_ms"]  = cycleAge;
  }

  // --- Main reservoir float switch (P25) — dry-run safety interlock ---
  {
    JsonObject r = doc["reservoir"].to<JsonObject>();
    r["pin"]        = PIN_FLOAT_RESERVOIR;
    r["raw"]        = (int)floatReservoir.lastRaw;          // 0 = LOW, 1 = HIGH
    r["debounced"]  = (int)floatReservoir.stableState;
    r["state"]      = reservoirIsEmpty() ? "RESERVOIR_EMPTY" : "WATER_AVAILABLE";
  }

  // --- Water tray float switch (P19) — automatic refill trigger ---
  {
    JsonObject tr = doc["tray"].to<JsonObject>();
    tr["pin"]        = PIN_FLOAT_TRAY;
    tr["raw"]        = (int)floatTray.lastRaw;              // 0 = LOW, 1 = HIGH
    tr["debounced"]  = (int)floatTray.stableState;
    tr["state"]      = trayIsLow() ? "TRAY_LOW" : "WATER_AVAILABLE";
  }
  // Flat aliases for cloud/device_state parity and simple clients.
  doc["tray_water_available"] = !trayIsLow();
  doc["tray_float_raw"]       = (int)floatTray.lastRaw;
  doc["tray_float_debounced"] = (int)floatTray.stableState;
  doc["water_mode"]           = waterModeName(waterState);

  // --- Actuators: commanded GPIO output state only (NOT mechanical proof) ---
  {
    JsonObject p = doc["pump"].to<JsonObject>();
    p["output"]        = digitalRead(PIN_PUMP) ? "ON" : "OFF";   // commanded latch
    p["firmware_state"] = waterStateName(waterState);
    p["mode"]          = waterModeName(waterState);
    p["lockout"]       = (waterState == WATER_TANK_EMPTY_LOCKOUT);
    p["fault"]         = (waterState == WATER_PUMP_TIMEOUT_FAULT);
  }
  {
    JsonObject a = doc["auger"].to<JsonObject>();
    a["output"]         = digitalRead(PIN_AUGER) ? "ON" : "OFF";  // commanded latch
    a["firmware_state"] = feedStateName(feedState);
    a["fault"]          = (feedState == FEED_TIMEOUT_FAULT);
  }

  // --- System safety ---
  {
    JsonObject sy = doc["safety"].to<JsonObject>();
    sy["estop"] = estopLatched;
    JsonArray faults = sy["faults"].to<JsonArray>();
    if (estopLatched)                             faults.add("E-STOP");
    if (waterState == WATER_PUMP_TIMEOUT_FAULT)   faults.add("PUMP_TIMEOUT_FAULT");
    if (waterState == WATER_TANK_EMPTY_LOCKOUT)   faults.add("RESERVOIR_LOCKOUT");
    if (feedState  == FEED_TIMEOUT_FAULT)         faults.add("FEED_TIMEOUT_FAULT");
    if (faults.size() == 0)                       faults.add("none");
  }

  String out;
  serializeJson(doc, out);
  httpServer.send(200, "application/json", out);
}

static bool isSupportedLocalCommand(const char* type) {
  return strcmp(type, "feed_now") == 0 ||
         strcmp(type, "refill_water") == 0 ||
         strcmp(type, "emergency_stop") == 0 ||
         strcmp(type, "reset_faults") == 0 ||
         strcmp(type, "tare_scale") == 0;
}

static void handlePostCommand() {
  if (!isLocalRequestAuthorized()) return;

  String body = httpServer.arg("plain");
  if (body.length() == 0 && httpServer.client().available() > 0) {
    while (httpServer.client().available()) {
      body += (char)httpServer.client().read();
      if (body.length() > 512) break;
    }
  }
  if (body.length() > 512) {
    logf(LOG_WARN, "HTTP", "POST /v1/commands payload too large: %u bytes",
         (unsigned)body.length());
    httpServer.send(413, "application/json", "{\"error\":\"payload_too_large\"}");
    return;
  }

  JsonDocument doc;
  DeserializationError error = deserializeJson(doc, body);
  if (error) {
    logf(LOG_WARN, "HTTP", "POST /v1/commands invalid JSON (%s), len=%u",
         error.c_str(), (unsigned)body.length());
    httpServer.send(400, "application/json", "{\"error\":\"invalid_json\"}");
    return;
  }
  const char* id = doc["id"] | "";
  const char* type = doc["type"] | "";
  if (strlen(id) == 0 || strlen(id) > 39) {
    httpServer.send(400, "application/json", "{\"error\":\"invalid_id\"}");
    return;
  }
  if (!isSupportedLocalCommand(type)) {
    httpServer.send(422, "application/json", "{\"error\":\"unsupported_command\"}");
    return;
  }

  int found = localCommandFind(id);
  if (found >= 0) {
    LocalCommandRecord& record = localCmdCache[found];
    sendLocalJson(200, record.state, record.id, record.type,
                  record.executed, record.reason, true);
    return;
  }

  if (!submitCommandToLoop(id, type, CMD_ORIGIN_LOCAL)) {
    httpServer.send(503, "application/json", "{\"error\":\"queue_full\"}");
    return;
  }
  processCommandQueue();

  found = localCommandFind(id);
  if (found >= 0) {
    LocalCommandRecord& record = localCmdCache[found];
    if (strcmp(record.state, "executed") == 0 || strcmp(record.state, "rejected") == 0) {
      sendLocalJson(200, record.state, record.id, record.type,
                    record.executed, record.reason, false);
      return;
    }
  }
  sendLocalJson(202, "queued", id, type, false, "queued", false);
}

static void handleGetCommand() {
  if (!isLocalRequestAuthorized()) return;

  const String id = httpServer.arg("id");
  if (id.length() == 0 || id.length() > 39) {
    httpServer.send(400, "application/json", "{\"error\":\"invalid_id\"}");
    return;
  }
  const int found = localCommandFind(id.c_str());
  if (found < 0) {
    httpServer.send(404, "application/json", "{\"error\":\"unknown_or_rebooted\",\"state\":\"uncertain\"}");
    return;
  }
  LocalCommandRecord& record = localCmdCache[found];
  sendLocalJson(200, record.state, record.id, record.type,
                record.executed, record.reason, false);
}

// ============================================================================
// 11i) ONBOARD FEEDING SCHEDULES (NVS "coopsched") + NTP-DRIVEN SCHEDULER
//     Schedules persist in NVS and fire on the ESP32's own NTP-synced clock
//     (UTC+8), so timed feedings run with the phone app disconnected.
// ============================================================================

struct FeedSchedule {
  char     id[SCHEDULE_ID_MAX_LEN + 1];      // max 36 chars + NUL
  char     label[SCHEDULE_LABEL_MAX_LEN + 1]; // max 32 chars + NUL
  uint8_t  hour;                             // 0-23 (Philippine local time)
  uint8_t  minute;                           // 0-59
  uint8_t  days_mask;                        // bit0=Sun .. bit6=Sat (127 = daily)
  float    portion_grams;                    // 10.0 - 1000.0
  bool     enabled;
};

static FeedSchedule  feedSchedules[MAX_FEED_SCHEDULES];
static bool          feedSchedulesLoaded = false;
static Preferences   schedulePrefs;

// One schedule fires at most once per wall-clock minute; the key is derived
// from the synced tm struct so it survives reboots and wraparounds.
static uint32_t      lastTriggeredMinuteKey = 0;
static unsigned long lastSchedTickMs        = 0;

static void noteFeedTrigger(const char* src) {
  strncpy(lastFeedTriggerSource, src, sizeof(lastFeedTriggerSource) - 1);
  lastFeedTriggerSource[sizeof(lastFeedTriggerSource) - 1] = '\0';
}

// True once NTP has produced a believable epoch (> 2023-11-14). Same
// threshold used by /health and /telemetry for their time_synced flag.
static bool timeIsSynced() {
  return time(nullptr) > 1700000000;
}

// Read the current Philippine-local wall clock. Returns false when the clock
// is not synced or getLocalTime() cannot produce a valid tm — callers must
// treat that as "scheduler idle", never as midnight.
static bool getLocalClock(int& hour, int& minute, int& second, int& wday,
                          uint32_t& minuteKey) {
  if (!timeIsSynced()) return false;
  struct tm ti;
  if (!getLocalTime(&ti)) return false;
  hour   = ti.tm_hour;
  minute = ti.tm_min;
  second = ti.tm_sec;
  wday   = ti.tm_wday;                    // 0 = Sunday .. 6 = Saturday
  // Unique per-minute key across years: (year*366 + yday) days * 1440 + tod.
  minuteKey = ((uint32_t)ti.tm_year * 366u + (uint32_t)ti.tm_yday) * 1440u
            + (uint32_t)ti.tm_hour * 60u + (uint32_t)ti.tm_min;
  return true;
}

static bool feedScheduleValid(const FeedSchedule& s) {
  if (s.id[0] == '\0') return false;
  if (s.hour > 23 || s.minute > 59) return false;
  if (s.days_mask == 0 || s.days_mask > 127) return false;
  if (!isfinite(s.portion_grams) ||
      s.portion_grams < SCHEDULE_MIN_PORTION_G ||
      s.portion_grams > SCHEDULE_MAX_PORTION_G) return false;
  return true;
}

// Persist the schedule list to NVS namespace "coopsched". Same fail-closed
// policy as the command journal: when the default-NVS guard tripped at boot,
// nothing is written. Returns true only when NVS accepted the full blob.
static bool storeFeedSchedules(const FeedSchedule* list, uint8_t count) {
  NvsGuardStatus nvsGuard;
  nvsGuardGetStatus(&nvsGuard);
  if (nvsGuard.initFailed) {
    logf(LOG_ERROR, "SCHED", "FAULT: default NVS init failed - schedule storage DISABLED");
    return false;
  }
  if (!schedulePrefs.begin("coopsched", false)) {
    logf(LOG_ERROR, "SCHED", "FAULT: Preferences.begin(coopsched) failed");
    return false;
  }
  const size_t blobBytes = (size_t)count * sizeof(FeedSchedule);
  const bool ok =
      schedulePrefs.putUChar("count", count) == 1 &&
      schedulePrefs.putBytes("sched", list, blobBytes) == blobBytes;
  schedulePrefs.end();
  if (!ok) {
    logf(LOG_ERROR, "SCHED", "NVS write FAILED - schedules kept in RAM only");
  }
  return ok;
}

// Load schedules from NVS at boot. Invalid/corrupt entries are dropped
// individually so one bad row cannot take down the whole schedule set.
static void loadFeedSchedules() {
  memset(feedSchedules, 0, sizeof(feedSchedules));
  feedScheduleCount   = 0;
  feedSchedulesLoaded = false;

  NvsGuardStatus nvsGuard;
  nvsGuardGetStatus(&nvsGuard);
  if (nvsGuard.initFailed) {
    logf(LOG_ERROR, "SCHED", "FAULT: default NVS init failed - schedules DISABLED");
    return;
  }
  if (!schedulePrefs.begin("coopsched", true)) {
    logf(LOG_ERROR, "SCHED", "FAULT: Preferences.begin(coopsched) read failed - starting empty");
    feedSchedulesLoaded = true;
    return;
  }
  const uint8_t count = schedulePrefs.getUChar("count", 0);
  const size_t   bytes = schedulePrefs.getBytesLength("sched");
  if (count == 0) {
    schedulePrefs.end();
    feedSchedulesLoaded = true;
    logf(LOG_INFO, "SCHED", "no stored schedules - starting empty (healthy NVS)");
    return;
  }
  if (count > MAX_FEED_SCHEDULES || bytes != (size_t)count * sizeof(FeedSchedule)) {
    schedulePrefs.end();
    feedSchedulesLoaded = true;
    logf(LOG_WARN, "SCHED", "corrupt schedule blob (count=%u, bytes=%u) - starting empty",
         (unsigned)count, (unsigned)bytes);
    return;
  }

  FeedSchedule tmp[MAX_FEED_SCHEDULES];
  const size_t got = schedulePrefs.getBytes("sched", tmp, bytes);
  schedulePrefs.end();
  if (got != bytes) {
    feedSchedulesLoaded = true;
    logf(LOG_ERROR, "SCHED", "NVS read FAILED - starting empty");
    return;
  }

  uint8_t kept = 0;
  for (uint8_t i = 0; i < count; i++) {
    // Force NUL termination in case the blob was written by other firmware.
    tmp[i].id[SCHEDULE_ID_MAX_LEN]     = '\0';
    tmp[i].label[SCHEDULE_LABEL_MAX_LEN] = '\0';
    if (feedScheduleValid(tmp[i])) {
      feedSchedules[kept++] = tmp[i];
    } else {
      logf(LOG_WARN, "SCHED", "dropped invalid stored schedule %u (id=\"%s\")",
           (unsigned)i, tmp[i].id);
    }
  }
  feedScheduleCount   = kept;
  feedSchedulesLoaded = true;
  logf(LOG_INFO, "SCHED", ">> loaded %u/%u feeding schedules from NVS",
       (unsigned)kept, (unsigned)count);
}

// --- JSON helpers -----------------------------------------------------------

static void addSchedulesToJson(JsonDocument& doc) {
  JsonArray arr = doc["schedules"].to<JsonArray>();
  for (uint8_t i = 0; i < feedScheduleCount; i++) {
    const FeedSchedule& s = feedSchedules[i];
    JsonObject o = arr.add<JsonObject>();
    o["id"]            = s.id;
    o["label"]         = s.label;
    o["hour"]          = (int)s.hour;
    o["minute"]        = (int)s.minute;
    o["days_mask"]     = (int)s.days_mask;
    o["portion_grams"] = (double)s.portion_grams;
    o["enabled"]       = s.enabled;
  }
}

// Shared response body for GET /v1/schedules and PUT /v1/schedules.
static void sendSchedulesPayload(int status) {
  JsonDocument doc;
  doc["api_version"]    = "v1";
  doc["device_id"]      = DEVICE_ID;
  doc["schedule_count"] = feedScheduleCount;

  int hour, minute, second, wday;
  uint32_t minuteKey;
  const bool synced = getLocalClock(hour, minute, second, wday, minuteKey);
  doc["time_synced"] = synced;
  if (synced) {
    char tbuf[12];
    snprintf(tbuf, sizeof(tbuf), "%02d:%02d:%02d", hour, minute, second);
    doc["current_time"] = tbuf;
    doc["weekday"]      = wday;
  } else {
    doc["current_time"] = "";
    doc["weekday"]      = -1;
  }

  addSchedulesToJson(doc);
  String out;
  serializeJson(doc, out);
  httpServer.send(status, "application/json", out);
}

// GET /v1/schedules — unauthenticated read (same posture as /health).
static void handleGetSchedules() {
  sendSchedulesPayload(200);
}

// PUT /v1/schedules — replaces the whole schedule list. Requires the
// X-Device-Token header; the body is {"schedules":[{...}, ...]}.
static void handlePutSchedules() {
  if (!isLocalRequestAuthorized()) return;

  String body = httpServer.arg("plain");
  if (body.length() == 0 && httpServer.client().available() > 0) {
    while (httpServer.client().available()) {
      body += (char)httpServer.client().read();
      if (body.length() > 4096) break;
    }
  }
  if (body.length() > 4096) {
    httpServer.send(413, "application/json", "{\"error\":\"payload_too_large\"}");
    return;
  }

  JsonDocument doc;
  if (deserializeJson(doc, body)) {
    httpServer.send(400, "application/json", "{\"error\":\"invalid_json\"}");
    return;
  }
  JsonArray arr = doc["schedules"];
  if (arr.isNull()) {
    httpServer.send(400, "application/json", "{\"error\":\"missing_schedules\"}");
    return;
  }
  if (arr.size() > MAX_FEED_SCHEDULES) {
    httpServer.send(400, "application/json", "{\"error\":\"too_many_schedules\"}");
    return;
  }

  // Validate the ENTIRE payload into a temporary list first — a single bad
  // entry rejects the whole PUT so NVS and RAM never hold a half-written set.
  FeedSchedule tmp[MAX_FEED_SCHEDULES];
  memset(tmp, 0, sizeof(tmp));
  const uint8_t count = (uint8_t)arr.size();
  for (uint8_t i = 0; i < count; i++) {
    if (!arr[i].is<JsonObject>()) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_schedule\"}");
      return;
    }
    JsonObject e = arr[i];
    FeedSchedule& s = tmp[i];

    if (!e["id"].is<const char*>()) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_id\"}");
      return;
    }
    const char* id = e["id"];
    const size_t idLen = strlen(id);
    if (idLen == 0 || idLen > SCHEDULE_ID_MAX_LEN) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_id\"}");
      return;
    }
    strncpy(s.id, id, sizeof(s.id) - 1);

    if (e["label"].is<const char*>()) {
      const char* label = e["label"];
      if (strlen(label) > SCHEDULE_LABEL_MAX_LEN) {
        httpServer.send(400, "application/json", "{\"error\":\"invalid_label\"}");
        return;
      }
      strncpy(s.label, label, sizeof(s.label) - 1);
    }

    if (!e["hour"].is<int>() || !e["minute"].is<int>() ||
        !e["days_mask"].is<int>()) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_time_fields\"}");
      return;
    }
    const int hour   = e["hour"];
    const int minute = e["minute"];
    const int mask   = e["days_mask"];
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59 ||
        mask < 1 || mask > 127) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_time_fields\"}");
      return;
    }
    s.hour       = (uint8_t)hour;
    s.minute     = (uint8_t)minute;
    s.days_mask  = (uint8_t)mask;

    JsonVariant portionVar = e["portion_grams"];
    if (portionVar.isNull() || portionVar.is<const char*>() ||
        portionVar.is<bool>()) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_portion_grams\"}");
      return;
    }
    s.portion_grams = portionVar.as<float>();
    if (!isfinite(s.portion_grams) ||
        s.portion_grams < SCHEDULE_MIN_PORTION_G ||
        s.portion_grams > SCHEDULE_MAX_PORTION_G) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_portion_grams\"}");
      return;
    }

    if (e["enabled"].is<bool>()) {
      s.enabled = e["enabled"];
    } else if (e["enabled"].isNull()) {
      s.enabled = true;   // default: enabled when the field is omitted
    } else {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_enabled\"}");
      return;
    }

    if (!feedScheduleValid(s)) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_schedule\"}");
      return;
    }
  }

  if (!storeFeedSchedules(tmp, count)) {
    httpServer.send(500, "application/json", "{\"error\":\"storage_error\"}");
    return;
  }
  memcpy(feedSchedules, tmp, sizeof(tmp));
  feedScheduleCount   = count;
  feedSchedulesLoaded = true;
  logf(LOG_INFO, "SCHED", ">> schedule list updated via PUT /v1/schedules (%u entries)",
       (unsigned)count);

  sendSchedulesPayload(200);
}

// GET /v1/status — unauthenticated coarse status (like /health) plus the
// schedule count and last feed trigger source.
static void handleStatus() {
  JsonDocument doc;
  doc["api_version"]        = "v1";
  doc["device_id"]          = DEVICE_ID;
  doc["firmware"]           = FIRMWARE_VERSION;
  doc["uptime_s"]           = (uint32_t)(millis() / 1000UL);
  doc["time_synced"]        = timeIsSynced();
  doc["wifi"]               = (WiFi.status() == WL_CONNECTED) ? "connected" : "disconnected";
  doc["schedule_count"]     = feedScheduleCount;
  doc["feed_state"]         = feedStateName(feedState);
  doc["water_state"]        = waterStateName(waterState);
  doc["estop"]              = estopLatched;
  doc["last_feed_trigger"]  = lastFeedTriggerSource;

  String out;
  serializeJson(doc, out);
  httpServer.send(200, "application/json", out);
}

// --- Scheduler execution -----------------------------------------------------

// Fire one matched schedule through the same feed_now path (requestFeed ->
// feedRequested -> FEED_DISPENSING) so every existing safety interlock still
// applies. lastTriggeredMinuteKey is claimed BEFORE the interlock checks so a
// skipped schedule cannot re-fire within the same minute.
static void fireScheduledFeed(const FeedSchedule& s, uint32_t minuteKey) {
  lastTriggeredMinuteKey = minuteKey;

  const char* skip = nullptr;
  char skipBuf[80];
  if (estopLatched) {
    skip = "e-stop latched";
  } else if (feedState != FEED_IDLE) {
    skip = "feed cycle active or fault";
  } else if (waterState != WATER_IDLE) {
    skip = "water cycle active or fault";
  } else {
    char reason[64];
    if (requestFeed(reason, sizeof(reason))) {
      noteFeedTrigger("schedule");
      logf(LOG_INFO, "SCHED", ">> triggered schedule %s (%s) - %.1f g portion",
           s.id, s.label[0] != '\0' ? s.label : "-",
           (double)s.portion_grams);
      return;
    }
    snprintf(skipBuf, sizeof(skipBuf), "%s", reason);
    skip = skipBuf;
  }
  logf(LOG_INFO, "SCHED", "schedule %s skipped (%s)", s.id, skip);
}

// Called once per loop() pass; internally throttled to 1 Hz and gated on the
// NTP-synced clock. Never blocks — getLocalTime(0) only reads cached time.
static void updateFeedScheduler(unsigned long now) {
  if (!feedSchedulesLoaded || feedScheduleCount == 0) {
    lastSchedTickMs = now;
    return;
  }
  if (now - lastSchedTickMs < 1000UL) return;   // check once per second
  lastSchedTickMs = now;

  int hour, minute, second, wday;
  uint32_t minuteKey;
  if (!getLocalClock(hour, minute, second, wday, minuteKey)) return;
  if (minuteKey == lastTriggeredMinuteKey) return;   // already fired this minute

  for (uint8_t i = 0; i < feedScheduleCount; i++) {
    const FeedSchedule& s = feedSchedules[i];
    if (!s.enabled) continue;
    if (s.hour != hour || s.minute != minute) continue;
    if (((s.days_mask >> wday) & 0x01) == 0) continue;
    fireScheduledFeed(s, minuteKey);
    return;   // at most one scheduled feed per minute
  }
}

// ============================================================================
// 12) LED FEEDBACK (non-blocking)
// ============================================================================
static void updateStatusLed(unsigned long now) {
  const bool fault = (waterState == WATER_PUMP_TIMEOUT_FAULT) ||
                     (waterState == WATER_TANK_EMPTY_LOCKOUT)  ||
                     (feedState  == FEED_TIMEOUT_FAULT);
  const bool busy  = (waterState == WATER_REFILLING) ||
                     (waterState == WATER_AUTO_REFILLING) ||
                     (feedState  == FEED_DISPENSING);

  if (fault) {
    // 2 Hz toggle = attention/fault indicator
    if ((now - lastLedToggleMs) >= LED_FAULT_TOGGLE_MS) {
      lastLedToggleMs = now;
      ledFaultOn = !ledFaultOn;
      digitalWrite(PIN_LED, ledFaultOn ? HIGH : LOW);
    }
  } else if (pairingActive) {
    // 4 Hz fast blink while the pairing window is open (button/serial 'p')
    if ((now - lastLedToggleMs) >= LED_PAIRING_TOGGLE_MS) {
      lastLedToggleMs = now;
      ledFaultOn = !ledFaultOn;
      digitalWrite(PIN_LED, ledFaultOn ? HIGH : LOW);
    }
  } else {
    ledFaultOn = false;
    digitalWrite(PIN_LED, busy ? HIGH : LOW);   // solid ON while an actuator runs
  }
}

// ============================================================================
// 13) STATUS TABLE — one compact ASCII snapshot replacing the old [STATUS]
//     line and the 9-line [DIAG] block. Printed on 'd', once after boot, and
//     every STATUS_TABLE_INTERVAL_MS (independent of BARE_BOARD_CLOUD_TEST).
//     All 11 lines are rendered into ONE buffer and written with ONE
//     Serial.write under a single mutex hold, so no event line can split it.
// ============================================================================
static constexpr uint8_t STATUS_TABLE_LINES = 11;   // header + 9 rows + footer

// idx 0..10 -> header, Wi-Fi, Cloud, Scale, Hopper, Reservoir, Tray, Pump,
// Auger, Safety(+Pairing), footer. Formatters live in serial_fmt.h.
static void statusTableLine(uint8_t idx, char* out, size_t n) {
  switch (idx) {
    case 0: {
      char ts[16];
      logTimestamp(ts, sizeof(ts));
      tableHeaderLine(out, n, ts);
      break;
    }

    case 1: {   // Wi-Fi
      const bool up = (WiFi.status() == WL_CONNECTED);
      char det[56];
      if (up) {
        snprintf(det, sizeof(det), "%s  %d dBm  NTP: %s",
                 WiFi.localIP().toString().c_str(), WiFi.RSSI(),
                 timeIsSynced() ? "yes" : "no");
      } else {
        snprintf(det, sizeof(det), "down  NTP: %s", timeIsSynced() ? "yes" : "no");
      }
      tableRow(out, n, "Wi-Fi", up ? "OK" : "DOWN", det);
      break;
    }

    case 2: {   // Cloud: worst failing channel wins; counters from NetReportState
      const NetReportState* worst = nullptr;
      const char* wname = "";
      if (netGetState.failActive) {
        worst = &netGetState; wname = "GET";
      } else if (netPatchState.failActive) {
        worst = &netPatchState; wname = "PATCH";
      } else if (netEndpointState.failActive) {
        worst = &netEndpointState; wname = "EP";
      }
      char det[64];
      if (worst) {
        char lastok[16];
        if (worst->lastOkMs == 0) {
          snprintf(lastok, sizeof(lastok), "never");
        } else {
          snprintf(lastok, sizeof(lastok), "%lum",
                   (millis() - worst->lastOkMs) / 60000UL);
        }
        snprintf(det, sizeof(det), "%s HTTP %d x%lu (lastOK %s) | ep:%s",
                 wname, worst->lastCode, (unsigned long)worst->failCount,
                 lastok, netEndpointState.failActive ? "FAIL" : "OK");
      } else {
        // WAIT until the first real HTTP result — "OK" before any request
        // would be a lie (the boot table used to show Cloud OK prematurely).
        const bool anyResult = netGetState.printed || netPatchState.printed ||
                               netEndpointState.printed;
        if (!anyResult) {
          snprintf(det, sizeof(det), "no cloud request yet");
        } else {
          snprintf(det, sizeof(det), "GET/PATCH/EP OK");
        }
        tableRow(out, n, "Cloud", anyResult ? "OK" : "WAIT", det);
        break;
      }
      tableRow(out, n, "Cloud", worst ? "FAIL" : "OK", det);
      break;
    }

    case 3: {   // Scale (HX711 bowl)
      char det[64];
      det[0] = '\0';
      const char* st;
      const unsigned flaps =
          (unsigned)scaleDataGuard.flapCount + (unsigned)scaleReadyGuard.flapCount;
      const bool dataBadNow = scaleDataGuard.badStreak >= FLAP_BAD_ON;
      const bool rdyBadNow  = scaleReadyGuard.badStreak >= FLAP_BAD_ON;
      const bool suppressed = scaleDataGuard.suppressed || scaleReadyGuard.suppressed;
      // badStreak >= FLAP_BAD_ON means the last evals were still bad even
      // while the guard suppresses log lines — don't mask a live fault.
      if (suppressed && !dataBadNow && !rdyBadNow) {
        st = "FLAP";
        snprintf(det, sizeof(det), "unstable flaps=%u/60s", flaps);
      } else if (scaleDataGuard.badReported ||
                 (scaleDataGuard.suppressed && dataBadNow)) {
        st = "FAULT";
        snprintf(det, sizeof(det), "no data (DT=P%d SCK=P%d)",
                 PIN_HX711_DT, PIN_HX711_SCK);
      } else if (scaleReadyGuard.badReported ||
                 (scaleReadyGuard.suppressed && rdyBadNow)) {
        st = "NOT_RDY";
        snprintf(det, sizeof(det), "HX711 not ready");
      } else if (lastScaleReadMs == 0UL) {
        st = "WAIT";
        snprintf(det, sizeof(det), "no sample yet");
      } else if (!scaleOk) {
        st = "NO_DATA";
        snprintf(det, sizeof(det), "stale sample");
      } else if (scaleRawIsBad(lastScaleRaw)) {
        // Suspect pattern seen but fault not latched yet (< FLAP_BAD_ON evals)
        st = "SUSPECT";
        snprintf(det, sizeof(det), "raw=%ld (float line?)", lastScaleRaw);
      } else {
        st = "OK";
        snprintf(det, sizeof(det), "%.1f g", (double)bowlGrams);
      }
      if (!SCALE_CALIBRATED && strlen(det) + 6 < sizeof(det)) {
        strncat(det, " UNCAL", sizeof(det) - strlen(det) - 1);
      }
      if (flaps > 0 && strlen(det) + 10 < sizeof(det)) {
        char fb[16];
        snprintf(fb, sizeof(fb), " flaps=%u", flaps);
        strncat(det, fb, sizeof(det) - strlen(det) - 1);
      }
      tableRow(out, n, "Scale", st, det);
      break;
    }

    case 4: {   // Hopper (HC-SR04)
      char det[64];
      const char* st;
      if (!hopperCycleDone) {
        st = "WAIT";
        snprintf(det, sizeof(det), "no cycle yet");
      } else if (hopperGuard.suppressed &&
                 hopperGuard.badStreak < FLAP_BAD_ON) {
        st = "FLAP";
        snprintf(det, sizeof(det), "unstable flaps=%u/60s",
                 (unsigned)hopperGuard.flapCount);
      } else if (hopperGuard.badReported || hopperGuard.suppressed) {
        st = "FAULT";
        snprintf(det, sizeof(det), "%u/3 pings (TRIG=P%d ECHO=P%d)",
                 (unsigned)hopperLastCycleValid, PIN_TRIG, PIN_ECHO);
      } else if (hopperLastCycleValid < 3) {
        // Degraded but not yet latched as a fault
        st = "WARN";
        snprintf(det, sizeof(det), "%u/3 pings (TRIG=P%d ECHO=P%d)",
                 (unsigned)hopperLastCycleValid, PIN_TRIG, PIN_ECHO);
      } else {
        st = "OK";
        snprintf(det, sizeof(det), "%.1f cm / %.0f%%",
                 (double)hopperCm, (double)hopperPercent);
      }
      if (hopperGuard.flapCount > 0 && strlen(det) + 10 < sizeof(det)) {
        char fb[16];
        snprintf(fb, sizeof(fb), " flaps=%u", (unsigned)hopperGuard.flapCount);
        strncat(det, fb, sizeof(det) - strlen(det) - 1);
      }
      tableRow(out, n, "Hopper", st, det);
      break;
    }

    case 5: {   // Reservoir float (P25)
      char det[24];
      const bool empty = reservoirIsEmpty();
      snprintf(det, sizeof(det), "float P%d %s", PIN_FLOAT_RESERVOIR,
               empty ? "LOW" : "HIGH");
      tableRow(out, n, "Reservoir", empty ? "EMPTY" : "WATER", det);
      break;
    }

    case 6: {   // Tray float (P19)
      char det[24];
      const bool low = trayIsLow();
      snprintf(det, sizeof(det), "float P%d %s", PIN_FLOAT_TRAY,
               low ? "LOW" : "HIGH");
      tableRow(out, n, "Tray", low ? "LOW" : "WATER", det);
      break;
    }

    case 7: {   // Pump (P13)
      char det[56];
      snprintf(det, sizeof(det), "water=%s mode=%s",
               waterStateName(waterState), waterModeName(waterState));
      tableRow(out, n, "Pump", digitalRead(PIN_PUMP) ? "ON" : "OFF", det);
      break;
    }

    case 8: {   // Auger (P14)
      char det[24];
      snprintf(det, sizeof(det), "feed=%s", feedStateName(feedState));
      tableRow(out, n, "Auger", digitalRead(PIN_AUGER) ? "ON" : "OFF", det);
      break;
    }

    case 9: {   // Safety + pairing
      char det[72];
      det[0] = '\0';
      strncat(det, estopLatched ? "estop=YES " : "estop=no ",
              sizeof(det) - strlen(det) - 1);
      char faults[40];
      faults[0] = '\0';
      if (estopLatched)                                 strncat(faults, "E-STOP ",    sizeof(faults) - strlen(faults) - 1);
      if (waterState == WATER_PUMP_TIMEOUT_FAULT)       strncat(faults, "PUMP_TMO ",  sizeof(faults) - strlen(faults) - 1);
      if (waterState == WATER_TANK_EMPTY_LOCKOUT)       strncat(faults, "RES_LOCK ",  sizeof(faults) - strlen(faults) - 1);
      if (feedState  == FEED_TIMEOUT_FAULT)             strncat(faults, "FEED_TMO",   sizeof(faults) - strlen(faults) - 1);
      if (faults[0] == '\0') strncpy(faults, "none", sizeof(faults) - 1);
      faults[sizeof(faults) - 1] = '\0';
      strncat(det, "faults=", sizeof(det) - strlen(det) - 1);
      strncat(det, faults, sizeof(det) - strlen(det) - 1);
      strncat(det, pairingActive ? "  Pairing: OPEN" : "  Pairing: closed",
              sizeof(det) - strlen(det) - 1);
      const bool hasFault = estopLatched ||
                            waterState == WATER_PUMP_TIMEOUT_FAULT ||
                            waterState == WATER_TANK_EMPTY_LOCKOUT ||
                            feedState  == FEED_TIMEOUT_FAULT;
      tableRow(out, n, "Safety", hasFault ? "FAULT" : "OK", det);
      break;
    }

    default:   // idx 10 -> footer
      tableFooterLine(out, n);
      break;
  }
}

static void requestStatusTable() {
  tablePending = true;   // emit the whole table on the next updateStatusTable call
}

// The entire table is rendered into ONE buffer and written with ONE
// Serial.write under a single mutex hold, so no event line can ever split it.
// Worst-case UART block: ~737 payload bytes at 115200 baud ~= 64 ms of drain
// time; only the bytes beyond the 256-byte TX ring actually stall loopTask
// (~40 ms), once per STATUS_TABLE_INTERVAL_MS or per 'd' press. That is far
// below the 15 s/30 s actuator timeouts and 1500 ms float debounce, so the
// safety loop is unaffected.
static void updateStatusTable(unsigned long now) {
  if (!tablePending) {
    // DEBUG-only heartbeat: one compact line per DIAGNOSTICS_PRINT_INTERVAL_MS.
    if (logLevel >= LOG_DEBUG &&
        (now - lastHeartbeatMs) >= DIAGNOSTICS_PRINT_INTERVAL_MS) {
      lastHeartbeatMs = now;
      logf(LOG_DEBUG, "SYS", "heartbeat up=%lus feed=%s water=%s wifi=%s",
           now / 1000UL, feedStateName(feedState), waterStateName(waterState),
           WiFi.status() == WL_CONNECTED ? "up" : "down");
    }
    if ((now - lastTableMs) < STATUS_TABLE_INTERVAL_MS) return;
    lastTableMs = now;
  }
  tablePending = false;

  static char tableBuf[STATUS_TABLE_LINES * (TABLE_ROW_PAYLOAD + 1) + 1];
  size_t off = 0;
  for (uint8_t i = 0; i < STATUS_TABLE_LINES; i++) {
    char line[96];
    statusTableLine(i, line, sizeof(line));
    const size_t l = strlen(line);
    if (l != TABLE_ROW_PAYLOAD) {
      // Width invariant broken — skip the row rather than emit a misaligned
      // table. Should be unreachable; the host test + this assert cover it.
      logf(LOG_ERROR, "SYS", "status table row %u width %u != %u",
           (unsigned)i, (unsigned)l, (unsigned)TABLE_ROW_PAYLOAD);
      continue;
    }
    memcpy(tableBuf + off, line, l);
    off += l;
  }
  tableBuf[off] = '\0';
  logRawLine(tableBuf);
}

// ============================================================================
// 14) SERIAL BENCH-TEST INTERFACE (115200 baud, single-character commands)
// ============================================================================
static bool tareScale() {
  // NOTE: user-initiated, so a short blocking tare (~0.5 s at 10 SPS) is fine
  // here. Guard on is_ready() so a dead cell can never hang loop() forever.
  if (!scale.wait_ready_timeout(250)) {
    logf(LOG_WARN, "SCALE", "tare skipped - HX711 not ready (check DT=P%d SCK=P%d)",
         PIN_HX711_DT, PIN_HX711_SCK);
    return false;
  }
  scale.tare(SCALE_TARE_SAMPLES);
  bowlGrams        = 0.0f;
  lastScaleReadMs  = millis();
  scaleOk          = true;
  logf(LOG_INFO, "SCALE", ">> tared Feed Bowl scale to 0.0 g");
  return true;
}

static void emergencyStop() {
  setAuger(false);
  setPump(false);
  feedRequested = false;
  // Latch both actuators locked OFF via the fault states. They must NOT return
  // to IDLE here: updateWaterStateMachine() would immediately restart the pump
  // on the next loop() pass if Float1 is still low. Only 'r' (resetFaults)
  // clears these.
  feedState  = FEED_TIMEOUT_FAULT;
  waterState = WATER_PUMP_TIMEOUT_FAULT;
  estopLatched = true;   // diagnostics only — 'r' clears it via resetFaults()
  logf(LOG_ERROR, "SYS", ">> EMERGENCY STOP - auger P%d + pump P%d LOCKED OFF (press 'r')",
       PIN_AUGER, PIN_PUMP);
}

static void resetFaults() {
  const bool hadFeedFault  = (feedState  == FEED_TIMEOUT_FAULT);
  const bool hadWaterFault = (waterState == WATER_PUMP_TIMEOUT_FAULT ||
                              waterState == WATER_TANK_EMPTY_LOCKOUT);

  if (feedState  == FEED_TIMEOUT_FAULT) feedState  = FEED_IDLE;
  if (waterState == WATER_PUMP_TIMEOUT_FAULT || waterState == WATER_TANK_EMPTY_LOCKOUT) {
    waterState = WATER_IDLE;
  }
  estopLatched = false;
  logf(LOG_INFO, "SYS", ">> fault lockouts cleared (auger fault:%s pump fault:%s)",
       hadFeedFault ? "yes" : "no", hadWaterFault ? "yes" : "no");
}

// Compact post-command state line for the Serial bench interface: current
// feed/water states, commanded actuator GPIO levels, and E-stop latch status.
static void printCmdStateLine() {
  logf(LOG_DEBUG, "CMD", "state: feed=%s%s water=%s pump=%s auger=%s estop=%s",
       feedStateName(feedState), feedRequested ? "[req-pending]" : "",
       waterStateName(waterState),
       digitalRead(PIN_PUMP)  ? "ON" : "OFF",
       digitalRead(PIN_AUGER) ? "ON" : "OFF",
       estopLatched ? "LATCHED" : "clear");
}

static void handleSerialCommands() {
  while (Serial.available() > 0) {
    char c = (char)Serial.read();
    if (c == '\r' || c == '\n' || c == ' ') continue;   // swallow terminators
    c = (char)tolower((unsigned char)c);
    logf(LOG_DEBUG, "CMD", "received '%c'", c);

    switch (c) {
      case 'f': { // manual dispense — same guard path as cloud/local commands
        char reason[64];
        if (requestFeed(reason, sizeof(reason))) {
          noteFeedTrigger("serial");
          logf(LOG_INFO, "CMD", ">> serial 'f' feed accepted");
        } else {
          logf(LOG_WARN, "CMD", ">> serial 'f' feed rejected: %s", reason);
        }
        printCmdStateLine();
        break;
      }

      case 'w': { // manual water refill — same guard path as cloud/local commands
        char reason[64];
        if (requestWaterRefill(reason, sizeof(reason))) {
          logf(LOG_INFO, "CMD", ">> serial 'w' refill accepted");
        } else {
          logf(LOG_WARN, "CMD", ">> serial 'w' refill rejected: %s", reason);
        }
        printCmdStateLine();
        break;
      }

      case 't': { // re-tare scale
        const bool ok = tareScale();
        logf(ok ? LOG_INFO : LOG_WARN, "CMD", ">> serial 't' tare %s",
             ok ? "done" : "rejected (scale not ready)");
        printCmdStateLine();
        break;
      }

      case 'r': { // clear water/feed fault lockouts
        resetFaults();
        printCmdStateLine();
        break;
      }

      case 's': { // emergency stop
        emergencyStop();
        printCmdStateLine();
        break;
      }

      case 'd': { // on-demand status table — read-only, no state changes
        logf(LOG_INFO, "CMD", ">> serial 'd' status table");
        requestStatusTable();
        break;
      }

      case 'p': { // open the 30 s offline LAN pairing window
        openPairingWindow("serial");
        break;
      }

      case 'v': { // cycle log verbosity ERROR -> WARN -> INFO -> DEBUG
        cycleLogVerbosity();
        break;
      }

      case '?':
      case 'h':
        logf(LOG_INFO, "CMD", "help: f=feed w=water t=tare r=reset s=E-STOP d=status p=pair v=verbose");
        logf(LOG_INFO, "CMD", "      ?=help  (levels: ERROR WARN INFO DEBUG; default INFO)");
        break;

      default:
        logf(LOG_WARN, "CMD", "unknown command '%c' (try '?')", c);
        break;
    }
  }
}

// ============================================================================
// 15) setup() / loop()
// ============================================================================

// Masked identifiers for the optional BARE_BOARD_CLOUD_TEST banner. Secrets
// (SUPABASE_ANON_KEY, WIFI_PASSWORD, LOCAL_API_TOKEN, pairing tokens) and the
// full SUPABASE_URL are never printed; DEVICE_ID shows only its first 4 chars.
static void maskDeviceId(char* out, size_t n) {
  snprintf(out, n, "%.4s...", DEVICE_ID);
}

// Supabase project ref = host label of SUPABASE_URL, shown first4...last3.
static void maskSupabaseRef(char* out, size_t n) {
  const char* p = strstr(SUPABASE_URL, "://");
  p = (p != nullptr) ? p + 3 : SUPABASE_URL;
  char host[64];
  size_t i = 0;
  while (*p != '\0' && *p != '.' && *p != '/' && i < sizeof(host) - 1) {
    host[i++] = *p++;
  }
  host[i] = '\0';
  const size_t l = strlen(host);
  if (l > 8) snprintf(out, n, "%.4s...%s", host, host + l - 3);
  else       snprintf(out, n, "%s", host);
}

void setup() {
  logMutex = xSemaphoreCreateMutex();   // before any task that can log
  memset(localCmdCache, 0, sizeof(localCmdCache));
  localCmdCacheNext = 0;
  WiFi.onEvent(wifiDisconnectEvent, ARDUINO_EVENT_WIFI_STA_DISCONNECTED);
  WiFi.onEvent(wifiGotIpEvent, ARDUINO_EVENT_WIFI_STA_GOT_IP);
  // --- ABSOLUTE FIRST: force both 12V MOSFET gates LOW (belt-and-braces with
  //     the hardware pull-downs) before any other pin or peripheral is touched.
  pinMode(PIN_AUGER, OUTPUT);
  digitalWrite(PIN_AUGER, LOW);
  pinMode(PIN_PUMP, OUTPUT);
  digitalWrite(PIN_PUMP, LOW);

  // --- LED + float inputs (INPUT_PULLUP works with or without external 10k) ---
  pinMode(PIN_LED, OUTPUT);
  digitalWrite(PIN_LED, LOW);
  pinMode(PIN_FLOAT_RESERVOIR, INPUT_PULLUP);
  pinMode(PIN_FLOAT_TRAY, INPUT_PULLUP);
  pinMode(PIN_PAIR_BUTTON, INPUT_PULLUP);

  // --- Ultrasonic ---
  pinMode(PIN_TRIG, OUTPUT);
  digitalWrite(PIN_TRIG, LOW);
  pinMode(PIN_ECHO, INPUT);

  Serial.begin(115200);
  delay(300);   // let the USB-serial bridge settle (setup() may block; loop() may not)

  // --- Compact boot summary (all through the leveled logger) ---
  logf(LOG_INFO, "SYS", "CoopControl %s | HiLetgo ESP-32S V1.1", FIRMWARE_VERSION);
  logf(LOG_INFO, "SYS", "Pins pump=P%d auger=P%d hopper=P%d/P%d floats=P%d/P%d hx711=P%d/P%d btn=P%d",
       PIN_PUMP, PIN_AUGER, PIN_TRIG, PIN_ECHO,
       PIN_FLOAT_RESERVOIR, PIN_FLOAT_TRAY, PIN_HX711_DT, PIN_HX711_SCK,
       PIN_PAIR_BUTTON);
  logf(LOG_INFO, "SYS", "Safety: P%d empty->pump lockout | P%d low->auto refill | pump<=30s auger<=15s | estop 's'",
       PIN_FLOAT_RESERVOIR, PIN_FLOAT_TRAY);
  logf(LOG_INFO, "SYS", "Commands: f=feed w=water t=tare r=reset s=E-STOP d=status p=pair v=verbose ?=help");

  // --- 3 boot blinks = visual confirmation of standalone (non-USB) boot ---
  for (uint8_t i = 0; i < 3; i++) {
    digitalWrite(PIN_LED, HIGH);
    delay(LED_BLINK_MS);
    digitalWrite(PIN_LED, LOW);
    delay(LED_BLINK_MS);
  }

  // --- Stage 2: resolve the local API token (NVS -> compile-time -> random)
  //     before any HTTP endpoint can be hit, then queue an endpoint sync.
  initLocalAuthToken();
  deviceEndpointSyncPending = true;
  loadFeedSchedules();   // NVS "coopsched" — must be loaded before loop() ticks

  // --- HX711 load cell ---
  scale.begin(PIN_HX711_DT, PIN_HX711_SCK);
  scale.set_scale(SCALE_CALIBRATION_FACTOR);
  delay(200);   // let the HX711 power-on reset settle
  if (scale.wait_ready_timeout(1000)) {
    scale.tare(SCALE_TARE_SAMPLES);
    lastScaleReadMs = millis();
    scaleOk         = true;
    logf(LOG_INFO, "SCALE", ">> HX711 ready, tared (DT=P%d SCK=P%d)",
         PIN_HX711_DT, PIN_HX711_SCK);
  } else {
    scaleReadyGuard.badReported = true;   // boot already warned; suppress the ~3 s repeat
    logf(LOG_WARN, "SCALE", "HX711 not ready at boot - check DT=P%d SCK=P%d wiring; auger relies on 15 s timeout",
         PIN_HX711_DT, PIN_HX711_SCK);
  }

  // --- Seed the float debouncers with the current (assumed stable) pin levels ---
  floatReservoir = makeDebouncedInput(PIN_FLOAT_RESERVOIR, FLOAT_DEBOUNCE_MS);
  floatTray      = makeDebouncedInput(PIN_FLOAT_TRAY,      FLOAT_DEBOUNCE_MS);

  lastHopperMs = millis();   // first hopper measurement ~2 s after boot

  // --- Step 3: Wi-Fi (10 s hard timeout — standalone still works offline) ---
  WiFi.persistent(false);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);
  WiFi.setTxPower(WIFI_POWER_15dBm);
  WiFi.setMinSecurity(WIFI_AUTH_WPA2_PSK);
  WiFi.setAutoReconnect(true);

  wifi_config_t wifiCfg;
  if (esp_wifi_get_config(WIFI_IF_STA, &wifiCfg) == ESP_OK) {
    wifiCfg.sta.pmf_cfg.capable = false;
    wifiCfg.sta.pmf_cfg.required = false;
    esp_wifi_set_config(WIFI_IF_STA, &wifiCfg);
  }

  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);

  // Non-blocking wait for Wi-Fi connection up to 10000 ms
  unsigned long wifiWaitStartMs = millis();
  while (millis() - wifiWaitStartMs < 10000UL) {
    if (WiFi.status() == WL_CONNECTED) break;
    delay(500);   // small block is OK in setup(); loop() must not block
  }

  if (WiFi.status() == WL_CONNECTED) {
    wifiConnected = true;
    wifiWasConnected = true;
    startMdnsAdvertising();
    logf(LOG_INFO, "WIFI", ">> Connected %s %s %d dBm",
         WIFI_SSID, WiFi.localIP().toString().c_str(), WiFi.RSSI());
  } else {
    logf(LOG_WARN, "WIFI", ">> not connected after 10 s - continuing offline, will retry");
  }

  // --- NTP time sync: UTC+8 (Philippine Time) so the onboard schedule engine
  //     and last_seen timestamps resolve on the correct local clock ---
  configTime(8 * 3600, 0, "pool.ntp.org", "time.nist.gov", "time.google.com");

  // ============================================================================
  // PHASE 1: command queues, NVS journal, local HTTP server, cloud-sync task
  // ============================================================================
  commandQueue   = xQueueCreate(COMMAND_QUEUE_LENGTH, sizeof(CommandMsg));
  estopQueue     = xQueueCreate(ESTOP_QUEUE_LENGTH, sizeof(CommandMsg));
  resultQueue    = xQueueCreate(RESULT_QUEUE_LENGTH, sizeof(CommandResult));
  ackQueue       = xQueueCreate(RESULT_QUEUE_LENGTH, sizeof(AckMsg));
  telemetryQueue = xQueueCreate(1, sizeof(SystemTelemetry));   // overwrite-style

  if (!commandQueue || !estopQueue || !resultQueue || !ackQueue || !telemetryQueue) {
    logf(LOG_ERROR, "SYS", "FATAL: failed to create FreeRTOS queues - command/cloud features disabled");
  } else {
    loadCommandJournal();

    // Cloud sync on a dedicated task (core 0) so TLS/HTTP never blocks loop().
    // Failure is non-fatal: autonomous hardware control continues regardless.
    BaseType_t taskRc = xTaskCreatePinnedToCore(
        supabaseTask, "supabase", CLOUD_TASK_STACK_BYTES, nullptr,
        CLOUD_TASK_PRIORITY, &supabaseTaskHandle, CLOUD_TASK_CORE);
    if (taskRc != pdPASS) {
      logf(LOG_WARN, "NET", "failed to create cloud sync task - cloud features disabled");
    }
  }

  // Local HTTP server is independent of queues/tasks — /health always available.
  httpServer.on("/health", HTTP_GET, handleHealth);
  httpServer.on("/telemetry", HTTP_GET, handleTelemetry);
  httpServer.on("/v1/commands", HTTP_POST, handlePostCommand);
  httpServer.on("/v1/commands", HTTP_GET, handleGetCommand);
  httpServer.on("/v1/pair", HTTP_POST, handlePair);
  httpServer.on("/v1/schedules", HTTP_GET, handleGetSchedules);
  httpServer.on("/v1/schedules", HTTP_PUT, handlePutSchedules);
  httpServer.on("/v1/status", HTTP_GET, handleStatus);
  httpServer.onNotFound(handleNotFound);
  const char* headerKeys[] = {"X-Device-Token"};
  httpServer.collectHeaders(headerKeys, 1);
  httpServer.begin();
  logf(LOG_INFO, "HTTP", ">> local server listening on :%u", (unsigned)HTTP_SERVER_PORT);

  // ============================================================================
  // BARE BOARD CLOUD TEST (BARE_BOARD_CLOUD_TEST == 1 only): extra boot-time
  // diagnostic banner + one test PATCH/GET pair. This flag gates ONLY this
  // block — it does not affect logging verbosity or the status table.
  // Never prints secrets, tokens, or the full SUPABASE_URL.
  // ============================================================================
  if (BARE_BOARD_CLOUD_TEST == 1) {
    char maskedId[16], maskedRef[24];
    maskDeviceId(maskedId, sizeof(maskedId));
    maskSupabaseRef(maskedRef, sizeof(maskedRef));
    logf(LOG_INFO, "SYS", ">> BARE BOARD CLOUD TEST MODE");
    logf(LOG_INFO, "WIFI", "test wifi: %s", WiFi.status() == WL_CONNECTED ? "CONNECTED" : "DISCONNECTED");
    if (WiFi.status() == WL_CONNECTED) {
      logf(LOG_INFO, "WIFI", "test ip: %s rssi: %d dBm",
           WiFi.localIP().toString().c_str(), WiFi.RSSI());
    }
    logf(LOG_INFO, "CLOUD", "test SUPABASE project: %s (url masked)", maskedRef);
    logf(LOG_INFO, "CLOUD", "test DEVICE_ID: %s", maskedId);

    // Initial test PATCH device_state
    if (WiFi.status() == WL_CONNECTED) {
      WiFiClientSecure client;
      client.setInsecure();
      client.setHandshakeTimeout(15);
      HTTPClient http;
      http.setTimeout(10000);
      String testUrl = String("https://") + SUPABASE_REST_HOST +
                       "/rest/v1/device_state?device_id=eq." + String(DEVICE_ID);
      http.begin(client, testUrl);
      http.addHeader("apikey", SUPABASE_ANON_KEY);
      http.addHeader("Content-Type", "application/json");
      int patchCode = http.PATCH("{\"scale_ok\":true}");
      logf(LOG_INFO, "CLOUD", "test PATCH device_state -> HTTP %d %s",
           patchCode, (patchCode == 200 || patchCode == 204) ? "OK" : "FAIL");
      if (patchCode <= 0) {
        logf(LOG_DEBUG, "CLOUD", "test PATCH error: %s",
             http.errorToString(patchCode).c_str());
      }
      http.end();

      // Initial test GET commands
      WiFiClientSecure c2;
      c2.setInsecure();
      c2.setHandshakeTimeout(15);
      HTTPClient http2;
      http2.setTimeout(10000);
      String getUrl = String("https://") + SUPABASE_REST_HOST +
                      "/rest/v1/commands?select=*&device_id=eq." + String(DEVICE_ID) + "&status=eq.pending";
      http2.begin(c2, getUrl);
      http2.addHeader("apikey", SUPABASE_ANON_KEY);
      http2.addHeader("Content-Type", "application/json");
      int getCode = http2.GET();
      logf(LOG_INFO, "CLOUD", "test GET commands -> HTTP %d %s",
           getCode, getCode == 200 ? "OK" : "FAIL");
      if (getCode <= 0) {
        logf(LOG_DEBUG, "CLOUD", "test GET error: %s",
             http2.errorToString(getCode).c_str());
      }
      http2.end();
    } else {
      logf(LOG_INFO, "CLOUD", "test transactions SKIPPED: Wi-Fi not connected");
    }
  }

  // First status table on the next loop passes + boot-complete marker.
  requestStatusTable();
  logf(LOG_INFO, "SYS", "Ready. Type ? for help.");
}

void loop() {
  const unsigned long now = millis();

  // --- Physical pairing button poll + pairing window expiry (30 s, wraparound-safe) ---
  updatePairingButton(now);
  if (pairingActive && (long)(now - pairingExpiresMs) >= 0) {
    pairingActive = false;
    logf(LOG_INFO, "AUTH", ">> pairing window expired");
  }

  // --- Step 3: Wi-Fi (non-blocking, never blocks sensors/actuators) ---
  // Track connection state to avoid WiFi.begin() spam. Connect/disconnect are
  // events (>>); reconnect attempts are deduplicated with 60 s reminders.
  if (WiFi.status() == WL_CONNECTED && !wifiWasConnected) {
    wifiWasConnected = true;
    wifiConnected = true;
    dedupClear(wifiRetryDedup);
    configTime(8 * 3600, 0, "pool.ntp.org", "time.nist.gov", "time.google.com");
    logf(LOG_INFO, "WIFI", ">> Connected %s %s %d dBm",
         WIFI_SSID, WiFi.localIP().toString().c_str(), WiFi.RSSI());
  }
  if (WiFi.status() != WL_CONNECTED) {
    if (wifiWasConnected) {
      wifiWasConnected = false;
      logf(LOG_WARN, "WIFI", ">> Wi-Fi down - will reconnect");
    }
    wifiConnected = false;
    if (now - lastWifiAttemptMs >= 20000UL) {
      lastWifiAttemptMs = now;
      WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
      const int d = dedupObserve(wifiRetryDedup, "reconnect", now);
      if (d == 1) {
        logf(LOG_INFO, "WIFI", "reconnecting to %s ...", WIFI_SSID);
      } else if (d == 2) {
        char stats[32];
        dedupStats(wifiRetryDedup, now, stats, sizeof(stats));
        logf(LOG_WARN, "WIFI", "still failing: Wi-Fi reconnect %s", stats);
      }
    }
  }

  // --- LAN auto-discovery: GOT_IP event -> restart mDNS, bind UDP, beacon ---
  // The event callback only sets wifiGotIpPending; all network work runs here
  // on loopTask so a DHCP IP change re-advertises and re-announces instantly.
  if (wifiGotIpPending) {
    wifiGotIpPending = false;
    if (WiFi.status() == WL_CONNECTED) {
      startMdnsAdvertising();
      if (!discoveryUdpBound) {
        discoveryUdpBound = discoveryUdp.begin(UDP_DISCOVERY_PORT);
      }
      lastDiscoveryBeaconMs = now;
      broadcastDiscoveryAnnounce();
      logf(LOG_DEBUG, "NET", "got IP %s - mDNS/UDP restarted",
           WiFi.localIP().toString().c_str());
    }
  }
  handleUdpDiscovery(now);

  handleSerialCommands();         // bench-test interface
  processCommandQueue();          // cloud/queued commands -> journaled dispatch
  updateWaterStateMachine(now);   // refill + dry-run protection
  updateFeedStateMachine(now);    // dispense + bowl-weight dosing
  updateFeedScheduler(now);       // NTP-synced onboard feeding schedules (1 Hz, non-blocking)
  updateHopperMonitor(now);       // filtered HC-SR04 hopper level
  updateStatusLed(now);           // fault blink / busy solid
  updateSensorHealth(now);        // HX711 ready/no-data persistence checks (1 Hz)
  checkNtpSyncEvent();            // one-time ">> NTP synced" event
  updateStatusTable(now);         // compact ASCII table, one line per loop pass

  // --- Phase 1: replaceable telemetry snapshot for the cloud task (100 ms) ---
  if (telemetryQueue && (now - lastTelemetrySnapshotMs) >= TELEMETRY_SNAPSHOT_INTERVAL_MS) {
    lastTelemetrySnapshotMs = now;
    SystemTelemetry snap = buildTelemetry();
    xQueueOverwrite(telemetryQueue, &snap);   // single slot: never backlogs
  }

  // --- Phase 1: local HTTP server (handlers are short and non-blocking) ---
  httpServer.handleClient();

  // NOTE: Supabase REST sync (telemetry push + command poll) now runs on the
  // dedicated `supabase` FreeRTOS task — never inside this loop.
  // FUTURE (Step 2): NTP scheduler tick here; sets feedRequested = true ---
}
