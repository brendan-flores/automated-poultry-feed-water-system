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
 *   - Pump: OFF on trough full, reservoir dry (lockout), or 30 s dry-run timeout.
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
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <ArduinoJson.h>
#include <esp_wifi.h>

#define BARE_BOARD_CLOUD_TEST 1

// Wi-Fi event handler for disconnect reason logging
static void wifiDisconnectEvent(WiFiEvent_t event, WiFiEventInfo_t info) {
  (void)event;
  Serial.printf("[NET] Wi-Fi disconnected (reason=%d)\n", info.wifi_sta_disconnected.reason);
}

// ============================================================================
// 15) setup() / loop__
// ============================================================================

#include "secrets.h"

// ============================================================================
// 1) EXACT VERIFIED HARDWARE PINOUT (Do NOT change)
// ============================================================================
constexpr uint8_t PIN_LED       = 2;   // Onboard Blue LED
constexpr uint8_t PIN_PUMP      = 13;  // HW-548 MOSFET -> R385 12V pump  (Active HIGH)
constexpr uint8_t PIN_AUGER     = 14;  // HW-548 MOSFET -> SGM37 12V auger (Active HIGH)
constexpr uint8_t PIN_TRIG      = 27;  // HC-SR04 Trigger
constexpr uint8_t PIN_ECHO      = 26;  // HC-SR04 Echo via 1k/2k divider
constexpr uint8_t PIN_FLOAT_1   = 25;  // Water trough float switch        (INPUT_PULLUP)
constexpr uint8_t PIN_FLOAT_2   = 19;  // Main reservoir dry-run float     (INPUT_PULLUP)
constexpr uint8_t PIN_HX711_DT  = 16;  // HX711 Data (DT)
constexpr uint8_t PIN_HX711_SCK = 4;   // HX711 Clock (SCK)

// ============================================================================
// 2) CALIBRATION PLACEHOLDERS & THRESHOLDS  (PLACEHOLDER — calibrate!)
// ============================================================================

// --- HX711 load cell ---
constexpr float SCALE_CALIBRATION_FACTOR = 420.0f;  // raw counts per gram (PLACEHOLDER)
constexpr float TARGET_BOWL_GRAMS        = 50.0f;   // feed a 50 g portion per dispense (PLACEHOLDER)
constexpr uint8_t SCALE_TARE_SAMPLES     = 5;       // samples averaged when taring
constexpr uint8_t SCALE_READ_SAMPLES     = 1;       // samples per bowl-weight poll (keep at 1)

// --- HC-SR04 hopper level ---
constexpr float HOPPER_EMPTY_CM   = 30.0f;  // distance reading = empty hopper (PLACEHOLDER)
constexpr float HOPPER_FULL_CM    = 5.0f;   // distance reading = full hopper  (PLACEHOLDER)
constexpr float ULTRASONIC_TIMEOUT_CM = -1.0f;  // sentinel for a timed-out ping
constexpr unsigned long PING_TIMEOUT_US = 30000UL;  // 30 ms pulseIn() timeout (~5 m max range)
constexpr unsigned long HOPPER_SAMPLE_INTERVAL_MS = 2000UL;  // hopper measured every 2 s
constexpr unsigned long HOPPER_PING_GAP_MS        = 40UL;    // spacing between pings (avoid echo crosstalk)

// --- Float switch polarity ---
// Both floats use INPUT_PULLUP. With the switch open the pin reads HIGH; closed
// to GND it reads LOW. Flip these if your floats are mounted/wired oppositely.
constexpr uint8_t FLOAT_ACTIVE_STATE = LOW;                       // generic "switch actuated (closed to GND)" level
constexpr uint8_t FLOAT_TROUGH_LOW_STATE    = FLOAT_ACTIVE_STATE; // PIN_FLOAT_1 == this => trough is LOW, needs water
constexpr uint8_t FLOAT_RESERVOIR_DRY_STATE = FLOAT_ACTIVE_STATE; // PIN_FLOAT_2 == this => reservoir is DRY, pump must stop
constexpr unsigned long FLOAT_DEBOUNCE_MS   = 1500UL;              // 1500 ms debounce on both floats

