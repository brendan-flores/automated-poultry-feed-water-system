#ifndef SYSTEM_CONFIG_H
#define SYSTEM_CONFIG_H

// ============================================================================
// 2) CALIBRATION PLACEHOLDERS & THRESHOLDS  (PLACEHOLDER — calibrate!)
// ============================================================================

// --- HX711 load cell ---
constexpr float SCALE_CALIBRATION_FACTOR = 420.0f;  // raw counts per gram (PLACEHOLDER)
constexpr bool  SCALE_CALIBRATED         = false;  // PLACEHOLDER factor in use — set true only after bench calibration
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
// Both hinged-lever float switches use INPUT_PULLUP with the other wire to
// GND. With the switch open the pin reads HIGH (pull-up); closed to GND it
// reads LOW. HIGH = water available / lever angled up; LOW = no water /
// lever hanging straight.
constexpr uint8_t FLOAT_ACTIVE_STATE = LOW;                            // "no water / low water" level (switch closed to GND)
constexpr uint8_t FLOAT_RESERVOIR_EMPTY_STATE = FLOAT_ACTIVE_STATE;    // PIN_FLOAT_RESERVOIR == LOW => RESERVOIR EMPTY
constexpr uint8_t FLOAT_TRAY_LOW_STATE      = FLOAT_ACTIVE_STATE;      // PIN_FLOAT_TRAY == LOW => TRAY LOW (needs refill)
constexpr unsigned long FLOAT_DEBOUNCE_MS   = 1500UL;                  // 1500 ms debounce on both float switches

// --- Safety timeouts ---
constexpr unsigned long PUMP_TIMEOUT_MS = 30000UL;  // 30 s max continuous pump run (dry-run protection)
constexpr unsigned long PUMP_REFILL_DURATION_MS = 5000UL;  // 5 s bounded manual refill cycle (well below PUMP_TIMEOUT_MS)
constexpr unsigned long FEED_TIMEOUT_MS = 15000UL;  // 15 s max auger run (empty hopper / jam protection)

// --- User feedback cadence ---
constexpr unsigned long STATUS_TABLE_INTERVAL_MS = 60000UL;   // compact ASCII status table every 60 s (logging only)
constexpr unsigned long DIAGNOSTICS_PRINT_INTERVAL_MS = 10000UL;  // DEBUG-verbosity heartbeat interval
constexpr unsigned long LOG_REMIND_INTERVAL_MS   = 60000UL;   // "still failing" reminder for a persisting log condition
constexpr unsigned long LED_FAULT_TOGGLE_MS      = 250UL;   // 2 Hz blink on any fault
constexpr unsigned long LED_BLINK_MS             = 150UL;   // boot confirmation blink

// --- Wi-Fi connection (10 s hard timeout — standalone still works offline) ---
static constexpr unsigned long WIFI_CONNECT_TIMEOUT_MS = 10000UL;

// --- Supabase sync cadence: telemetry push every 2500 ms, command poll on same cycle ---
static constexpr unsigned long SUPABASE_SYNC_INTERVAL_MS = 2500UL;

// ============================================================================
// PHASE 1: LOCAL HTTP SERVER & FREE RTOS CLOUD SYNC
// ============================================================================

// Local HTTP server (built-in WebServer; handlers must stay short/non-blocking)
static constexpr uint16_t HTTP_SERVER_PORT = 80;
static constexpr uint8_t LOCAL_CMD_CACHE_SIZE = 16;

// --- LAN auto-discovery (UDP broadcast + mDNS) ---
// UDP port the ESP32 listens on for "COOPCONTROL_DISCOVER" probes and
// broadcasts "coopcontrol_announce" beacons on. The Flutter app binds an
// ephemeral socket, sends the probe to 255.255.255.255:UDP_DISCOVERY_PORT,
// and verifies every candidate via GET /health (device_id match).
static constexpr uint16_t UDP_DISCOVERY_PORT = 42109;
// How often the ESP32 broadcasts its announce beacon while Wi-Fi is up.
static constexpr unsigned long UDP_BEACON_INTERVAL_MS = 5000UL;

