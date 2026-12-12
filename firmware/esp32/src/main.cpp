/*
 * Automated Poultry Feed and Water Management System
 * HiLetgo ESP-32S V1.1 (38-pin) | PlatformIO | Arduino framework
 *
 * Coordinate-only entry point: setup() initializes each module in the exact
 * safety order, and loop() runs the non-blocking ticks in the original order.
 *
 * BOOT SAFETY:
 *   PIN_AUGER and PIN_PUMP are driven LOW as the very first pin operation.
 *   The onboard blue LED blinks 3 times to confirm standalone (non-USB) boot.
 */

#include <Arduino.h>
#include <WiFi.h>
#include <esp_wifi.h>

#include "secrets.h"
#include "app_types.h"

#include "logging.h"
#include "command_ipc.h"
#include "auth_token.h"
#include "pairing.h"
#include "sensors.h"
#include "safety_fsm.h"
#include "status_led.h"
#include "scheduler.h"
#include "command_journal.h"
#include "command_dispatch.h"
#include "discovery.h"
#include "local_http.h"
#include "cloud_sync.h"
#include "status_table.h"
#include "serial_console.h"

// ============================================================================
// 15) setup() / loop()
// ============================================================================

// Wi-Fi connection flag: written by loopTask, read by the cloud-sync task.
static volatile bool wifiConnected   = false;
static volatile bool wifiGotIpPending = false;

// Wi-Fi reconnect tracking (prevents WiFi.begin() spam in loop()).
static unsigned long lastWifiAttemptMs = 0;
static bool          wifiWasConnected = false;
static DedupState    wifiRetryDedup;   // "still failing: Wi-Fi reconnect ..." reminders

// Replaceable telemetry snapshot cadence (loopTask -> cloud task).
static unsigned long lastTelemetrySnapshotMs = 0;

bool wifiIsConnected() {
  return wifiConnected;
}

// Wi-Fi event handler for disconnect reason logging.
static void wifiDisconnectEvent(WiFiEvent_t event, WiFiEventInfo_t info) {
  (void)event;
  logf(LOG_DEBUG, "WIFI", "disconnect reason=%d", info.wifi_sta_disconnected.reason);
}

// LAN auto-discovery: the event task only sets a flag — all network work
// (mDNS restart, UDP bind, broadcast) happens on loopTask.
static void wifiGotIpEvent(WiFiEvent_t event, WiFiEventInfo_t info) {
  (void)event;
  (void)info;
  wifiGotIpPending = true;
  cloudRequestEndpointSync();   // DHCP IP may have changed -> re-sync
}

void setup() {
  loggingInit();                        // before any task that can log
  localCmdCacheInit();
  WiFi.onEvent(wifiDisconnectEvent, ARDUINO_EVENT_WIFI_STA_DISCONNECTED);
  WiFi.onEvent(wifiGotIpEvent, ARDUINO_EVENT_WIFI_STA_GOT_IP);

  // --- ABSOLUTE FIRST: force both 12V MOSFET gates LOW ---
  actuatorsInitPins();

  // --- LED + float inputs + pairing button + ultrasonic ---
  ledInitPins();
  sensorsInitPins();
  pairingInit();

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
  ledBootBlink();

  // --- Stage 2: resolve the local API token (NVS -> compile-time -> random)
  //     before any HTTP endpoint can be hit, then queue an endpoint sync.
  initLocalAuthToken();
  cloudRequestEndpointSync();
  loadFeedSchedules();   // NVS "coopsched" — must be loaded before loop() ticks

  // --- HX711 load cell + float debouncer seeding ---
  sensorsInitScale();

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
  if (!ipcInit()) {
    logf(LOG_ERROR, "SYS", "FATAL: failed to create FreeRTOS queues - command/cloud features disabled");
  } else {
    loadCommandJournal();

    // Cloud sync on a dedicated task (core 0) so TLS/HTTP never blocks loop().
    // Failure is non-fatal: autonomous hardware control continues regardless.
    cloudStartTask();
  }

  // Local HTTP server is independent of queues/tasks — /health always available.
  setupLocalHttpServer();

  // Optional boot-time diagnostic banner + one test PATCH/GET pair.
  runBareBoardCloudTest();

  // First status table on the next loop passes + boot-complete marker.
  requestStatusTable();
  logf(LOG_INFO, "SYS", "Ready. Type ? for help.");
}

void loop() {
  const unsigned long now = millis();

  // --- Physical pairing button poll + pairing window expiry (30 s) ---
  updatePairing(now);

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
  if (wifiGotIpPending) {
    wifiGotIpPending = false;
    discoveryOnGotIp(now);
  }
  handleUdpDiscovery(now);

  handleSerialCommands();         // bench-test interface
  processCommandQueue();          // cloud/queued commands -> journaled dispatch
  updateWaterStateMachine(now);   // refill + dry-run protection
  updateFeedStateMachine(now);    // dispense + bowl-weight dosing
  updateFeedScheduler(now);       // NTP-synced onboard feeding schedules (1 Hz)
  updateHopperMonitor(now);       // filtered HC-SR04 hopper level
  updateSensorHealth(now);        // HX711 ready/no-data persistence checks (1 Hz)
  updateStatusLed(now);           // fault blink / busy solid
  checkNtpSyncEvent();            // one-time ">> NTP synced" event
  updateStatusTable(now);         // compact ASCII table
  printDiagnostics(now, false);   // DEBUG heartbeat

  // --- Phase 1: replaceable telemetry snapshot for the cloud task (100 ms) ---
  if ((now - lastTelemetrySnapshotMs) >= TELEMETRY_SNAPSHOT_INTERVAL_MS) {
    if (ipcOverwriteTelemetry(buildTelemetry())) {
      lastTelemetrySnapshotMs = now;
    }
  }

  // --- Phase 1: local HTTP server (handlers are short and non-blocking) ---
  handleLocalHttpClient();

  // NOTE: Supabase REST sync (telemetry push + command poll) runs on the
  // dedicated `supabase` FreeRTOS task — never inside this loop.
}
