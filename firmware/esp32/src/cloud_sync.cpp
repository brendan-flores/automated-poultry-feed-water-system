#include <Arduino.h>
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <ArduinoJson.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "cloud_sync.h"
#include "app_types.h"
#include "auth_token.h"
#include "command_ipc.h"
#include "command_journal.h"
#include "safety_fsm.h"
#include "logging.h"
#include "secrets.h"

// Supabase REST endpoint (built from SUPABASE_URL in secrets.h).
static const char* SUPABASE_REST_HOST = "tndjxgdbmtxlaqbcjndt.supabase.co";

static volatile bool deviceEndpointSyncPending = false;  // loopTask/event -> cloud task
static portMUX_TYPE  endpointSyncMux = portMUX_INITIALIZER_UNLOCKED;
static TaskHandle_t  supabaseTaskHandle = nullptr;

// Rate limiter + change detector for the Supabase HTTP channels (runs on the
// cloud task only). Policy:
//   - first result and every OK<->FAIL / HTTP-code change prints immediately
//   - an unchanged failure only increments failCount (shown in the status
//     table) and re-prints a "still failing" reminder at most every
//     LOG_REMIND_INTERVAL_MS
//   - recovery (FAIL -> OK) always prints
// The first HTTP 401 additionally prints a one-time auth hint.
static NetReportState netPatchState;     // device_state telemetry PATCH
static NetReportState netGetState;       // pending-commands GET
static NetReportState netEndpointState;  // sync_device_endpoint RPC
static bool           cloudAuthHintPrinted = false;

// Guards snapshot copies for the status table (writer: cloud task).
static portMUX_TYPE netMux = portMUX_INITIALIZER_UNLOCKED;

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
  if (!wifiIsConnected() || !SUPABASE_REST_HOST) return;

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

// GET pending commands, dispatch each to loopTask, await result, PATCH status.
// Runs entirely on the cloud task; actuators are never touched here.
static void supabasePollCommands() {
  if (!wifiIsConnected() || !SUPABASE_REST_HOST) return;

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
      // Do NOT mark failed on controller timeout. The journal holds the true
      // outcome; leaving the row 'pending' means the next poll redelivers it
      // and the journal replays the stored result — no blind re-execution,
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
  if (!ipcReady()) return false;

  // Phase 1: drain stale results already sitting in resultQueue (late
  // arrivals from normal commands) — they are legitimate pending reports.
  CommandResult r;
  while (ipcTryReceiveResult(r, 0)) {
    if (strcmp(r.id, journalSyncStatusId()) != 0) {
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
      if (!ipcTryReceiveResult(r, 100)) {
        if ((int32_t)(millis() - idleDeadline) >= 0) break;   // idle too long
        continue;
      }
      idleDeadline = millis() + 4000;   // reset on every received item
      gotAny = true;
      if (strcmp(r.id, journalSyncStatusId()) == 0) {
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
  if (ipcReceiveTelemetry(snap, 20)) {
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
// task on boot and whenever the endpoint-sync flag is set (GOT_IP, pairing).
// Returns true when Supabase confirmed the write.
static bool supabaseSyncDeviceEndpoint() {
  if (!wifiIsConnected() || !SUPABASE_REST_HOST) return false;

  String url = String("https://") + SUPABASE_REST_HOST +
               "/rest/v1/rpc/sync_device_endpoint";

  char localToken[65];
  authCopyToken(localToken, sizeof(localToken));

  JsonDocument doc;
  doc["p_device_id"]        = DEVICE_ID;
  doc["p_local_api_token"]  = localToken;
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
void supabaseTask(void* /*param*/) {
  logf(LOG_INFO, "NET", "cloud sync task started");
  bool endpointSyncDone = false;
  for (;;) {
    if (WiFi.status() == WL_CONNECTED && SUPABASE_REST_HOST) {
      const bool syncPending = cloudConsumeEndpointSync();
      if (!endpointSyncDone || syncPending) {
        endpointSyncDone = supabaseSyncDeviceEndpoint();
      }
      supabaseSyncTick();
    } else {
      endpointSyncDone = false;   // re-sync on next connect
    }
    vTaskDelay(pdMS_TO_TICKS(50));
  }
}

void cloudStartTask() {
  BaseType_t taskRc = xTaskCreatePinnedToCore(
      supabaseTask, "supabase", CLOUD_TASK_STACK_BYTES, nullptr,
      CLOUD_TASK_PRIORITY, &supabaseTaskHandle, CLOUD_TASK_CORE);
  if (taskRc != pdPASS) {
    logf(LOG_WARN, "NET", "failed to create cloud sync task - cloud features disabled");
  }
}

void cloudRequestEndpointSync() {
  portENTER_CRITICAL(&endpointSyncMux);
  deviceEndpointSyncPending = true;
  portEXIT_CRITICAL(&endpointSyncMux);
}

bool cloudConsumeEndpointSync() {
  bool pending;
  portENTER_CRITICAL(&endpointSyncMux);
  pending = deviceEndpointSyncPending;
  deviceEndpointSyncPending = false;
  portEXIT_CRITICAL(&endpointSyncMux);
  return pending;
}

CloudNetSnapshot cloudGetNetSnapshot() {
  CloudNetSnapshot snap;
  portENTER_CRITICAL(&netMux);
  snap.patch    = netPatchState;
  snap.get      = netGetState;
  snap.endpoint = netEndpointState;
  portEXIT_CRITICAL(&netMux);
  return snap;
}

// ============================================================================
// BARE BOARD CLOUD TEST (BARE_BOARD_CLOUD_TEST == 1 only): extra boot-time
// diagnostic banner + one test PATCH/GET pair. Never prints secrets, tokens,
// or the full SUPABASE_URL.
// ============================================================================

// Masked identifiers for the optional banner. Secrets (SUPABASE_ANON_KEY,
// WIFI_PASSWORD, LOCAL_API_TOKEN, pairing tokens) and the full SUPABASE_URL
// are never printed; DEVICE_ID shows only its first 4 chars.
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

void runBareBoardCloudTest() {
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
}