// Offline LAN pairing window: after the Serial 'p' command (or physical
// access), POST /v1/pair accepts a new local API token for this long.
static constexpr unsigned long PAIRING_WINDOW_MS = 30000UL;
static constexpr unsigned long PAIR_BUTTON_DEBOUNCE_MS = 50UL;
static constexpr unsigned long LED_PAIRING_TOGGLE_MS   = 125UL;  // 4 Hz fast blink while pairing window open

// Telemetry snapshot cadence pushed from loop() to the cloud task (replaceable)
static constexpr unsigned long TELEMETRY_SNAPSHOT_INTERVAL_MS = 100UL;

// FreeRTOS queue depths (human-rate producers; loop drains every iteration)
static constexpr uint32_t COMMAND_QUEUE_LENGTH   = 8;
static constexpr uint32_t ESTOP_QUEUE_LENGTH     = 2;   // dedicated emergency-stop priority queue

// Persistent command journal capacity (NVS; ~16 x ~107 B blob).
// The last JOURNAL_ESTOP_RESERVED slots are reserved for emergency_stop
// commands so ordinary-command saturation cannot consume estop storage.
static constexpr uint8_t JOURNAL_MAX_ENTRIES        = 16;
static constexpr uint8_t JOURNAL_ESTOP_RESERVED     = 4;
static constexpr uint8_t JOURNAL_ORDINARY_SLOTS     = JOURNAL_MAX_ENTRIES - JOURNAL_ESTOP_RESERVED;

// Sized >= JOURNAL_MAX_ENTRIES + sentinel + headroom so one reconciliation
// batch (all unacked results + status sentinel) always fits an empty queue.
static constexpr uint32_t RESULT_QUEUE_LENGTH    = JOURNAL_MAX_ENTRIES + 4;

// Cloud sync task: pinned to core 0 (network/WiFi core) so TLS+HTTP work does
// not compete with the sensor/state-machine loopTask on core 1. Priority matches
// loopTask (1): the task blocks on HTTP/sockets and queues, so it cannot starve
// the hardware loop. Stack sized for WiFiClientSecure + HTTPClient + ArduinoJson.
static constexpr uint32_t CLOUD_TASK_STACK_BYTES  = 12288;
static constexpr UBaseType_t CLOUD_TASK_PRIORITY  = 1;
static constexpr BaseType_t  CLOUD_TASK_CORE      = 0;

// How long the cloud task waits for the main loop to report a command result
static constexpr uint32_t COMMAND_RESULT_TIMEOUT_MS = 3000;

// --- Onboard feeding schedules (NVS "coopsched", fired by the NTP-synced clock) ---
static constexpr uint8_t  MAX_FEED_SCHEDULES    = 8;
static constexpr float    SCHEDULE_MIN_PORTION_G = 10.0f;
static constexpr float    SCHEDULE_MAX_PORTION_G = 1000.0f;
static constexpr size_t   SCHEDULE_ID_MAX_LEN    = 36;   // chars, excluding NUL
static constexpr size_t   SCHEDULE_LABEL_MAX_LEN = 32;   // chars, excluding NUL

// ============================================================================
// 3) TEST CONFIGURATION
// ============================================================================

// BARE BOARD CLOUD TEST: when 1, prints an extra boot-time diagnostic banner
// and runs one test PATCH/GET pair in setup(). Gates ONLY that boot block —
// it does not affect log verbosity, dedup, or the status table.
#define BARE_BOARD_CLOUD_TEST 0

// Firmware version string reported by /health and /telemetry
#define FIRMWARE_VERSION "phase3-dual-float-cloud-pairing"

#endif // SYSTEM_CONFIG_H