#pragma once
// ============================================================================
// Shared enums and plain-data structures used across firmware modules.
// Header-only: no global variable definitions live here.
// ============================================================================

#include <Arduino.h>
#include "config/board_pins.h"
#include "config/system_config.h"

// ---------------------------------------------------------------------------
// State machines
// ---------------------------------------------------------------------------
enum WaterState : uint8_t {
  WATER_IDLE = 0,            // pump off; both floats monitored
  WATER_AUTO_REFILLING,      // P19 tray-low auto refill
  WATER_REFILLING,           // manual refill ('w' / refill_water)
  WATER_TANK_EMPTY_LOCKOUT,  // reservoir (P25) empty -> pump locked out
  WATER_PUMP_TIMEOUT_FAULT   // 30 s exceeded -> latched fault
};

enum FeedState : uint8_t {
  FEED_IDLE = 0,             // auger off, waiting for a dispense request
  FEED_DISPENSING,           // auger ON, dosing until TARGET_BOWL_GRAMS
  FEED_TIMEOUT_FAULT         // 15 s exceeded -> latched fault
};

// Staggered (non-blocking) ultrasonic measurement phases.
enum HopperPhase : uint8_t {
  HOP_IDLE = 0,
  HOP_PING_1, HOP_GAP_12,
  HOP_PING_2, HOP_GAP_23,
  HOP_PING_3
};

// ---------------------------------------------------------------------------
// Command origin / journal lifecycle
// ---------------------------------------------------------------------------
enum CommandOrigin : uint8_t {
  CMD_ORIGIN_CLOUD = 0,
  CMD_ORIGIN_LOCAL = 1,
  CMD_ORIGIN_SERIAL = 2
};

enum JournalState : uint8_t {
  JOURNAL_EXECUTING           = 0,
  JOURNAL_RESULT_PENDING_ACK  = 1,
  JOURNAL_ACKNOWLEDGED        = 2,
  JOURNAL_OUTCOME_UNCERTAIN   = 3
};

// ---------------------------------------------------------------------------
// Telemetry snapshot
// ---------------------------------------------------------------------------
struct SystemTelemetry {
  FeedState  feedState;
  WaterState waterState;
  bool       reservoirEmpty;
  bool       trayLow;
  uint8_t    trayRaw;
  uint8_t    trayDebounced;
  float      hopperCm;
  float      hopperPercent;
  float      bowlGrams;
  bool       scaleOk;
};

// ---------------------------------------------------------------------------
// Inter-task messages / local command cache
// ---------------------------------------------------------------------------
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

struct CommandResult {
  char id[40];
  bool executed;
  char reason[64];
};

struct AckMsg {
  char id[40];
  bool patchOk;
};

struct JournalEntry {
  char    id[40];
  uint8_t state;
  uint8_t executed;
  uint8_t inFlight;
  char    reason[64];
};

// ---------------------------------------------------------------------------
// Feed schedules
// ---------------------------------------------------------------------------
struct FeedSchedule {
  char     id[SCHEDULE_ID_MAX_LEN + 1];
  char     label[SCHEDULE_LABEL_MAX_LEN + 1];
  uint8_t  hour;
  uint8_t  minute;
  uint8_t  days_mask;
  float    portion_grams;
  bool     enabled;
};

// ---------------------------------------------------------------------------
// Debouncer
// ---------------------------------------------------------------------------
struct DebouncedInput {
  uint8_t       pin;
  uint8_t       stableState;
  uint8_t       lastRaw;
  unsigned long lastPollMs;
  unsigned long candidateMs;
  unsigned long debounceMs;
};

// ---------------------------------------------------------------------------
// Change-detection dedup (logging)
// ---------------------------------------------------------------------------
struct DedupState {
  bool          active;
  char          cond[24];
  uint32_t      count;
  unsigned long sinceMs;
  unsigned long lastRemindMs;
};

// ---------------------------------------------------------------------------
// Flap guard (anti-spam for oscillating sensor conditions)
// ---------------------------------------------------------------------------
struct FlapGuard {
  uint8_t       badStreak;
  uint16_t      goodStreak;
  bool          badReported;
  bool          suppressed;
  uint8_t       flapCount;
  unsigned long windowStartMs;
  unsigned long lastBadMs;
};

constexpr uint8_t  FLAP_BAD_ON       = 3;
constexpr uint8_t  FLAP_RECOVER_GOOD = 5;
constexpr uint16_t FLAP_WINDOW_MS    = 60000;
constexpr uint16_t FLAP_STABLE_MS    = 60000;
constexpr uint8_t  FLAP_MAX          = 3;

enum FlapEvent : uint8_t { FLAP_NONE = 0, FLAP_FAULT, FLAP_RECOVER, FLAP_UNSTABLE };

// ---------------------------------------------------------------------------
// Cloud HTTP channel reporting state
// ---------------------------------------------------------------------------
struct NetReportState {
  bool          printed;
  int           lastCode;
  bool          lastOk;
  bool          failActive;
  unsigned long lastOkMs;
  unsigned long failSinceMs;
  unsigned long lastRemindMs;
  uint32_t      failCount;
};
