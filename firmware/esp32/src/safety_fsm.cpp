#include <Arduino.h>
#include <string.h>

#include "safety_fsm.h"
#include "sensors.h"
#include "scheduler.h"
#include "logging.h"

static WaterState waterState = WATER_IDLE;
static FeedState  feedState  = FEED_IDLE;

// Dispense request flag — set by the Serial 'f' command, the scheduler and
// cloud/local feed_now. The feed state machine consumes it.
static bool feedRequested = false;

static unsigned long pumpStartMs = 0;   // when the current REFILLING run started
static unsigned long feedStartMs = 0;   // when the current DISPENSING run started
static bool          estopLatched = false;  // diagnostic only; cleared by resetFaults()

// ============================================================================
// ACTUATOR CHOKE POINTS (single place that writes the MOSFET gates)
// ============================================================================
void actuatorsInitPins() {
  // --- ABSOLUTE FIRST: force both 12V MOSFET gates LOW (belt-and-braces with
  //     the hardware pull-downs) before any other pin or peripheral is touched.
  pinMode(PIN_AUGER, OUTPUT);
  digitalWrite(PIN_AUGER, LOW);
  pinMode(PIN_PUMP, OUTPUT);
  digitalWrite(PIN_PUMP, LOW);
}

void setPump(bool on)  { digitalWrite(PIN_PUMP,  on ? HIGH : LOW); }
void setAuger(bool on) { digitalWrite(PIN_AUGER, on ? HIGH : LOW); }

// ============================================================================
// SMALL HELPERS
// ============================================================================
const char* waterStateName(WaterState s) {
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
const char* waterModeName(WaterState s) {
  switch (s) {
    case WATER_IDLE:               return "IDLE";
    case WATER_AUTO_REFILLING:     return "AUTO_REFILL";
    case WATER_REFILLING:          return "MANUAL_REFILL";
    case WATER_TANK_EMPTY_LOCKOUT: return "RESERVOIR_LOCKOUT";
    case WATER_PUMP_TIMEOUT_FAULT: return "FAULT";
    default:                       return "?";
  }
}

const char* feedStateName(FeedState s) {
  switch (s) {
    case FEED_IDLE:           return "FEED_IDLE";
    case FEED_DISPENSING:     return "DISPENSING";
    case FEED_TIMEOUT_FAULT:  return "FEED_TIMEOUT_FAULT";
    default:                  return "?";
  }
}

// ============================================================================
// DUAL-FLOAT WATER PUMP STATE MACHINE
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

void updateWaterStateMachine(unsigned long now) {
  // 1) Debounce BOTH floats — every decision uses stable state only.
  sensorsUpdateFloatDebounce(now);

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
// FEED DISPENSING STATE MACHINE
//    FEED_IDLE -> (feedRequested) -> DISPENSING -> (TARGET_BOWL_GRAMS | 15 s)
// ============================================================================
void updateFeedStateMachine(unsigned long now) {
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
      if (sensorsScaleOk() && sensorsBowlGrams() >= TARGET_BOWL_GRAMS) {
        setAuger(false);
        feedState = FEED_IDLE;
        logf(LOG_INFO, "FEED", ">> bowl target reached (%.1f g >= %.1f g) -> auger OFF, IDLE",
             (double)sensorsBowlGrams(), (double)TARGET_BOWL_GRAMS);
      } else if ((now - feedStartMs) >= FEED_TIMEOUT_MS) {
        setAuger(false);
        feedState = FEED_TIMEOUT_FAULT;
        logf(LOG_ERROR, "FEED", ">> 15 s safety timeout -> FEED_TIMEOUT_FAULT (hopper empty/jam? press 'r')");
      }
      break;

    case FEED_TIMEOUT_FAULT:
      setAuger(false);                     // latched until operator presses 'r'
      feedRequested = false;               // drop any queued requests until cleared
      break;
  }
}

// ============================================================================
// COMMAND EXECUTION (shared by Serial, cloud task, local HTTP)
// ============================================================================

// Request a feed dispense. Same guards the Serial 'f' command and the cloud
// feed_now branch use: reject while dispensing or while fault-latched.
bool requestFeed(char* reason, size_t reasonLen) {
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

// Request a manual water refill. Reject while E-stopped, locked out (P25
// empty), faulted, already refilling, or while the tray (P19) already reports
// water available; otherwise arm the bounded 5 s refill cycle inside
// WATER_REFILLING — the P19 full shutoff, P25 dry-run interlock, and 30 s
// timeout ceiling all stay armed.
bool requestWaterRefill(char* reason, size_t reasonLen) {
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
bool executeCommandType(const char* type, char* reason, size_t reasonLen) {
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

void emergencyStop() {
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

void resetFaults() {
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

// ============================================================================
// TELEMETRY SNAPSHOT (consumed by status line now; Supabase sync later)
// ============================================================================
SystemTelemetry buildTelemetry() {
  SystemTelemetry t;
  t.feedState      = feedState;
  t.waterState     = waterState;
  t.reservoirEmpty = reservoirIsEmpty();
  t.trayLow        = trayIsLow();
  t.trayRaw        = sensorsTrayRaw();
  t.trayDebounced  = sensorsTrayDebounced();
  t.hopperCm       = sensorsHopperCm();
  t.hopperPercent  = sensorsHopperPercent();
  t.bowlGrams      = sensorsBowlGrams();
  t.scaleOk        = sensorsScaleOk();
  return t;
}

WaterState safetyWaterState()   { return waterState; }
FeedState  safetyFeedState()    { return feedState; }
bool       safetyEstopLatched() { return estopLatched; }
bool       safetyFeedRequested(){ return feedRequested; }
