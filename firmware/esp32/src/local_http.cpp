#include <Arduino.h>
#include <WiFi.h>
#include <WebServer.h>
#include <ArduinoJson.h>
#include <math.h>
#include <string.h>
#include <time.h>

#include "local_http.h"
#include "app_types.h"
#include "auth_token.h"
#include "cloud_sync.h"
#include "command_dispatch.h"
#include "command_ipc.h"
#include "logging.h"
#include "pairing.h"
#include "safety_fsm.h"
#include "scheduler.h"
#include "sensors.h"
#include "secrets.h"

static WebServer httpServer(HTTP_SERVER_PORT);
static bool      localAuthWarningLogged = false;

static void sendLocalJson(int status, const char* state, const char* id,
                          const char* type, bool executed, const char* reason,
                          bool duplicate = false) {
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

static bool isLocalRequestAuthorized() {
  if (!authHasToken()) {
    if (!localAuthWarningLogged) {
      localAuthWarningLogged = true;
      logf(LOG_WARN, "HTTP", "local API token is empty - local endpoints unauthenticated");
    }
    return true;
  }

  String token = httpServer.header("X-Device-Token");
  if (!authVerifyToken(token)) {
    httpServer.send(401, "application/json", "{\"error\":\"unauthorized\"}");
    return false;
  }
  return true;
}

// ============================================================================
// Route handlers
// ============================================================================
void handleHealth() {
  // Unauthenticated liveness endpoint: identity + uptime + coarse status only.
  // No telemetry detail, no credentials.
  JsonDocument doc;
  doc["api_version"]  = "v1";
  doc["device_id"]    = DEVICE_ID;
  doc["uptime_s"]     = (uint32_t)(millis() / 1000UL);
  doc["firmware"]     = FIRMWARE_VERSION;
  doc["auth_required"] = authHasToken();
  doc["pairing_open"]  = pairingIsActive();
  doc["wifi"]         = (WiFi.status() == WL_CONNECTED) ? "connected" : "disconnected";
  doc["rssi"]         = (WiFi.status() == WL_CONNECTED) ? WiFi.RSSI() : 0;
  time_t tnow = time(nullptr);
  doc["time_synced"]  = (tnow > 1700000000);

  String out;
  serializeJson(doc, out);
  httpServer.send(200, "application/json", out);
}

void handleNotFound() {
  httpServer.send(404, "application/json", "{\"error\":\"not found\"}");
}

// Read-only telemetry snapshot for the Flutter app (local-first path).
// Runs on loopTask via httpServer.handleClient() — the same task that owns all
// hardware state, so reading the cached values is race-free. This handler
// performs NO GPIO writes, NO sensor acquisitions (no pulseIn, no HX711 reads),
// and NO blocking work: it serializes the most recent cached snapshot only.
void handleTelemetry() {
  if (!isLocalRequestAuthorized()) return;

  const unsigned long now = millis();
  const bool wifiUp = (WiFi.status() == WL_CONNECTED);

  JsonDocument doc;
  doc["api_version"] = "v1";
  doc["device_id"]   = DEVICE_ID;
  doc["firmware"]    = FIRMWARE_VERSION;
  doc["uptime_ms"]   = now;
  doc["time_synced"] = (time(nullptr) > 1700000000);
  doc["schedule_count"]    = schedulerCount();
  doc["last_feed_trigger"] = schedulerLastTriggerSource();

  JsonObject wifi = doc["wifi"].to<JsonObject>();
  wifi["connected"] = wifiUp;
  wifi["rssi"]      = wifiUp ? WiFi.RSSI() : 0;
  wifi["ip"]        = wifiUp ? WiFi.localIP().toString() : "";

  // --- HX711 feed bowl: freshness and validity are reported separately ---
  {
    JsonObject s = doc["scale"].to<JsonObject>();
    s["ready"]        = sensorsScaleReady();      // digitalRead only — no conversion consumed
    s["raw_counts"]   = sensorsLastScaleRaw();
    s["calibrated"]   = SCALE_CALIBRATED;
    s["fresh"]        = sensorsScaleOk();         // valid sample <= 500 ms old
    const bool haveSample = (sensorsLastScaleReadMs() != 0UL);
    const bool validSample = haveSample && (sensorsLastScaleRaw() != -1L);  // -1 = all-ones decode
    s["valid"]        = validSample;
    s["sample_age_ms"]= haveSample ? (now - sensorsLastScaleReadMs()) : -1;
    if (validSample) {
      s["weight_g"] = (double)sensorsBowlGrams(); // uncalibrated while SCALE_CALIBRATED == false
    } else {
      s["weight_g"] = nullptr;                    // never present an invalid sample as a weight
    }
  }

  // --- HC-SR04 feed hopper: last completed 3-ping cycle ---
  {
    JsonObject h = doc["hopper"].to<JsonObject>();
    const unsigned long cycleAge = now - sensorsLastHopperMs();
    if (sensorsHopperCm() >= 0.0f)      h["distance_cm"] = (double)sensorsHopperCm();
    else                                h["distance_cm"] = nullptr;
    if (sensorsHopperPercent() >= 0.0f) h["percent"]     = (double)sensorsHopperPercent();
    else                                h["percent"]     = nullptr;
    h["valid_pings"]   = (unsigned)sensorsHopperLastCycleValid();
    h["valid"]         = (sensorsHopperCm() >= 0.0f);
    h["fresh"]         = (cycleAge <= (HOPPER_SAMPLE_INTERVAL_MS * 2UL));
    h["cycle_age_ms"]  = cycleAge;
  }

  // --- Main reservoir float switch (P25) — dry-run safety interlock ---
  {
    JsonObject r = doc["reservoir"].to<JsonObject>();
    r["pin"]        = PIN_FLOAT_RESERVOIR;
    r["raw"]        = (int)sensorsReservoirRaw();          // 0 = LOW, 1 = HIGH
    r["debounced"]  = (int)sensorsReservoirDebounced();
    r["state"]      = sensorsReservoirEmpty() ? "RESERVOIR_EMPTY" : "WATER_AVAILABLE";
  }

  // --- Water tray float switch (P19) — automatic refill trigger ---
  {
    JsonObject tr = doc["tray"].to<JsonObject>();
    tr["pin"]        = PIN_FLOAT_TRAY;
    tr["raw"]        = (int)sensorsTrayRaw();              // 0 = LOW, 1 = HIGH
    tr["debounced"]  = (int)sensorsTrayDebounced();
    tr["state"]      = sensorsTrayLow() ? "TRAY_LOW" : "WATER_AVAILABLE";
  }
  // Flat aliases for cloud/device_state parity and simple clients.
  doc["tray_water_available"] = !sensorsTrayLow();
  doc["tray_float_raw"]       = (int)sensorsTrayRaw();
  doc["tray_float_debounced"] = (int)sensorsTrayDebounced();
  doc["water_mode"]           = waterModeName(safetyWaterState());

  // --- Actuators: commanded GPIO output state only (NOT mechanical proof) ---
  {
    JsonObject p = doc["pump"].to<JsonObject>();
    p["output"]        = digitalRead(PIN_PUMP) ? "ON" : "OFF";   // commanded latch
    p["firmware_state"] = waterStateName(safetyWaterState());
    p["mode"]          = waterModeName(safetyWaterState());
    p["lockout"]       = (safetyWaterState() == WATER_TANK_EMPTY_LOCKOUT);
    p["fault"]         = (safetyWaterState() == WATER_PUMP_TIMEOUT_FAULT);
  }
  {
    JsonObject a = doc["auger"].to<JsonObject>();
    a["output"]         = digitalRead(PIN_AUGER) ? "ON" : "OFF";  // commanded latch
    a["firmware_state"] = feedStateName(safetyFeedState());
    a["fault"]          = (safetyFeedState() == FEED_TIMEOUT_FAULT);
  }

  // --- System safety ---
  {
    JsonObject sy = doc["safety"].to<JsonObject>();
    sy["estop"] = safetyEstopLatched();
    JsonArray faults = sy["faults"].to<JsonArray>();
    if (safetyEstopLatched())                          faults.add("E-STOP");
    if (safetyWaterState() == WATER_PUMP_TIMEOUT_FAULT) faults.add("PUMP_TIMEOUT_FAULT");
    if (safetyWaterState() == WATER_TANK_EMPTY_LOCKOUT) faults.add("RESERVOIR_LOCKOUT");
    if (safetyFeedState()  == FEED_TIMEOUT_FAULT)       faults.add("FEED_TIMEOUT_FAULT");
    if (faults.size() == 0)                            faults.add("none");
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

void handlePostCommand() {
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

  LocalCommandRecord record;
  if (getLocalCommandRecord(id, record)) {
    sendLocalJson(200, record.state, record.id, record.type,
                  record.executed, record.reason, true);
    return;
  }

  if (!submitCommandToLoop(id, type, CMD_ORIGIN_LOCAL)) {
    httpServer.send(503, "application/json", "{\"error\":\"queue_full\"}");
    return;
  }
  processCommandQueue();

  if (getLocalCommandRecord(id, record)) {
    if (strcmp(record.state, "executed") == 0 || strcmp(record.state, "rejected") == 0) {
      sendLocalJson(200, record.state, record.id, record.type,
                    record.executed, record.reason, false);
      return;
    }
  }
  sendLocalJson(202, "queued", id, type, false, "queued", false);
}

void handleGetCommand() {
  if (!isLocalRequestAuthorized()) return;

  const String id = httpServer.arg("id");
  if (id.length() == 0 || id.length() > 39) {
    httpServer.send(400, "application/json", "{\"error\":\"invalid_id\"}");
    return;
  }
  LocalCommandRecord record;
  if (!getLocalCommandRecord(id.c_str(), record)) {
    httpServer.send(404, "application/json", "{\"error\":\"unknown_or_rebooted\",\"state\":\"uncertain\"}");
    return;
  }
  sendLocalJson(200, record.state, record.id, record.type,
                record.executed, record.reason, false);
}

// POST /v1/pair — only reachable while the 30 s pairing window is open
// (opened by the Serial 'p' command or the physical pairing button).
// Deliberately NOT gated by isLocalRequestAuthorized: pairing exists to
// distribute the token. Every successful pairing rotates to a fresh random
// 32-hex token — caller-supplied tokens are ignored so each physical session
// gets a new secret.
void handlePair() {
  if (!pairingIsActive()) {
    httpServer.send(403, "application/json", "{\"error\":\"pairing_closed\"}");
    return;
  }

  rotateLocalAuthToken();
  closePairingWindow();   // no second phone can hijack the session
  cloudRequestEndpointSync();   // push the new token + IP to Supabase

  logf(LOG_INFO, "AUTH", ">> LAN pairing completed - new local API token issued");

  char token[65];
  authCopyToken(token, sizeof(token));

  JsonDocument doc;
  doc["api_version"] = "v1";
  doc["paired"]      = true;
  doc["device_id"]   = DEVICE_ID;
  doc["token"]       = token;
  String out;
  serializeJson(doc, out);
  httpServer.send(200, "application/json", out);
}

// Shared response body for GET /v1/schedules and PUT /v1/schedules.
static void sendSchedulesPayload(int status) {
  JsonDocument doc;
  doc["api_version"]    = "v1";
  doc["device_id"]      = DEVICE_ID;
  doc["schedule_count"] = schedulerCount();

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

  schedulerAppendJson(doc);
  String out;
  serializeJson(doc, out);
  httpServer.send(status, "application/json", out);
}

// GET /v1/schedules — unauthenticated read (same posture as /health).
void handleGetSchedules() {
  sendSchedulesPayload(200);
}

// PUT /v1/schedules — replaces the whole schedule list. Requires the
// X-Device-Token header; the body is {"schedules":[{...}, ...]}.
void handlePutSchedules() {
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

    // Validate the complete row (also checks the id/portion ranges again).
    bool valid = s.id[0] != '\0' &&
                 s.hour <= 23 && s.minute <= 59 &&
                 s.days_mask >= 1 && s.days_mask <= 127 &&
                 isfinite(s.portion_grams) &&
                 s.portion_grams >= SCHEDULE_MIN_PORTION_G &&
                 s.portion_grams <= SCHEDULE_MAX_PORTION_G;
    if (!valid) {
      httpServer.send(400, "application/json", "{\"error\":\"invalid_schedule\"}");
      return;
    }
  }

  if (!schedulerReplaceAll(tmp, count)) {
    httpServer.send(500, "application/json", "{\"error\":\"storage_error\"}");
    return;
  }

  sendSchedulesPayload(200);
}

// GET /v1/status — unauthenticated coarse status (like /health) plus the
// schedule count and last feed trigger source.
void handleStatus() {
  JsonDocument doc;
  doc["api_version"]        = "v1";
  doc["device_id"]          = DEVICE_ID;
  doc["firmware"]           = FIRMWARE_VERSION;
  doc["uptime_s"]           = (uint32_t)(millis() / 1000UL);
  doc["time_synced"]        = timeIsSynced();
  doc["wifi"]               = (WiFi.status() == WL_CONNECTED) ? "connected" : "disconnected";
  doc["schedule_count"]     = schedulerCount();
  doc["feed_state"]         = feedStateName(safetyFeedState());
  doc["water_state"]        = waterStateName(safetyWaterState());
  doc["estop"]              = safetyEstopLatched();
  doc["last_feed_trigger"]  = schedulerLastTriggerSource();

  String out;
  serializeJson(doc, out);
  httpServer.send(200, "application/json", out);
}

// ============================================================================
// Server lifecycle
// ============================================================================
void setupLocalHttpServer() {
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
}

void handleLocalHttpClient() {
  httpServer.handleClient();
}