// --- Safety timeouts ---
constexpr unsigned long PUMP_TIMEOUT_MS = 30000UL;  // 30 s max continuous pump run (dry-run protection)
constexpr unsigned long FEED_TIMEOUT_MS = 15000UL;  // 15 s max auger run (empty hopper / jam protection)

// --- User feedback cadence ---
constexpr unsigned long STATUS_PRINT_INTERVAL_MS = 5000UL;   // calm terminal: status every 5 s
constexpr unsigned long LED_FAULT_TOGGLE_MS      = 250UL;   // 2 Hz blink on any fault
constexpr unsigned long LED_BLINK_MS             = 150UL;   // boot confirmation blink

// ============================================================================
// 3) ENUMS & PLAIN-DATA SNAPSHOT (state machines stay hardware-only)
// ============================================================================
enum WaterState : uint8_t {
  WATER_IDLE = 0,            // pump off, trough satisfied or waiting for conditions
  WATER_REFILLING,           // pump ON, topping up the trough
  WATER_TANK_EMPTY_LOCKOUT,  // reservoir dry -> pump locked out until water returns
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
  bool       troughLow;         // debounced
  bool       reservoirDry;      // debounced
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
  unsigned long lastPollMs;     // when debounceUpdate() last ran (for dt)
  unsigned long candidateMs;    // accumulated time spent reading != stableState
  unsigned long debounceMs;     // accumulated away-time required to accept a change
};

