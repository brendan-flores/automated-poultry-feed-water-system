#include <Arduino.h>
#include <HX711.h>
#include <math.h>

#include "sensors.h"
#include "app_types.h"
#include "logging.h"

HX711 scale;

static DebouncedInput floatReservoir = {PIN_FLOAT_RESERVOIR, HIGH, HIGH, 0, 0, FLOAT_DEBOUNCE_MS};
static DebouncedInput floatTray      = {PIN_FLOAT_TRAY,      HIGH, HIGH, 0, 0, FLOAT_DEBOUNCE_MS};

static float         bowlGrams   = 0.0f;
static unsigned long lastScaleReadMs = 0;   // last valid sample (0 = never)
static bool          scaleOk     = false;   // valid sample within the last 500 ms
static long          lastScaleRaw = 0;      // last averaged HX711 raw counts

static HopperPhase   hopperPhase    = HOP_IDLE;
static unsigned long hopperNextMs   = 0;
static unsigned long lastHopperMs   = 0;    // last completed measurement cycle (or boot)
static float         hopperCm       = ULTRASONIC_TIMEOUT_CM;  // < 0 => no valid data yet
static float         hopperPercent  = -1.0f;
static float         hopperAccumCm  = 0.0f;
static uint8_t       hopperValidCnt = 0;
static uint8_t       hopperLastCycleValid = 0;  // valid pings in the last completed cycle
static bool          hopperCycleDone = false;   // first cycle completed (table WAIT state)
static FlapGuard     hopperGuard;               // anti-flap fault/recovery reporting

static FlapGuard scaleDataGuard;    // no-data / stale raw readings
static FlapGuard scaleReadyGuard;   // persistent HX711 !is_ready()
static unsigned long lastEvalMs = 0;  // updateSensorHealth 1 Hz throttle

void sensorsInitPins() {
  // --- Float inputs (INPUT_PULLUP works with or without external 10k) ---
  pinMode(PIN_FLOAT_RESERVOIR, INPUT_PULLUP);
  pinMode(PIN_FLOAT_TRAY, INPUT_PULLUP);

  // --- Ultrasonic ---
  pinMode(PIN_TRIG, OUTPUT);
  digitalWrite(PIN_TRIG, LOW);
  pinMode(PIN_ECHO, INPUT);
}

DebouncedInput makeDebouncedInput(uint8_t pin, unsigned long debounceMs) {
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
bool debounceUpdate(DebouncedInput& in, unsigned long now) {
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

void sensorsUpdateFloatDebounce(unsigned long now) {
  debounceUpdate(floatReservoir, now);
  debounceUpdate(floatTray, now);
}

bool reservoirIsEmpty() { return floatReservoir.stableState == FLOAT_RESERVOIR_EMPTY_STATE; }
bool trayIsLow()        { return floatTray.stableState == FLOAT_TRAY_LOW_STATE; }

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

void updateBowlWeight(unsigned long now) {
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

bool tareScale() {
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

// 0 = all-zeros, -1 = all-ones (the HX711 no-data signature), and any
// positive 2^n - 1 pattern (255, 4095, 0x1FFFFF = 2097151, ...) is the
// signature of a floating/mid-supply DT line. Logging only — the raw value
// is still passed through to updateBowlWeight() and /telemetry unchanged.
bool scaleRawIsBad(long raw) {
  return raw == 0L || raw == -1L || (raw > 0L && (raw & (raw + 1L)) == 0L);
}

void updateSensorHealth(unsigned long now) {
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
// FILTERED HOPPER LEVEL MONITOR (HC-SR04, staggered non-blocking pings)
// ============================================================================
void updateHopperMonitor(unsigned long now) {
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
// Boot-time sensor setup (called exactly where setup() used to initialize
// the HX711 and seed the float debouncers).
// ============================================================================
void sensorsInitScale() {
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
}

// --- read-only accessors -----------------------------------------------
bool          sensorsReservoirEmpty()      { return reservoirIsEmpty(); }
bool          sensorsTrayLow()             { return trayIsLow(); }
uint8_t       sensorsReservoirRaw()        { return floatReservoir.lastRaw; }
uint8_t       sensorsReservoirDebounced()  { return floatReservoir.stableState; }
uint8_t       sensorsTrayRaw()             { return floatTray.lastRaw; }
uint8_t       sensorsTrayDebounced()       { return floatTray.stableState; }
float         sensorsHopperCm()            { return hopperCm; }
float         sensorsHopperPercent()       { return hopperPercent; }
float         sensorsBowlGrams()           { return bowlGrams; }
bool          sensorsScaleOk()             { return scaleOk; }
bool          sensorsScaleReady()          { return scale.is_ready(); }
long          sensorsLastScaleRaw()        { return lastScaleRaw; }
unsigned long sensorsLastScaleReadMs()     { return lastScaleReadMs; }
unsigned long sensorsLastHopperMs()        { return lastHopperMs; }
uint8_t       sensorsHopperLastCycleValid(){ return hopperLastCycleValid; }
bool          sensorsHopperCycleDone()     { return hopperCycleDone; }

const FlapGuard& sensorsScaleDataGuard()  { return scaleDataGuard; }
const FlapGuard& sensorsScaleReadyGuard() { return scaleReadyGuard; }
const FlapGuard& sensorsHopperGuard()     { return hopperGuard; }
