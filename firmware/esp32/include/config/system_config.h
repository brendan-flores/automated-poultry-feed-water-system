#ifndef SYSTEM_CONFIG_H
#define SYSTEM_CONFIG_H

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

// --- Wi-Fi connection (10 s hard timeout — standalone still works offline) ---
static constexpr unsigned long WIFI_CONNECT_TIMEOUT_MS = 10000UL;

// --- Supabase sync cadence: telemetry push every 2500 ms, command poll on same cycle ---
static constexpr unsigned long SUPABASE_SYNC_INTERVAL_MS = 2500UL;

// ============================================================================
// 3) TEST CONFIGURATION
// ============================================================================

// BARE BOARD CLOUD TEST: when 1, enables test mode with extra diagnostic prints
// and initial test transactions in setup(). Does not suppress HTTP operations.
#define BARE_BOARD_CLOUD_TEST 1

#endif // SYSTEM_CONFIG_H