static DebouncedInput makeDebouncedInput(uint8_t pin, unsigned long debounceMs) {
  DebouncedInput d;
  d.pin          = pin;
  d.stableState  = (uint8_t)digitalRead(pin);   // assume current level at boot is stable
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

DebouncedInput floatTrough   = {PIN_FLOAT_1, HIGH, 0, 0, FLOAT_DEBOUNCE_MS};
DebouncedInput floatReservoir = {PIN_FLOAT_2, HIGH, 0, 0, FLOAT_DEBOUNCE_MS};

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

unsigned long lastStatusPrintMs = 0;
unsigned long lastLedToggleMs   = 0;
bool          ledFaultOn        = false;

// Wi-Fi reconnect tracking (prevents WiFi.begin() spam in loop())
static unsigned long lastWifiAttemptMs = 0;
static bool          wifiWasConnected = false;

// ============================================================================
// 5b) WI-FI & SUPABASE REST CONFIG (Step 3 — layered on top of Step 1)
// ============================================================================

// Supabase REST endpoint (built from SUPABASE_URL in secrets.h)
static const char* SUPABASE_REST_HOST = "tndjxgdbmtxlaqbcjndt.supabase.co";  // set in setup() from SUPABASE_URL

// Wi-Fi connection (10 s hard timeout so standalone boot still works offline)
static constexpr unsigned long WIFI_CONNECT_TIMEOUT_MS = 10000UL;
static bool   wifiConnected       = false;
static unsigned long wifiConnectStartMs = 0;
static bool   wifiAttemptStarted  = false;

// Supabase sync cadence: telemetry push every 2500 ms, command poll on same cycle
static constexpr unsigned long SUPABASE_SYNC_INTERVAL_MS = 2500UL;
static unsigned long lastSupabaseSyncMs = 0;

// Forward declarations used by supabasePollCommands()
// (defined later in this file: emergencyStop at line 797, resetFaults at line 810, tareScale at line 783)
static void emergencyStop();
static void resetFaults();
static void tareScale();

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
    case WATER_REFILLING:          return "REFILLING";
    case WATER_TANK_EMPTY_LOCKOUT: return "TANK_EMPTY_LOCKOUT";
    case WATER_PUMP_TIMEOUT_FAULT: return "PUMP_TIMEOUT_FAULT";
    default:                       return "?";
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

static bool troughNeedsWater()  { return floatTrough.stableState    == FLOAT_TROUGH_LOW_STATE; }
static bool reservoirIsDry()    { return floatReservoir.stableState == FLOAT_RESERVOIR_DRY_STATE; }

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

static void finishHopperCycle() {
  if (hopperValidCnt > 0) {
    hopperCm      = hopperAccumCm / (float)hopperValidCnt;
    hopperPercent = hopperPercentFromCm(hopperCm);
    if (hopperValidCnt < 3) {
      // Suppress repetitive timeout warnings in BARE_BOARD_CLOUD_TEST mode
      if (!(BARE_BOARD_CLOUD_TEST == 1)) {
        Serial.printf("[HOPPER - HCSR04(P27/P26)] %d/3 ultrasonic pings timed out\n", 3 - hopperValidCnt);
      }
    }
  } else {
    hopperCm      = ULTRASONIC_TIMEOUT_CM;   // keep % stale but flag cm invalid
    hopperPercent = -1.0f;
    Serial.println("[HOPPER - HCSR04(P27/P26)] No valid samples this cycle (check P27 TRIG / P26 ECHO wiring or aim sensor)");
  }
}

// ============================================================================
// 8) WATER REFILL STATE MACHINE
//    IDLE -> REFILLING -> (trough full | reservoir dry | 30 s timeout)
// ============================================================================
static void enterWaterLockout() {
  setPump(false);
  waterState = WATER_TANK_EMPTY_LOCKOUT;
  Serial.println("[WATER - ReservoirFloat(P19)] Main Water Reservoir DRY -> TANK_EMPTY_LOCKOUT (R385 Water Pump P13 locked OFF)");
}

static void updateWaterStateMachine(unsigned long now) {
  // 1) Debounce both floats first — every decision below uses stable states.
  debounceUpdate(floatTrough, now);
  debounceUpdate(floatReservoir, now);

  const bool needWater = troughNeedsWater();
  const bool dry       = reservoirIsDry();

  // 2) Pump-unconditionally-off guard: any state may not run the pump without
  //    "trough low AND reservoir OK AND not timed out". Enforced inside switch.
  switch (waterState) {
    case WATER_IDLE:
      setPump(false);
      if (needWater && dry) {
        enterWaterLockout();               // cannot refill an empty reservoir
      } else if (needWater && !dry) {
        setPump(true);
        pumpStartMs = now;
        waterState  = WATER_REFILLING;
        Serial.println("[WATER - TroughFloat(P25)] Water Trough LOW + Main Reservoir OK -> REFILLING (R385 Water Pump P13 ON)");
      }
      break;

    case WATER_REFILLING:
      if (!needWater) {
        setPump(false);
        waterState = WATER_IDLE;
        Serial.println("[WATER - TroughFloat(P25)] Water Trough FULL -> R385 Water Pump (P13) OFF, back to IDLE");
      } else if (dry) {
        enterWaterLockout();               // reservoir ran dry mid-refill
      } else if ((now - pumpStartMs) >= PUMP_TIMEOUT_MS) {
        setPump(false);
        waterState = WATER_PUMP_TIMEOUT_FAULT;
        Serial.println("[WATER - R385 Pump(P13)] 30 s dry-run safety timeout -> PUMP_TIMEOUT_FAULT (latched; press 'r' to reset)");
      }
      break;

    case WATER_TANK_EMPTY_LOCKOUT:
      setPump(false);                      // hard guarantee: pump stays off
      if (!dry) {
        waterState = WATER_IDLE;           // reservoir refilled -> re-evaluate on next pass
        Serial.println("[WATER - ReservoirFloat(P19)] Main Water Reservoir refilled -> lockout cleared, back to IDLE");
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
    float reading = scale.get_units(SCALE_READ_SAMPLES);
    if (isfinite(reading)) {
      bowlGrams        = reading;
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
        Serial.println("[FEED - SGM37 Auger(P14)] Dispense requested -> DISPENSING (auger ON, dosing Feed Bowl)");
      }
      break;

    case FEED_DISPENSING:
      if (scaleOk && bowlGrams >= TARGET_BOWL_GRAMS) {
        setAuger(false);
        feedState = FEED_IDLE;
        Serial.printf("[FEED - BowlHX711(P16/4)] Feed Bowl target weight reached (%.1f g >= %.1f g) -> SGM37 Feed Auger (P14) OFF, FEED_IDLE\n",
                      bowlGrams, TARGET_BOWL_GRAMS);
      } else if ((now - feedStartMs) >= FEED_TIMEOUT_MS) {
        setAuger(false);
        feedState = FEED_TIMEOUT_FAULT;
        Serial.println("[FEED - SGM37 Auger(P14)] 15 s safety timeout -> FEED_TIMEOUT_FAULT (Feed Hopper empty or auger jammed? press 'r' to reset)");
      }
      break;

    case FEED_TIMEOUT_FAULT:
      setAuger(false);                     // latched until operator presses 'r'
      feedRequested = false;                // drop any queued requests until cleared
      break;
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
      finishHopperCycle();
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
  t.troughLow     = troughNeedsWater();
  t.reservoirDry  = reservoirIsDry();
  t.hopperCm      = hopperCm;
  t.hopperPercent = hopperPercent;
  t.bowlGrams     = bowlGrams;
  t.scaleOk       = scaleOk;
  return t;
}

// ============================================================================
// 11b) WI-FI CONNECTION (10 s hard timeout, non-blocking reconnect)
// ============================================================================

static const char* extractHost(const char* url) {
  static char host[128];
  const char* p = strstr(url, "://");
  if (p) p += 3;
  else p = url;
  const char* slash = strchr(p, '/');
  size_t len = slash ? (size_t)(slash - p) : strlen(p);
  if (len >= sizeof(host)) len = sizeof(host) - 1;
  memcpy(host, p, len);
  host[len] = '\0';
  return host;
}

// ============================================================================
// 11c) SUPABASE REST: PUSH TELEMETRY
// ============================================================================

static void supabasePushTelemetry(unsigned long now, bool quiet) {
  if (!wifiConnected || !SUPABASE_REST_HOST) return;

  SystemTelemetry t = buildTelemetry();

  const char* hopperStatus;
  if (t.hopperCm < 0.0f) hopperStatus = "error";
  else if (t.hopperPercent <= 0.0f) hopperStatus = "empty";
  else if (t.hopperPercent <= 33.0f) hopperStatus = "low";
  else hopperStatus = "full";

  const char* reservoirStatus = t.reservoirDry ? "low" : "ok";
  const char* troughStatus = t.troughLow ? "low" : "ok";

  const char* systemState;
  if (t.feedState == FEED_DISPENSING) systemState = "feeding";
  else if (t.waterState == WATER_REFILLING) systemState = "refilling";
  else systemState = "idle";

  JsonDocument doc;
  doc["feed_weight_g"]    = (int)t.bowlGrams;
  doc["hopper_cm"]        = t.hopperCm;
  doc["hopper_percent"]   = t.hopperPercent;
  doc["scale_ok"]         = t.scaleOk;
  doc["trough_low"]       = t.troughLow;
  doc["reservoir_dry"]    = t.reservoirDry;
  doc["hopper_status"]    = hopperStatus;
  doc["reservoir_status"] = reservoirStatus;
  doc["trough_status"]    = troughStatus;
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

  if (quiet) {
    // Concise output: just HTTP status code and pass/fail
    Serial.printf("[NET] PATCH device_state -> HTTP %d %s\n", httpCode,
                  httpCode > 0 && (httpCode == 200 || httpCode == 204) ? "OK" : "FAIL");
  } else {
    if (httpCode > 0) {
      Serial.printf("[NET] PATCH device_state HTTP %d\n", httpCode);
    } else {
      Serial.printf("[NET] PATCH device_state failed: %s\n", http.errorToString(httpCode).c_str());
    }
  }

  http.end();
  client.stop();
}

// ============================================================================
// 11d) SUPABASE REST: POLL COMMANDS
// ============================================================================

static void supabasePollCommands(unsigned long now, bool quiet) {
  if (!wifiConnected || !SUPABASE_REST_HOST) return;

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

  if (quiet) {
    // Concise output: just HTTP status code and pass/fail
    Serial.printf("[NET] GET commands -> HTTP %d %s\n", httpCode,
                  httpCode == 200 ? "OK" : "FAIL");
  } else {
    if (httpCode != 200) {
      Serial.printf("[NET] GET commands HTTP %d\n", httpCode);
      http.end();
      client.stop();
      return;
    }
    Serial.printf("[NET] GET commands HTTP %d\n", httpCode);
  }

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
    if (quiet) {
      Serial.printf("[NET] Failed to parse commands JSON\n");
    } else {
      Serial.printf("[NET] Failed to parse commands JSON: %s\n", err.c_str());
    }
    return;
  }

  JsonArray commands = doc.as<JsonArray>();
  for (JsonObject cmd : commands) {
    const char* cmdType = cmd["type"] | "";
    const char* cmdId   = cmd["id"] | "";

    if (!quiet) {
      Serial.printf("[NET] Remote command: type=%s id=%s\n", cmdType, cmdId);
    }

    bool executed = true;

    if (strcmp(cmdType, "feed_now") == 0) {
      if (feedState == FEED_TIMEOUT_FAULT) {
        executed = false;
      } else if (feedState == FEED_DISPENSING) {
        executed = false;
      } else {
        feedRequested = true;
      }
    } else if (strcmp(cmdType, "emergency_stop") == 0) {
      emergencyStop();
    } else if (strcmp(cmdType, "reset_faults") == 0) {
      resetFaults();
    } else if (strcmp(cmdType, "tare_scale") == 0) {
      tareScale();
    } else {
      executed = false;
    }

    String patchUrl = String("https://") + SUPABASE_REST_HOST +
                      "/rest/v1/commands?id=eq." + String(cmdId);

    WiFiClientSecure patchClient;
    patchClient.setInsecure();

    HTTPClient patchHttp;
    patchHttp.setTimeout(5000);
    patchHttp.begin(patchClient, patchUrl);

    patchHttp.addHeader("apikey", SUPABASE_ANON_KEY);
    patchHttp.addHeader("Content-Type", "application/json");

    const char* newStatus = executed ? "done" : "failed";
    JsonDocument patchDoc;
    patchDoc["status"] = newStatus;
    patchDoc["reason"] = executed ? "executed by ESP32" : "rejected by safety interlock";

    String patchBody;
    serializeJson(patchDoc, patchBody);

    int patchCode = patchHttp.PATCH(patchBody);

    if (quiet) {
      Serial.printf("[NET] Command %s marked %s (HTTP %d)\n", cmdId, newStatus, patchCode);
    } else {
      if (patchCode > 0) {
        Serial.printf("[NET] Command %s marked %s (HTTP %d)\n", cmdId, newStatus, patchCode);
      } else {
        Serial.printf("[NET] Failed to update command %s: %s\n", cmdId, patchHttp.errorToString(patchCode).c_str());
      }
    }

    patchHttp.end();
    patchClient.stop();
  }
}

// Combined sync tick: called every SUPABASE_SYNC_INTERVAL_MS when Wi-Fi is up
static void supabaseSyncTick(unsigned long now) {
  if (!wifiConnected) return;
  if ((now - lastSupabaseSyncMs) < SUPABASE_SYNC_INTERVAL_MS) return;
  lastSupabaseSyncMs = now;

  bool quiet = (BARE_BOARD_CLOUD_TEST == 1);
  supabasePushTelemetry(now, quiet);
  supabasePollCommands(now, quiet);
}

// ============================================================================
// 12) LED FEEDBACK (non-blocking)
// ============================================================================
static void updateStatusLed(unsigned long now) {
  const bool fault = (waterState == WATER_PUMP_TIMEOUT_FAULT) ||
                     (waterState == WATER_TANK_EMPTY_LOCKOUT)  ||
                     (feedState  == FEED_TIMEOUT_FAULT);
  const bool busy  = (waterState == WATER_REFILLING) ||
                     (feedState  == FEED_DISPENSING);

  if (fault) {
    // 2 Hz toggle = attention/fault indicator
    if ((now - lastLedToggleMs) >= LED_FAULT_TOGGLE_MS) {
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
// 13) STATUS LINE (every STATUS_PRINT_INTERVAL_MS)
// ============================================================================
static void printStatusLine(unsigned long now) {
  if ((now - lastStatusPrintMs) < STATUS_PRINT_INTERVAL_MS) return;
  lastStatusPrintMs = now;

  SystemTelemetry t = buildTelemetry();

  char hopperBuf[24];
  if (t.hopperCm >= 0.0f) {
    snprintf(hopperBuf, sizeof(hopperBuf), "%.1fcm(%.0f%%)", t.hopperCm, t.hopperPercent);
  } else {
    snprintf(hopperBuf, sizeof(hopperBuf), "--.-cm(--%%)");
  }

  // Debounced stable states decide the human-readable tags — matches what the
  // state machines actually act on.
  // Suppress STATUS line in BARE_BOARD_CLOUD_TEST mode for quiet logs
  if (!(BARE_BOARD_CLOUD_TEST == 1)) {
    Serial.printf("[STATUS] Auger(P14):%s | Pump(P13):%s | TroughFloat(P25):%s | ReservoirFloat(P19):%s | HopperHCSR04(P27/26):%s | BowlHX711(P16/4):%.1fg\n",
                feedStateName(t.feedState),
                waterStateName(t.waterState),
                t.troughLow    ? "LOW[NEEDS_WATER]" : "HIGH[FULL]",
                t.reservoirDry ? "LOW[DRY]"         : "HIGH[OK]",
                hopperBuf,
                t.bowlGrams);
}

// ============================================================================
}  // closes printStatusLine function

// ============================================================================
// 14) SERIAL BENCH-TEST INTERFACE (115200 baud, single-character commands)
// ============================================================================
static void tareScale() {
  // NOTE: user-initiated, so a short blocking tare (~0.5 s at 10 SPS) is fine
  // here. Guard on is_ready() so a dead cell can never hang loop() forever.
  if (!scale.wait_ready_timeout(250)) {
    Serial.println("[SCALE - BowlHX711(P16/P4)] Not ready - tare skipped (check P16 DT / P4 SCK wiring).");
    return;
  }
  scale.tare(SCALE_TARE_SAMPLES);
  bowlGrams        = 0.0f;
  lastScaleReadMs  = millis();
  scaleOk          = true;
  Serial.println("[SCALE - BowlHX711(P16/P4)] Tared Feed Bowl scale to 0.0 g.");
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
  Serial.println("[ESTOP] SGM37 Feed Auger (P14) and R385 Water Pump (P13) LOCKED OFF. Press 'r' to resume.");
}

static void resetFaults() {
  const bool hadFeedFault  = (feedState  == FEED_TIMEOUT_FAULT);
  const bool hadWaterFault = (waterState == WATER_PUMP_TIMEOUT_FAULT ||
                              waterState == WATER_TANK_EMPTY_LOCKOUT);

  if (feedState  == FEED_TIMEOUT_FAULT) feedState  = FEED_IDLE;
  if (waterState == WATER_PUMP_TIMEOUT_FAULT || waterState == WATER_TANK_EMPTY_LOCKOUT) {
    waterState = WATER_IDLE;
  }
  Serial.printf("[RESET] Fault lockouts cleared (SGM37 Auger:%s, R385 Pump:%s).\n",
                hadFeedFault ? "yes" : "no", hadWaterFault ? "yes" : "no");
}

static void handleSerialCommands() {
  while (Serial.available() > 0) {
    char c = (char)Serial.read();
    if (c == '\r' || c == '\n' || c == ' ') continue;   // swallow terminators
    c = (char)tolower((unsigned char)c);

    switch (c) {
      case 'f':   // manual dispense
        if (feedState == FEED_TIMEOUT_FAULT) {
          Serial.println("[FEED - SGM37 Auger(P14)] In FEED_TIMEOUT_FAULT - press 'r' to reset first.");
        } else if (feedState == FEED_DISPENSING) {
          Serial.println("[FEED - SGM37 Auger(P14)] Already dispensing (dosing Feed Bowl).");
        } else {
          feedRequested = true;
        }
        break;

      case 't':   // re-tare scale
        tareScale();
        break;

      case 'r':   // clear water/feed fault lockouts
        resetFaults();
        break;

      case 's':   // emergency stop
        emergencyStop();
        break;

      case '?':
      case 'h':
        Serial.println("[HELP] f=feed via SGM37 Auger(P14)  t=tare Feed Bowl HX711(P16/P4)  r=reset fault lockouts  s=EMERGENCY STOP both actuators  ?=help");
        break;

      default:
        Serial.printf("[SERIAL] Unknown command '%c' (try '?')\n", c);
        break;
    }
  }
}

// ============================================================================
// 15) setup() / loop()
// ============================================================================
void setup() {
  WiFi.onEvent(wifiDisconnectEvent, ARDUINO_EVENT_WIFI_STA_DISCONNECTED);
  // --- ABSOLUTE FIRST: force both 12V MOSFET gates LOW (belt-and-braces with
  //     the hardware pull-downs) before any other pin or peripheral is touched.
  pinMode(PIN_AUGER, OUTPUT);
  digitalWrite(PIN_AUGER, LOW);
  pinMode(PIN_PUMP, OUTPUT);
  digitalWrite(PIN_PUMP, LOW);

  // --- LED + float inputs (INPUT_PULLUP works with or without external 10k) ---
  pinMode(PIN_LED, OUTPUT);
  digitalWrite(PIN_LED, LOW);
  pinMode(PIN_FLOAT_1, INPUT_PULLUP);
  pinMode(PIN_FLOAT_2, INPUT_PULLUP);

  // --- Ultrasonic ---
  pinMode(PIN_TRIG, OUTPUT);
  digitalWrite(PIN_TRIG, LOW);
  pinMode(PIN_ECHO, INPUT);

  Serial.begin(115200);
  delay(300);   // let the USB-serial bridge settle (setup() may block; loop() may not)

  Serial.println();
  Serial.println("==============================================");
  Serial.println(" Automated Poultry Feed & Water System");
  Serial.println(" HiLetgo ESP-32S V1.1 | Step 1: local/standalone");
  Serial.println("==============================================");
  Serial.println("subsystems: Water Trough (TroughFloat P25) | Main Water Reservoir (ReservoirFloat P19)");
  Serial.println("            Feed Hopper (HCSR04 P27/P26) | Feed Bowl (BowlHX711 P16/P4)");
  Serial.println("actuators:  R385 Water Pump P13 | SGM37 Feed Auger P14 | FLOAT_ACTIVE_STATE=LOW");
  Serial.println("Commands: f=feed  t=tare  r=reset faults  s=EMERGENCY STOP  ?=help");

  // --- 3 boot blinks = visual confirmation of standalone (non-USB) boot ---
  for (uint8_t i = 0; i < 3; i++) {
    digitalWrite(PIN_LED, HIGH);
    delay(LED_BLINK_MS);
    digitalWrite(PIN_LED, LOW);
    delay(LED_BLINK_MS);
  }

  // --- HX711 load cell ---
  scale.begin(PIN_HX711_DT, PIN_HX711_SCK);
  scale.set_scale(SCALE_CALIBRATION_FACTOR);
  delay(200);   // let the HX711 power-on reset settle
  if (scale.wait_ready_timeout(1000)) {
    scale.tare(SCALE_TARE_SAMPLES);
    lastScaleReadMs = millis();
    scaleOk         = true;
    Serial.println("[OK] Feed Bowl Load Cell HX711 (P16/P4) tared and ready.");
  } else {
    Serial.println("[WARN] Feed Bowl Load Cell HX711 (P16/P4) not ready at boot - check wiring. SGM37 Feed Auger (P14) will rely on 15 s safety timeout only.");
  }

  // --- Seed debouncers with the current (assumed stable) pin levels ---
  floatTrough    = makeDebouncedInput(PIN_FLOAT_1, FLOAT_DEBOUNCE_MS);
  floatReservoir = makeDebouncedInput(PIN_FLOAT_2, FLOAT_DEBOUNCE_MS);

  lastHopperMs      = millis();   // first hopper measurement ~2 s after boot
  lastStatusPrintMs = 0;          // print first status line immediately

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
  }

  // --- NTP time sync: configure after Wi-Fi connect so last_seen is ISO-8601 UTC ---
  configTime(8 * 3600, 0, "pool.ntp.org", "time.nist.gov");

  // ============================================================================
  // BARE BOARD CLOUD TEST: Print connection banner & initial test transaction
  // ============================================================================
  if (BARE_BOARD_CLOUD_TEST == 1) {
    Serial.println();
    Serial.println("[TEST] BARE BOARD CLOUD TEST MODE");
    Serial.printf("[TEST] Wi-Fi SSID: %s\n", WIFI_SSID);
    Serial.printf("[TEST] Wi-Fi status: %s", WiFi.status() == WL_CONNECTED ? "CONNECTED" : "DISCONNECTED");
    if (WiFi.status() == WL_CONNECTED) {
      Serial.printf(", IP: %s, RSSI: %d dBm\n", WiFi.localIP().toString().c_str(), WiFi.RSSI());
    } else {
      Serial.println();
    }
    Serial.printf("[TEST] SUPABASE_URL: %s\n", SUPABASE_URL);
    Serial.printf("[TEST] DEVICE_ID:   %s\n", DEVICE_ID);
    Serial.printf("[TEST] REST_HOST:   %s\n", SUPABASE_REST_HOST ? SUPABASE_REST_HOST : "(null)");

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
      bool patchOk = patchCode > 0 && (patchCode == 200 || patchCode == 204);
      Serial.printf("[TEST] PATCH device_state -> HTTP %d %s\n", patchCode, patchOk ? "OK" : "FAIL");
      if (patchCode <= 0) {
        Serial.printf("[TEST] PATCH device_state failed: %s\n", http.errorToString(patchCode).c_str());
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
      bool getOk = getCode == 200;
      Serial.printf("[TEST] GET commands -> HTTP %d %s\n", getCode, getOk ? "OK" : "FAIL");
      if (getCode <= 0) {
        Serial.printf("[TEST] GET commands failed: %s\n", http2.errorToString(getCode).c_str());
      }
      http2.end();
    } else {
      Serial.println("[TEST] SKIPPED: Wi-Fi not connected");
    }
    Serial.println("[TEST] Banner complete — normal loop execution continues above.");
    Serial.println();
  }
}

void loop() {
  const unsigned long now = millis();

  // --- Step 3: Wi-Fi (non-blocking, never blocks sensors/actuators) ---
  // Track connection state to avoid WiFi.begin() spam and enable quiet mode
  if (WiFi.status() == WL_CONNECTED && !wifiWasConnected) {
    wifiWasConnected = true;
    wifiConnected = true;
    configTime(8 * 3600, 0, "pool.ntp.org", "time.nist.gov");
    Serial.printf("[NET] WiFi connected! IP: %s | RSSI: %d dBm\n",
                  WiFi.localIP().toString().c_str(), WiFi.RSSI());
  }
  if (WiFi.status() != WL_CONNECTED) {
    wifiWasConnected = false;
    wifiConnected = false;
    if (now - lastWifiAttemptMs >= 20000UL) {
      lastWifiAttemptMs = now;
      Serial.println("[NET] Connecting to Wi-Fi ...");
      WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
    }
  }

  handleSerialCommands();         // bench-test interface
  updateWaterStateMachine(now);   // refill + dry-run protection
  updateFeedStateMachine(now);    // dispense + bowl-weight dosing
  updateHopperMonitor(now);       // filtered HC-SR04 hopper level
  updateStatusLed(now);           // fault blink / busy solid
  printStatusLine(now);           // 1 Hz single-line summary

  // --- Step 3: Supabase REST sync (telemetry push + command poll, 2500 ms) ---
  supabaseSyncTick(now);

  // --- FUTURE (Step 2): NTP scheduler tick here; sets feedRequested = true ---
}
